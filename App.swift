import SwiftUI
import UIKit
import Security

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _on = false
    var on: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _on }
        set { lock.lock(); _on = newValue; lock.unlock() }
    }
}

struct Job: Identifiable {
    let id = UUID()
    let upload: Bool
    let remote: String
    var local: URL
    var targetDir: URL? = nil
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
    @Published var searchHits: [(folder: String, item: Item)] = []
    @Published var searchingEverywhere = false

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

    func searchEverywhere(_ query: String) {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return }
        searchingEverywhere = true
        searchHits = []
        error = ""
        browse.async {
            var hits: [(folder: String, item: Item)] = []
            var queue = ["/"]
            var seen = Set<String>()
            do {
                try self.session { ftp in
                    while !queue.isEmpty && seen.count < 2000 && hits.count < 500 {
                        let folder = queue.removeFirst()
                        if seen.contains(folder) { continue }
                        seen.insert(folder)
                        let children = try ftp.list(folder)
                        DispatchQueue.main.async { self.visited[folder] = children }
                        for child in children {
                            if child.name.localizedCaseInsensitiveContains(needle) {
                                hits.append((folder: folder, item: child))
                            }
                            if child.isDir && !child.isLink {
                                queue.append(join(folder, child.name))
                            }
                        }
                        let snapshot = hits
                        DispatchQueue.main.async { self.searchHits = snapshot }
                    }
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async { self.error = message }
            }
            DispatchQueue.main.async {
                self.searchHits = hits
                self.searchingEverywhere = false
                self.connected = true
                self.lastConnected = Date()
            }
        }
    }

    func copyItem(_ item: Item, in folder: String) {
        let remote = join(folder, item.name)
        let base = (item.name as NSString).deletingPathExtension
        let pathExtension = (item.name as NSString).pathExtension
        var copyName = base + " copy" + (pathExtension.isEmpty ? "" : "." + pathExtension)
        var number = 2
        while items.contains(where: { $0.name == copyName }) {
            copyName = base + " copy \(number)" + (pathExtension.isEmpty ? "" : "." + pathExtension)
            number += 1
        }
        let destination = join(folder, copyName)
        browse.async {
            do {
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try self.session { ftp in
                    try ftp.download(remote, to: temp) { _ in }
                    try ftp.upload(temp, to: destination, resume: false) { _ in }
                }
                try? FileManager.default.removeItem(at: temp)
                DispatchQueue.main.async { self.run() }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async { self.error = message }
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
                        let destDir = job.targetDir ?? downloads
                        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
                        saved = destDir.appendingPathComponent(job.name)
                        var n = 2
                        while FileManager.default.fileExists(atPath: saved.path) {
                            saved = destDir.appendingPathComponent("\(n) \(job.name)")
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

    /// Recursively lists a remote folder and enqueues every nested file into matching subfolders under Downloads/.
    func downloadFolder(_ item: Item, in folder: String) {
        guard !item.name.isEmpty, item.name != ".", item.name != "..", !item.name.contains("/") else {
            error = "Invalid folder name."
            return
        }
        let remoteRoot = join(folder, item.name)
        let localRoot = downloads.appendingPathComponent(item.name).standardizedFileURL
        let rootPrefix = downloads.standardizedFileURL.path + "/"
        guard localRoot.path.hasPrefix(rootPrefix) else {
            error = "Invalid destination folder."
            return
        }
        browse.async {
            var found: [(remote: String, localDir: URL, size: Int64)] = []
            var seen = Set<String>()
            func walk(_ remote: String, _ localDir: URL, _ ftp: FTP, depth: Int) throws {
                guard depth < 64, seen.insert(remote).inserted else { return }
                let safeLocal = localDir.standardizedFileURL
                guard safeLocal.path == localRoot.path || safeLocal.path.hasPrefix(localRoot.path + "/") else { return }
                let children = try ftp.list(remote)
                try FileManager.default.createDirectory(at: safeLocal, withIntermediateDirectories: true)
                for child in children {
                    let childRemote = join(remote, child.name)
                    if child.isDir && !child.isLink {
                        try walk(childRemote, safeLocal.appendingPathComponent(child.name), ftp, depth: depth + 1)
                    } else if !child.isDir {
                        found.append((remote: childRemote, localDir: safeLocal, size: child.size))
                    }
                }
            }
            do {
                try self.session { ftp in
                    try walk(remoteRoot, localRoot, ftp, depth: 0)
                }
                DispatchQueue.main.async {
                    for f in found {
                        self.enqueue(Job(upload: false, remote: f.remote, local: f.localDir, targetDir: f.localDir, total: f.size))
                    }
                }
            } catch {
                let m = error.localizedDescription
                DispatchQueue.main.async { self.error = m }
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
