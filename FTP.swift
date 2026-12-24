import Foundation

struct FTPError: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

struct Item: Identifiable {
    let id = UUID()
    let name: String
    let isDir: Bool
}

/// Blocking FTP client, active mode only. Use from one background queue.
final class FTP {
    var log: (String) -> Void = { _ in }
    private var ctrl: Int32 = -1
    private var localIP = ""
    private var buffer = Data()

    private func fail(_ what: String) -> FTPError {
        let code = errno
        return FTPError(text: "\(what): \(String(cString: strerror(code))) (\(code))")
    }

    private func address(_ ip: String, _ port: UInt16) throws -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &a.sin_addr) == 1 else { throw FTPError(text: "Enter a numeric IP, like 192.168.1.1") }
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
        var t = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
    }

    private func wait(_ fd: Int32, _ event: Int32, _ what: String) throws {
        var p = pollfd(fd: fd, events: Int16(event), revents: 0)
        let n = poll(&p, 1, 15000)
        if n == 0 { throw FTPError(text: "\(what): timed out after 15 s") }
        if n < 0 { throw fail(what) }
    }

    func open(host: String, user: String, password: String) throws {
        shut()
        var remote = try address(host, 21)
        ctrl = socket(AF_INET, SOCK_STREAM, 0)
        guard ctrl >= 0 else { throw fail("socket") }
        setOptions(ctrl)
        log("Connecting to \(host):21")
        let flags = fcntl(ctrl, F_GETFL, 0)
        _ = fcntl(ctrl, F_SETFL, flags | O_NONBLOCK)
        let fd = ctrl
        if withAddr(&remote, { Darwin.connect(fd, $0, $1) }) != 0 {
            if errno != EINPROGRESS { throw fail("Connect (if iOS asked for Local Network, allow it and retry)") }
            try wait(ctrl, POLLOUT, "Connect")
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(ctrl, SOL_SOCKET, SO_ERROR, &err, &len)
            if err != 0 { errno = err; throw fail("Connect (check Local Network permission)") }
        }
        _ = fcntl(ctrl, F_SETFL, flags)

        // The IP the router must connect back to
        var local = sockaddr_in()
        _ = withAddr(&local) { p, len in var l = len; return getsockname(fd, p, &l) }
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &local.sin_addr, &text, socklen_t(INET_ADDRSTRLEN))
        localIP = String(cString: text)
        log("iPhone IP: \(localIP)")

        try expect(reply(), [220])
        var r = try command("USER \(user)")
        if r.code == 331 { r = try command("PASS \(password)", shown: "PASS ****") }
        try expect(r, [230])
    }

    func shut() {
        if ctrl >= 0 { Darwin.close(ctrl); ctrl = -1 }
        buffer = Data()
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
            if n == 0 { throw FTPError(text: "Router closed the connection") }
            if n < 0 { throw fail("Waiting for reply") }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }

    private func reply() throws -> (code: Int, text: String) {
        var l = try line()
        log("< " + l)
        var all = l
        let code = Int(l.prefix(3)) ?? 0
        if l.dropFirst(3).first == "-" {
            repeat {
                l = try line()
                log("< " + l)
                all += "\n" + l
            } while !l.hasPrefix("\(code) ")
        }
        return (code, all)
    }

    @discardableResult
    func command(_ c: String, shown: String? = nil) throws -> (code: Int, text: String) {
        guard ctrl >= 0 else { throw FTPError(text: "Not connected") }
        log("> " + (shown ?? c))
        let bytes = Array((c + "\r\n").utf8)
        if send(ctrl, bytes, bytes.count, 0) != bytes.count { throw fail("Send") }
        return try reply()
    }

    private func expect(_ r: (code: Int, text: String), _ ok: [Int]) throws {
        if !ok.contains(r.code) { throw FTPError(text: "Router said: \(r.text)") }
    }

    func path() throws -> String {
        let t = try command("PWD").text
        let parts = t.components(separatedBy: "\"")
        return parts.count > 2 ? parts[1] : t
    }

    func change(to name: String?) throws {
        try expect(command(name.map { "CWD \($0)" } ?? "CDUP"), [200, 250])
    }

    func list() throws -> [Item] {
        let server = socket(AF_INET, SOCK_STREAM, 0)
        guard server >= 0 else { throw fail("socket") }
        defer { Darwin.close(server) }
        var a = try address(localIP, 0)
        guard withAddr(&a, { Darwin.bind(server, $0, $1) }) == 0 else { throw fail("bind") }
        guard Darwin.listen(server, 1) == 0 else { throw fail("listen") }
        _ = withAddr(&a) { p, len in var l = len; return getsockname(server, p, &l) }
        let port = Int(UInt16(bigEndian: a.sin_port))
        let ip = localIP.replacingOccurrences(of: ".", with: ",")

        try expect(command("PORT \(ip),\(port / 256),\(port % 256)"), [200])
        try expect(command("LIST"), [125, 150])
        try wait(server, POLLIN, "Router did not connect back")
        let data = accept(server, nil, nil)
        guard data >= 0 else { throw fail("accept") }
        setOptions(data)
        log("Router connected back on port \(port)")

        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = recv(data, &chunk, chunk.count, 0)
            if n == 0 { break }
            if n < 0 { let e = fail("Reading list"); Darwin.close(data); throw e }
            received.append(contentsOf: chunk[0..<n])
        }
        Darwin.close(data)
        try expect(reply(), [226, 250])

        let lines = decode(received).components(separatedBy: .newlines).filter { !$0.isEmpty }
        lines.prefix(20).forEach { log("  " + $0) }
        return lines.compactMap(parse)
    }

    private func parse(_ l: String) -> Item? {
        // Unix style has 8 fields before the name, DOS style has 3
        let unix = "dl-bcps".contains(l.first ?? " ")
        var rest = Substring(l)
        var fields: [Substring] = []
        for _ in 0..<(unix ? 8 : 3) {
            rest = rest.drop(while: { $0 == " " })
            let f = rest.prefix(while: { $0 != " " })
            if f.isEmpty { return nil }
            fields.append(f)
            rest = rest.dropFirst(f.count)
        }
        var name = String(rest.drop(while: { $0 == " " }))
        let link = l.hasPrefix("l")
        if link { name = name.components(separatedBy: " -> ")[0] }
        if name.isEmpty || name == "." || name == ".." { return nil }
        return Item(name: name, isDir: unix ? (l.hasPrefix("d") || link) : fields[2] == "<DIR>")
    }
}
