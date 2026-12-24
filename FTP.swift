import Foundation
import Security

struct FTPError: LocalizedError { let text: String; var errorDescription: String? { text } }

struct Item: Identifiable, Hashable {
    var id: String { name }
    let name: String, isDir: Bool, isLink: Bool, size: Int64, date: String, stamp: String
}


enum FTPTransferMode: String, CaseIterable, Identifiable {
    case port = "PORT"
    case pasv = "PASV"
    case epsv = "EPSV"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .port: return "Active (PORT)"
        case .pasv: return "Passive (PASV)"
        case .epsv: return "Extended Passive (EPSV)"
        }
    }
}

enum FTPEncryption: String, CaseIterable, Identifiable {
    case none = "None"
    case ftpes = "FTPES"
    case ftps = "FTPS"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "None"
        case .ftpes: return "FTPES (explicit TLS)"
        case .ftps: return "FTPS (implicit TLS)"
        }
    }
}

private func ftpSSLRead(_ connection: SSLConnectionRef, _ data: UnsafeMutableRawPointer, _ dataLength: UnsafeMutablePointer<Int>) -> OSStatus {
    let fd = Int32(Int(bitPattern: connection))
    let wanted = dataLength.pointee
    let count = recv(fd, data, wanted, 0)
    if count > 0 {
        dataLength.pointee = count
        return count == wanted ? errSecSuccess : errSSLWouldBlock
    }
    dataLength.pointee = 0
    if count == 0 { return errSSLClosedGraceful }
    return errno == EAGAIN || errno == EWOULDBLOCK ? errSSLWouldBlock : errSSLClosedAbort
}

private func ftpSSLWrite(_ connection: SSLConnectionRef, _ data: UnsafeRawPointer, _ dataLength: UnsafeMutablePointer<Int>) -> OSStatus {
    let fd = Int32(Int(bitPattern: connection))
    let wanted = dataLength.pointee
    let count = send(fd, data, wanted, 0)
    if count > 0 {
        dataLength.pointee = count
        return count == wanted ? errSecSuccess : errSSLWouldBlock
    }
    dataLength.pointee = 0
    return errno == EAGAIN || errno == EWOULDBLOCK ? errSSLWouldBlock : errSSLClosedAbort
}

/// Blocking socket with optional TLS. SecureTransport is used because FTPES
/// upgrades the existing control socket after AUTH TLS, and FTPS data sockets
/// need the same treatment after PORT/PASV/EPSV negotiation.
final class FTPSocket {
    private(set) var fd: Int32
    private var ssl: SSLContext?
    private let host: String
    private let allowSelfSigned: Bool

    init(fd: Int32, host: String, allowSelfSigned: Bool) {
        self.fd = fd
        self.host = host
        self.allowSelfSigned = allowSelfSigned
    }

    func startTLS() throws {
        guard ssl == nil else { return }
        guard let context = SSLCreateContext(nil, .clientSide, .streamType) else {
            throw FTPError(text: "Could not create TLS context")
        }
        ssl = context
        SSLSetIOFuncs(context, ftpSSLRead, ftpSSLWrite)
        SSLSetConnection(context, UnsafeMutableRawPointer(bitPattern: Int(fd)))
        host.withCString { _ = SSLSetPeerDomainName(context, $0, strlen($0)) }
        if allowSelfSigned {
            SSLSetSessionOption(context, .breakOnServerAuth, true)
        }
        while true {
            let status = SSLHandshake(context)
            if status == errSecSuccess { return }
            if status == errSSLServerAuthCompleted && allowSelfSigned { continue }
            if status == errSSLWouldBlock { continue }
            throw FTPError(text: "TLS handshake failed (\(status))")
        }
    }

    func read(max: Int) throws -> Data {
        var chunk = [UInt8](repeating: 0, count: max)
        if let ssl {
            var processed = 0
            let status = SSLRead(ssl, &chunk, max, &processed)
            if processed > 0 { return Data(chunk[0..<processed]) }
            if status == errSSLClosedGraceful || status == errSSLClosedNoNotify { return Data() }
            throw FTPError(text: "TLS receive failed (\(status))")
        }
        let count = recv(fd, &chunk, max, 0)
        if count == 0 { return Data() }
        if count < 0 { throw FTPError(text: "Receive: \(String(cString: strerror(errno)))") }
        return Data(chunk[0..<count])
    }

    func write(_ data: Data) throws {
        if let ssl {
            var sent = 0
            while sent < data.count {
                var processed = 0
                let status = data.withUnsafeBytes { raw in
                    SSLWrite(ssl, raw.baseAddress!.advanced(by: sent), data.count - sent, &processed)
                }
                if processed > 0 { sent += processed; continue }
                if status == errSSLWouldBlock { continue }
                throw FTPError(text: "TLS send failed (\(status))")
            }
            return
        }
        var sent = 0
        while sent < data.count {
            let count = data.withUnsafeBytes { raw in
                send(fd, raw.baseAddress!.advanced(by: sent), data.count - sent, 0)
            }
            if count <= 0 { throw FTPError(text: "Send: \(String(cString: strerror(errno)))") }
            sent += count
        }
    }

    func close() {
        if let ssl {
            SSLClose(ssl)
            self.ssl = nil
        }
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }
}

/// FTP client supporting PORT, PASV and EPSV, with optional FTPES/FTPS.
/// One connection per task, used from one thread.
final class FTP {
    var log: (String) -> Void = { _ in }
    private var ctrl: FTPSocket?
    private var localIP = ""
    private var host = ""
    private var transferMode: FTPTransferMode = .port
    private var encryption: FTPEncryption = .none
    private var allowSelfSigned = true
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

    private func connectSocket(ip: String, port: UInt16) throws -> FTPSocket {
        var remote = try address(ip, port)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw fail("Socket") }
        setOptions(fd)
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        if withAddr(&remote, { Darwin.connect(fd, $0, $1) }) != 0 {
            if errno != EINPROGRESS {
                let error = fail("Connect (check Wi-Fi and Local Network access)")
                Darwin.close(fd)
                throw error
            }
            do { try wait(fd, POLLOUT, "Connect") } catch { Darwin.close(fd); throw error }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            if err != 0 {
                errno = err
                let error = fail("Connect")
                Darwin.close(fd)
                throw error
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        var local = sockaddr_in()
        _ = withAddr(&local) { p, len in var l = len; return getsockname(fd, p, &l) }
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &local.sin_addr, &text, socklen_t(INET_ADDRSTRLEN))
        localIP = String(cString: text)
        return FTPSocket(fd: fd, host: host, allowSelfSigned: allowSelfSigned)
    }

    func open(host: String, user: String, password: String) throws {
        self.host = host
        let defaults = UserDefaults.standard
        transferMode = FTPTransferMode(rawValue: defaults.string(forKey: "ftpTransferMode") ?? "PORT") ?? .port
        encryption = FTPEncryption(rawValue: defaults.string(forKey: "ftpEncryption") ?? "None") ?? .none
        allowSelfSigned = defaults.object(forKey: "ftpAllowSelfSigned") == nil ? true : defaults.bool(forKey: "ftpAllowSelfSigned")
        var port = UInt16(clamping: defaults.integer(forKey: "ftpPort"))
        if port == 0 { port = encryption == .ftps ? 990 : 21 }
        if encryption == .ftps && port == 21 && defaults.integer(forKey: "ftpPort") == 21 {
            // Keep an explicitly entered 21; implicit TLS servers normally use 990,
            // which is selected automatically when the port field is left at 0/auto.
        }
        log("Connecting \(host):\(port) mode=\(transferMode.rawValue) encryption=\(encryption.rawValue)")
        ctrl = try connectSocket(ip: host, port: port)
        if encryption == .ftps {
            try ctrl?.startTLS()
        }
        try expect(reply(), [220])
        if encryption == .ftpes {
            try simple("AUTH TLS", [234])
            try ctrl?.startTLS()
        }
        if encryption != .none {
            try simple("PBSZ 0", [200])
            try simple("PROT P", [200])
        }
        var r = try command("USER \(user)")
        if r.code == 331 { r = try command("PASS \(password)", shown: "PASS ****") }
        try expect(r, [230])
        try simple("TYPE I", [200])
    }

    func quit() {
        ctrl?.close()
        ctrl = nil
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
            guard let ctrl else { throw FTPError(text: "Not connected") }
            let chunk = try ctrl.read(max: 1024)
            if chunk.isEmpty { throw FTPError(text: "Router stopped replying") }
            buffer.append(chunk)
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
        guard let ctrl else { throw FTPError(text: "Not connected") }
        try ctrl.write(Data((c + "\r\n").utf8))
        return try reply()
    }

    private func expect(_ r: (code: Int, text: String), _ ok: [Int]) throws {
        if !ok.contains(r.code) { throw FTPError(text: r.text) }
    }

    func simple(_ c: String, _ ok: [Int]) throws { try expect(command(c), ok) }

    private func transfer(_ c: String, offset: Int64 = 0, allowAbort: Bool = false, _ body: (FTPSocket) throws -> Void) throws {
        var listenFD: Int32 = -1
        var data: FTPSocket?
        defer {
            data?.close()
            if listenFD >= 0 { Darwin.close(listenFD) }
        }

        switch transferMode {
        case .port:
            listenFD = socket(AF_INET, SOCK_STREAM, 0)
            guard listenFD >= 0 else { throw fail("Socket") }
            var a = try address(localIP, 0)
            guard withAddr(&a, { Darwin.bind(listenFD, $0, $1) }) == 0, Darwin.listen(listenFD, 1) == 0 else { throw fail("Listen") }
            _ = withAddr(&a) { p, len in var l = len; return getsockname(listenFD, p, &l) }
            let port = Int(UInt16(bigEndian: a.sin_port))
            let ip = localIP.replacingOccurrences(of: ".", with: ",")
            try simple("PORT \(ip),\(port / 256),\(port % 256)", [200])
        case .pasv:
            let r = try command("PASV")
            try expect(r, [227])
            let numbers = r.text.split { !$0.isNumber }.compactMap { Int($0) }
            guard numbers.count >= 6 else { throw FTPError(text: "Invalid PASV reply: \(r.text)") }
            let values = Array(numbers.suffix(6))
            let ip = values[0..<4].map(String.init).joined(separator: ".")
            let port = UInt16(clamping: values[4] * 256 + values[5])
            data = try connectSocket(ip: ip, port: port)
        case .epsv:
            let r = try command("EPSV")
            try expect(r, [229])
            guard let open = r.text.firstIndex(of: "("), let close = r.text.lastIndex(of: ")") else {
                throw FTPError(text: "Invalid EPSV reply: \(r.text)")
            }
            let inside = String(r.text[r.text.index(after: open)..<close])
            let parts = inside.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count >= 4, let portValue = Int(parts[3]) else {
                throw FTPError(text: "Invalid EPSV reply: \(r.text)")
            }
            data = try connectSocket(ip: host, port: UInt16(clamping: portValue))
        }

        if offset > 0 { try simple("REST \(offset)", [350]) }
        try simple(c, [125, 150])

        if transferMode == .port {
            try wait(listenFD, POLLIN, "Router did not connect back")
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else { throw fail("Accept") }
            setOptions(fd)
            data = FTPSocket(fd: fd, host: host, allowSelfSigned: allowSelfSigned)
        }
        guard let data else { throw FTPError(text: "No data connection") }
        if encryption != .none {
            try data.startTLS()
        }
        try body(data)
        data.close()
        try expect(reply(), allowAbort ? [226, 250, 426, 450, 451] : [226, 250])
    }

    private func receive(_ socket: FTPSocket, _ use: (Data) throws -> Void) throws {
        while true {
            let chunk = try socket.read(max: 65536)
            if chunk.isEmpty { return }
            try use(chunk)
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
        try transfer("RETR \(remote)", offset: offset, allowAbort: true) { socket in
            while remaining > 0 {
                let wanted = Int(min(Int64(262144), remaining))
                let data = try socket.read(max: wanted)
                if data.isEmpty { return }
                remaining -= Int64(data.count)
                if try !chunk(data) { return }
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
        try transfer("\(done > 0 ? "APPE" : "STOR") \(remote)") { socket in
            while let d = try file.read(upToCount: 65536), !d.isEmpty {
                try socket.write(d)
                done += Int64(d.count)
                try progress(done)
            }
        }
    }

    func rename(_ from: String, to: String) throws {
        try simple("RNFR \(from)", [350])
        try simple("RNTO \(to)", [250])
    }

    func makeDirectory(_ path: String) throws {
        try simple("MKD \(path)", [257, 250])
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
