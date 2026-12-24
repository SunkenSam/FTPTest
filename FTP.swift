import Foundation

struct FTPError: LocalizedError { let text: String; var errorDescription: String? { text } }

struct Item: Identifiable, Hashable {
    var id: String { name }
    let name: String, isDir: Bool, isLink: Bool, size: Int64, date: String, stamp: String
}

/// Active-mode FTP. One connection per task, used from one thread.
final class FTP {
    var log: (String) -> Void = { _ in }
    private var ctrl: Int32 = -1
    private var localIP = ""
    private var buffer = Data()

    private func fail(_ what: String) -> FTPError { FTPError(text: "\(what): \(String(cString: strerror(errno)))") }

    private func address(_ ip: String, _ port: UInt16) throws -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &a.sin_addr) == 1 else { throw FTPError(text: "Enter a numeric router IP") }
        return a
    }

    private func withAddr<T>(_ a: inout sockaddr_in, _ body: (UnsafeMutablePointer<sockaddr>, socklen_t) -> T) -> T {
        withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    private func setOptions(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var t = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
    }

    private func wait(_ fd: Int32, _ event: Int32, _ what: String) throws {
        var p = pollfd(fd: fd, events: Int16(event), revents: 0)
        if poll(&p, 1, 15000) <= 0 { throw FTPError(text: "\(what): timed out") }
    }

    func open(host: String, user: String, password: String) throws {
        var remote = try address(host, 21)
        ctrl = socket(AF_INET, SOCK_STREAM, 0)
        setOptions(ctrl)
        let fd = ctrl
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        if withAddr(&remote, { Darwin.connect(fd, $0, $1) }) != 0 {
            if errno != EINPROGRESS { throw fail("Connect (check Wi-Fi and Local Network access)") }
            try wait(fd, POLLOUT, "Connect")
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            if err != 0 { errno = err; throw fail("Connect") }
        }
        _ = fcntl(fd, F_SETFL, flags)
        var local = sockaddr_in()
        _ = withAddr(&local) { p, len in var l = len; return getsockname(fd, p, &l) }
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &local.sin_addr, &text, socklen_t(INET_ADDRSTRLEN))
        localIP = String(cString: text)
        try expect(reply(), [220])
        var r = try command("USER \(user)")
        if r.code == 331 { r = try command("PASS \(password)", shown: "PASS ****") }
        try expect(r, [230])
        try simple("TYPE I", [200])
    }

    func quit() {
        if ctrl >= 0 { Darwin.close(ctrl); ctrl = -1 }
    }

    private func decode(_ d: Data) -> String {
        String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1) ?? ""
    }

    private func line() throws -> String {
        while true {
            if let i = buffer.firstIndex(of: 10) {
                let out = decode(Data(buffer[buffer.startIndex..<i]))
                buffer = Data(buffer[buffer.index(after: i)...])
                return out.trimmingCharacters(in: .newlines)
            }
            var chunk = [UInt8](repeating: 0, count: 1024)
            let n = recv(ctrl, &chunk, chunk.count, 0)
            if n <= 0 { throw FTPError(text: "Router stopped replying") }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }

    private func reply() throws -> (code: Int, text: String) {
        var l = try line()
        log("< " + l)
        let code = Int(l.prefix(3)) ?? 0
        if l.dropFirst(3).first == "-" {
            repeat { l = try line() } while !l.hasPrefix("\(code) ")
        }
        return (code, l)
    }

    @discardableResult
    private func command(_ c: String, shown: String? = nil) throws -> (code: Int, text: String) {
        if c.contains("\r") || c.contains("\n") { throw FTPError(text: "Invalid name") }
        log("> " + (shown ?? c))
        let bytes = Array((c + "\r\n").utf8)
        if send(ctrl, bytes, bytes.count, 0) != bytes.count { throw fail("Send") }
        return try reply()
    }

    private func expect(_ r: (code: Int, text: String), _ ok: [Int]) throws {
        if !ok.contains(r.code) { throw FTPError(text: r.text) }
    }

    func simple(_ c: String, _ ok: [Int]) throws { try expect(command(c), ok) }

    private func transfer(_ c: String, offset: Int64 = 0, allowAbort: Bool = false, _ body: (Int32) throws -> Void) throws {
        let server = socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(server) }
        var a = try address(localIP, 0)
        guard withAddr(&a, { Darwin.bind(server, $0, $1) }) == 0, Darwin.listen(server, 1) == 0 else { throw fail("Listen") }
        _ = withAddr(&a) { p, len in var l = len; return getsockname(server, p, &l) }
        let port = Int(UInt16(bigEndian: a.sin_port))
        let ip = localIP.replacingOccurrences(of: ".", with: ",")
        try simple("PORT \(ip),\(port / 256),\(port % 256)", [200])
        if offset > 0 { try simple("REST \(offset)", [350]) }
        try simple(c, [125, 150])
        try wait(server, POLLIN, "Router did not connect back")
        let fd = accept(server, nil, nil)
        guard fd >= 0 else { throw fail("Accept") }
        setOptions(fd)
        do { try body(fd) } catch { Darwin.close(fd); throw error }
        Darwin.close(fd)
        try expect(reply(), allowAbort ? [226, 250, 426, 450, 451] : [226, 250])
    }

    private func receive(_ fd: Int32, _ use: (Data) throws -> Void) throws {
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n == 0 { return }
            if n < 0 { throw fail("Receive") }
            try use(Data(chunk[0..<n]))
        }
    }

    func list(_ path: String) throws -> [Item] {
        var all = Data()
        try transfer("MLSD \(path)") { try receive($0) { all.append($0) } }
        return decode(all).components(separatedBy: .newlines).compactMap { line in
            guard let space = line.firstIndex(of: " ") else { return nil }
            var facts: [String: String] = [:]
            for f in line[..<space].split(separator: ";") {
                let kv = f.split(separator: "=", maxSplits: 1)
                if kv.count == 2 { facts[kv[0].lowercased()] = String(kv[1]) }
            }
            let name = String(line[line.index(after: space)...])
            let type = (facts["type"] ?? "").lowercased()
            if name == "." || name == ".." || type == "cdir" || type == "pdir" { return nil }
            let link = type.contains("link")
            let m = facts["modify"] ?? ""
            let date = m.count >= 8 ? "\(m.prefix(4))-\(m.dropFirst(4).prefix(2))-\(m.dropFirst(6).prefix(2))" : ""
            return Item(name: name, isDir: type == "dir" || link, isLink: link, size: Int64(facts["size"] ?? "") ?? 0, date: date, stamp: m)
        }
    }

    func download(_ remote: String, to url: URL, progress: (Int64) throws -> Void) throws {
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        var done = Int64(try file.seekToEnd())
        try transfer("RETR \(remote)", offset: done) { fd in
            try receive(fd) { d in
                try file.write(contentsOf: d)
                done += Int64(d.count)
                try progress(done)
            }
        }
    }

    func size(_ remote: String) throws -> Int64 {
        let r = try command("SIZE \(remote)")
        try expect(r, [213])
        guard let value = Int64(r.text.dropFirst(4).trimmingCharacters(in: .whitespaces)) else {
            throw FTPError(text: "Router did not report a file size")
        }
        return value
    }

    /// Streams at most maxBytes starting at offset. The chunk handler returns
    /// false when the consumer has gone away, so the FTP data socket can be
    /// closed early instead of downloading the rest of a large media file.
    func stream(_ remote: String, offset: Int64, maxBytes: Int64, chunk: (Data) throws -> Bool) throws {
        var remaining = maxBytes
        try transfer("RETR \(remote)", offset: offset, allowAbort: true) { fd in
            var buffer = [UInt8](repeating: 0, count: 262144)
            while remaining > 0 {
                let wanted = Int(min(Int64(buffer.count), remaining))
                let count = recv(fd, &buffer, wanted, 0)
                if count == 0 { return }
                if count < 0 { throw fail("Receive") }
                remaining -= Int64(count)
                if try !chunk(Data(buffer[0..<count])) { return }
            }
        }
    }

    func upload(_ url: URL, to remote: String, resume: Bool, progress: (Int64) throws -> Void) throws {
        var done: Int64 = 0
        if resume {
            let r = try command("SIZE \(remote)")
            if r.code == 213 { done = Int64(r.text.dropFirst(4)) ?? 0 }
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        try file.seek(toOffset: UInt64(done))
        try transfer("\(done > 0 ? "APPE" : "STOR") \(remote)") { fd in
            while let d = try file.read(upToCount: 65536), !d.isEmpty {
                try d.withUnsafeBytes { p in
                    var sent = 0
                    while sent < p.count {
                        let n = send(fd, p.baseAddress! + sent, p.count - sent, 0)
                        if n <= 0 { throw fail("Send file") }
                        sent += n
                    }
                }
                done += Int64(d.count)
                try progress(done)
            }
        }
    }

    func remove(_ item: Item, in folder: String) throws {
        let p = join(folder, item.name)
        if item.isDir && !item.isLink {
            for child in try list(p) { try remove(child, in: p) }
            try simple("RMD \(p)", [250])
        } else {
            try simple("DELE \(p)", [250])
        }
    }
}

func join(_ folder: String, _ name: String) -> String { folder.hasSuffix("/") ? folder + name : folder + "/" + name }
