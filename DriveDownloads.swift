import ActivityKit
import Foundation
import SwiftUI
import UserNotifications

/// Background, resumable Google Drive downloads.
///
/// The file is fetched in sequential Range chunks over a background
/// URLSession, appended to a partial file under Downloads/.partial. Chunking
/// is what makes token refresh possible: every chunk request is built with a
/// fresh access token (DriveStore.accessToken() refreshes via folio-auth), so
/// a 10-30 GB download that outlives the ~1 h token, gets paused, loses the
/// network, or survives the app being backgrounded/killed by the system
/// resumes from the bytes already on disk instead of restarting. The only
/// loss on pause/failure is the in-flight chunk (<= chunkSize).
@MainActor
final class DriveDownloadManager: NSObject, ObservableObject {
    static let shared = DriveDownloadManager()
    static let sessionIdentifier = "com.personal.routerfiles.drive-downloads"
    private static let chunkSize: Int64 = 32 * 1024 * 1024
    private static let recordsKey = "rf_drive_downloads_v1"

    struct Record: Codable, Identifiable {
        var id: UUID
        var driveID: String
        var name: String
        var total: Int64
        var done: Int64 = 0
        var state: String = "Running" // Running / Paused / Done / Failed: <msg>
        var savedPath: String = ""

        var isActive: Bool { state == "Running" }
        var isPaused: Bool { state == "Paused" }
        var isDone: Bool { state == "Done" }
        var isFailed: Bool { state.hasPrefix("Failed") }
        var fraction: Double {
            guard total > 0 else { return isDone ? 1 : 0 }
            return min(1, Double(done) / Double(total))
        }
    }

    @Published private(set) var records: [Record] = []
    @Published private(set) var speeds: [UUID: Double] = [:]

    private var session: URLSession!
    private var tasks: [UUID: URLSessionDownloadTask] = [:]
    private var chunkOffsets: [UUID: Int64] = [:]
    private var lastSample: [UUID: (Date, Int64)] = [:]
    private var lastActivityUpdate: [UUID: Date] = [:]
    private var backgroundCompletion: (() -> Void)?
    private var starting: Set<UUID> = []
    private var authRetries: [UUID: Int] = [:]
    private var reconciling = false

    private var partialDir: URL {
        let dir = downloads.appendingPathComponent(".partial", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func partialURL(_ id: UUID) -> URL {
        partialDir.appendingPathComponent("\(id.uuidString).part")
    }

    private func partialSize(_ id: UUID) -> Int64 {
        Int64((try? partialURL(id).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    private override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: Self.recordsKey),
           let saved = try? JSONDecoder().decode([Record].self, from: data) {
            records = saved
        }
        // Trust bytes on disk over the persisted counter.
        for i in records.indices where !records[i].isDone {
            records[i].done = partialSize(records[i].id)
        }
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.allowsCellularAccess = true
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 7 * 24 * 3600
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        reconcile()
    }

    nonisolated static func parseTaskDescription(_ raw: String?) -> (id: UUID?, offset: Int64?) {
        let parts = (raw ?? "").split(separator: "|")
        guard let first = parts.first, let id = UUID(uuidString: String(first)) else {
            return (nil, nil)
        }
        return (id, parts.count > 1 ? Int64(parts[1]) : nil)
    }

    // MARK: - Public API

    func enqueue(_ file: DriveFile) {
        guard !file.isFolder, !file.mimeType.hasPrefix("application/vnd.google-apps.") else { return }
        if let existing = records.first(where: { $0.driveID == file.id && !$0.isDone && !$0.isFailed }) {
            if existing.isPaused { resume(existing.id) }
            return
        }
        let record = Record(id: UUID(), driveID: file.id, name: file.name, total: file.size)
        records.insert(record, at: 0)
        persist()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        startChunk(record.id)
        updateActivity(record.id)
    }

    func pause(_ id: UUID) {
        tasks[id]?.cancel()
        tasks[id] = nil
        update(id) { $0.state = "Paused"; $0.done = partialSize(id) }
        speeds[id] = nil
        updateActivity(id)
    }

    func resume(_ id: UUID) {
        guard let i = records.firstIndex(where: { $0.id == id }), !records[i].isDone else { return }
        update(id) { $0.state = "Running"; $0.done = partialSize(id) }
        startChunk(id)
        updateActivity(id)
    }

    func cancel(_ id: UUID) {
        tasks[id]?.cancel()
        tasks[id] = nil
        try? FileManager.default.removeItem(at: partialURL(id))
        endActivity(id)
        records.removeAll { $0.id == id }
        speeds[id] = nil
        persist()
    }

    func clearFinished() {
        for record in records where record.isDone { endActivity(record.id) }
        records.removeAll { $0.isDone }
        persist()
    }

    /// Called from the app delegate when iOS relaunches us for background
    /// URLSession events; the handler must run once events are drained.
    func handleBackgroundEvents(completion: @escaping () -> Void) {
        backgroundCompletion = completion
        reconcile()
    }

    // MARK: - Chunk engine

    /// Reattach to tasks the system kept running while we were gone, and
    /// restart records that were Running but have no live task.
    private func reconcile() {
        reconciling = true
        session.getAllTasks { [weak self] live in
            Task { @MainActor in
                guard let self else { return }
                self.reconciling = false
                var liveIDs = Set<UUID>()
                for task in live {
                    guard let download = task as? URLSessionDownloadTask,
                          let id = Self.parseTaskDescription(task.taskDescription).id else { continue }
                    self.tasks[id] = download
                    if let offset = Self.parseTaskDescription(task.taskDescription).offset {
                        self.chunkOffsets[id] = offset
                    }
                    liveIDs.insert(id)
                }
                for record in self.records where record.isActive && !liveIDs.contains(record.id) {
                    self.startChunk(record.id)
                }
                self.finishBackgroundEventsIfIdle()
            }
        }
    }

    private func startChunk(_ id: UUID) {
        guard tasks[id] == nil, !starting.contains(id),
              let record = records.first(where: { $0.id == id }), record.isActive else { return }
        let offset = partialSize(id)
        if record.total > 0, offset >= record.total {
            finalize(id)
            return
        }
        starting.insert(id)
        Task { @MainActor in
            defer { starting.remove(id) }
            do {
                // Fresh token per chunk; accessToken() refreshes via
                // folio-auth when expired, so long downloads survive expiry.
                let token = try await DriveStore.shared.accessToken()
                guard let current = records.first(where: { $0.id == id }), current.isActive,
                      tasks[id] == nil else { return }
                let end = current.total > 0
                    ? min(offset + Self.chunkSize, current.total) - 1
                    : offset + Self.chunkSize - 1
                var request = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(current.driveID)?alt=media&supportsAllDrives=true")!)
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
                let task = session.downloadTask(with: request)
                task.taskDescription = "\(id.uuidString)|\(offset)"
                chunkOffsets[id] = offset
                lastSample[id] = (Date(), offset)
                tasks[id] = task
                task.resume()
            } catch {
                fail(id, error.localizedDescription)
            }
            finishBackgroundEventsIfIdle()
        }
    }

    private func appendChunk(_ id: UUID, from temp: URL, status: Int) {
        let offset = chunkOffsets[id] ?? partialSize(id)
        guard status == 206 || (status == 200 && offset == 0) else {
            if status == 401 || status == 403 {
                // Token rejected: force a refresh on the next attempt by
                // expiring the cached token, then retry the same chunk.
                let retries = (authRetries[id] ?? 0) + 1
                authRetries[id] = retries
                tasks[id] = nil
                if retries > 2 {
                    fail(id, "Drive sign-in expired. Sign in again in Settings, then Resume.")
                } else {
                    UserDefaults.standard.set(0, forKey: "googleDriveTokenExpiry")
                    startChunk(id)
                }
            } else if status == 416, let record = records.first(where: { $0.id == id }),
                      record.total > 0, partialSize(id) >= record.total {
                finalize(id)
            } else {
                fail(id, "Drive download failed (HTTP \(status))")
            }
            return
        }
        do {
            let partial = partialURL(id)
            if !FileManager.default.fileExists(atPath: partial.path) {
                FileManager.default.createFile(atPath: partial.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: partial)
            try handle.seekToEnd()
            let reader = try FileHandle(forReadingFrom: temp)
            while true {
                let data = try reader.read(upToCount: 4 * 1024 * 1024) ?? Data()
                if data.isEmpty { break }
                try handle.write(contentsOf: data)
            }
            try reader.close()
            try handle.close()
        } catch {
            fail(id, error.localizedDescription)
            return
        }
        tasks[id] = nil
        authRetries[id] = nil
        let size = partialSize(id)
        update(id) { $0.done = size }
        if let record = records.first(where: { $0.id == id }) {
            if record.total > 0, size >= record.total {
                finalize(id)
                return
            }
            if record.total == 0 {
                // Unknown total: a short chunk means EOF.
                let chunkBytes = size - offset
                if chunkBytes < Self.chunkSize {
                    finalize(id)
                    return
                }
            }
        }
        updateActivity(id)
        startChunk(id)
    }

    private func finalize(_ id: UUID) {
        guard let record = records.first(where: { $0.id == id }) else { return }
        var destination = downloads.appendingPathComponent(record.name)
        var n = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = downloads.appendingPathComponent("\(n) \(record.name)")
            n += 1
        }
        do {
            try FileManager.default.moveItem(at: partialURL(id), to: destination)
        } catch {
            fail(id, error.localizedDescription)
            return
        }
        tasks[id] = nil
        speeds[id] = nil
        update(id) {
            $0.state = "Done"
            $0.done = max($0.done, $0.total)
            $0.savedPath = destination.path
        }
        updateActivity(id, endAfter: 30)
        let content = UNMutableNotificationContent()
        content.title = "Download complete"
        content.body = record.name
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "drive-done-\(id.uuidString)", content: content, trigger: nil))
        finishBackgroundEventsIfIdle()
    }

    private func fail(_ id: UUID, _ message: String) {
        tasks[id] = nil
        speeds[id] = nil
        update(id) { $0.state = "Failed: \(message)"; $0.done = partialSize(id) }
        updateActivity(id)
        finishBackgroundEventsIfIdle()
    }

    private func update(_ id: UUID, _ change: (inout Record) -> Void) {
        if let i = records.firstIndex(where: { $0.id == id }) {
            change(&records[i])
            persist()
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: Self.recordsKey)
        }
    }

    private func finishBackgroundEventsIfIdle() {
        // Call once event handling (incl. starting the next chunk) is done;
        // the background tasks themselves keep running without us.
        guard let completion = backgroundCompletion, starting.isEmpty, !reconciling else { return }
        backgroundCompletion = nil
        completion()
    }

    // MARK: - Live Activity

    private func updateActivity(_ id: UUID, endAfter seconds: TimeInterval? = nil) {
        guard #available(iOS 16.1, *),
              let record = records.first(where: { $0.id == id }) else { return }
        let state = DriveDownloadAttributes.ContentState(
            fileName: record.name,
            downloadedBytes: record.done,
            totalBytes: record.total,
            speedBytesPerSecond: speeds[id] ?? 0,
            state: record.isDone ? "Done" : record.isPaused ? "Paused" : record.isFailed ? "Failed" : "Running")
        let existing = Activity<DriveDownloadAttributes>.activities
            .first { $0.attributes.downloadID == id.uuidString }
        Task {
            if let existing {
                if let seconds {
                    await existing.end(using: state,
                                       dismissalPolicy: .after(Date().addingTimeInterval(seconds)))
                } else {
                    await existing.update(using: state)
                }
            } else if seconds == nil, ActivityAuthorizationInfo().areActivitiesEnabled {
                _ = try? Activity.request(
                    attributes: DriveDownloadAttributes(downloadID: id.uuidString),
                    contentState: state,
                    pushType: nil)
            }
        }
    }

    private func endActivity(_ id: UUID) {
        guard #available(iOS 16.1, *) else { return }
        Task {
            for activity in Activity<DriveDownloadAttributes>.activities
            where activity.attributes.downloadID == id.uuidString {
                await activity.end(using: nil, dismissalPolicy: .immediate)
            }
        }
    }
}

extension DriveDownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard let id = Self.parseTaskDescription(downloadTask.taskDescription).id else { return }
        Task { @MainActor in
            let offset = self.chunkOffsets[id] ?? 0
            let done = offset + totalBytesWritten
            let now = Date()
            if let (lastDate, lastBytes) = self.lastSample[id] {
                let dt = now.timeIntervalSince(lastDate)
                if dt >= 0.5 {
                    self.speeds[id] = Double(max(0, done - lastBytes)) / dt
                    self.lastSample[id] = (now, done)
                    self.update(id) { $0.done = done }
                    if now.timeIntervalSince(self.lastActivityUpdate[id] ?? .distantPast) >= 2 {
                        self.lastActivityUpdate[id] = now
                        self.updateActivity(id)
                    }
                }
            } else {
                self.lastSample[id] = (now, done)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        guard let id = Self.parseTaskDescription(downloadTask.taskDescription).id else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        // The temp file is deleted when this returns; move it synchronously.
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("drive-chunk-\(id.uuidString)-\(UUID().uuidString)")
        try? FileManager.default.moveItem(at: location, to: staging)
        Task { @MainActor in
            defer { try? FileManager.default.removeItem(at: staging) }
            guard let record = self.records.first(where: { $0.id == id }) else { return }
            if record.isPaused {
                self.tasks[id] = nil
                return
            }
            self.appendChunk(id, from: staging, status: status)
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let error, let id = Self.parseTaskDescription(task.taskDescription).id else { return }
        let nsError = error as NSError
        Task { @MainActor in
            self.tasks[id] = nil
            guard let record = self.records.first(where: { $0.id == id }),
                  record.isActive else { return }
            if nsError.code == NSURLErrorCancelled {
                return // pause/cancel already handled
            }
            // Transient network loss: waitsForConnectivity usually prevents
            // this, but retry the chunk from the partial size after a delay.
            let transient: Set<Int> = [
                NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
                NSURLErrorTimedOut, NSURLErrorCannotConnectToHost,
                NSURLErrorDNSLookupFailed, NSURLErrorDataNotAllowed
            ]
            if transient.contains(nsError.code) {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if self.records.first(where: { $0.id == id })?.isActive == true {
                    self.startChunk(id)
                }
            } else {
                self.fail(id, error.localizedDescription)
            }
            self.finishBackgroundEventsIfIdle()
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            self.finishBackgroundEventsIfIdle()
        }
    }
}
