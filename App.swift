import SwiftUI
import UIKit
import Security

final class Flag { var on = false }

struct Job: Identifiable {
    let id = UUID()
    let upload: Bool
    let remote: String
    var local: URL
    let total: Int64
    var done: Int64 = 0
    var speed: Double = 0
    var state = "Waiting"
    var flag = Flag()
    var name: String { (remote as NSString).lastPathComponent }
    var isActive: Bool { state == "Waiting" || state == "Running" }
    var isDone: Bool { state == "Done" }
    var isFailed: Bool { !isActive && !isDone }
}

enum Keychain {
    static var query: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "routerfiles"] }
    static func save(_ s: String) {
        SecItemDelete(query as CFDictionary)
        var q = query
        q[kSecValueData as String] = Data(s.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }
    static func load() -> String {
        var q = query
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        SecItemCopyMatching(q as CFDictionary, &out)
        return (out as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
}

let downloads: URL = {
    let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Downloads")
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}()

final class Model: ObservableObject {
    @Published var path = "/"
    @Published var items: [Item] = []
    @Published var visited: [String: [Item]] = [:]
    @Published var jobs: [Job] = []
    @Published var moving: [String] = []
    @Published var error = ""
    @Published var busy = false
    @Published var connected = false
    @Published var lastConnected: Date?
    @Published var log: [String] = []
    @Published var password = Keychain.load()

    private let browse = DispatchQueue(label: "browse")
    private let queue = DispatchQueue(label: "transfer")

    func session(_ work: (FTP) throws -> Void) throws {
        let ftp = FTP()
        ftp.log = { l in DispatchQueue.main.async { self.log = Array((self.log + [l]).suffix(300)) } }
        defer { ftp.quit() }
        let d = UserDefaults.standard
        try ftp.open(host: d.string(forKey: "host") ?? "192.168.1.1", user: d.string(forKey: "user") ?? "admin", password: Keychain.load())
        try work(ftp)
    }

    func folderCount(for fullPath: String) -> Int? {
        visited[fullPath]?.count
    }

    /// Runs an action, then reloads the folder. Keeps cached items visible while refreshing.
    func run(to newPath: String? = nil, _ action: @escaping (FTP) throws -> Void = { _ in }) {
        let target = newPath ?? path
        if let cached = visited[target], target != path {
            items = cached
            path = target
        }
        busy = true
        error = ""
        browse.async {
            var message = ""
            var result: [Item]?
            var didConnect = false
            do {
                try self.session { ftp in
                    didConnect = true
                    do { try action(ftp) } catch { message = error.localizedDescription }
                    result = try ftp.list(target)
                }
            } catch { message = error.localizedDescription }
            DispatchQueue.main.async {
                if didConnect {
                    self.connected = true
                    self.lastConnected = Date()
                } else {
                    self.connected = false
                }
                if let r = result {
                    self.items = r
                    self.visited[target] = r
                    self.path = target
                }
                self.error = message
                self.busy = false
            }
        }
    }

    func enqueue(_ job: Job) {
        jobs.append(job)
        start(job.id)
    }

    func clearFinished() {
        jobs.removeAll { $0.isDone }
    }

    private func update(_ id: UUID, _ change: @escaping (inout Job) -> Void) {
        DispatchQueue.main.async {
            if let i = self.jobs.firstIndex(where: { $0.id == id }) { change(&self.jobs[i]) }
            UIApplication.shared.isIdleTimerDisabled = self.jobs.contains { $0.isActive }
        }
    }

    func start(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[i].flag = Flag()
        jobs[i].state = "Waiting"
        jobs[i].speed = 0
        let job = jobs[i]
        queue.async {
            if job.flag.on { return }
            self.update(id) { $0.state = "Running" }
            var lastTime = Date()
            var lastBytes: Int64 = job.done
            let progress: (Int64) throws -> Void = { n in
                if job.flag.on { throw FTPError(text: "Cancelled") }
                let now = Date()
                let dt = now.timeIntervalSince(lastTime)
                if dt > 0.25 {
                    let rate = Double(max(0, n - lastBytes)) / dt
                    lastTime = now
                    lastBytes = n
                    self.update(id) { $0.done = n; $0.speed = rate }
                }
            }
            do {
                var saved = job.local
                try self.session { ftp in
                    if job.upload {
                        try ftp.upload(job.local, to: job.remote, resume: job.done > 0, progress: progress)
                    } else {
                        let part = FileManager.default.temporaryDirectory.appendingPathComponent("\(id).part")
                        try ftp.download(job.remote, to: part, progress: progress)
                        saved = downloads.appendingPathComponent(job.name)
                        var n = 2
                        while FileManager.default.fileExists(atPath: saved.path) {
                            saved = downloads.appendingPathComponent("\(n) \(job.name)")
                            n += 1
                        }
                        try FileManager.default.moveItem(at: part, to: saved)
                    }
                }
                self.update(id) { $0.state = "Done"; $0.done = $0.total; $0.speed = 0; $0.local = saved }
                if job.upload { DispatchQueue.main.async { self.run() } }
            } catch {
                let m = error.localizedDescription
                self.update(id) { $0.state = m; $0.speed = 0 }
            }
        }
    }

    func cancel(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[i].flag.on = true
        jobs[i].state = "Cancelled"
        jobs[i].speed = 0
    }
}
