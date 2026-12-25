import SwiftUI
import UIKit
import AVFoundation
import AVKit
import MediaPlayer
import CoreImage.CIFilterBuiltins
import MobileVLCKit

let audioTypes: Set<String> = ["mp3", "m4a", "aac", "wav", "wave", "flac", "aif", "aiff", "caf", "alac", "ogg", "oga", "opus", "wma", "mka", "ape", "mp2", "amr", "awb", "dts", "ac3", "eac3", "m4b", "aax"]
let videoTypes: Set<String> = ["mp4", "mov", "m4v", "3gp", "3gpp", "mkv", "webm", "avi", "wmv", "flv", "ts", "m2ts", "mts", "mpg", "mpeg", "ogv", "divx", "vob", "rm", "rmvb", "asf", "f4v"]
let mediaTypes: Set<String> = audioTypes.union(videoTypes)

func isAudioFile(_ name: String) -> Bool { audioTypes.contains(ext(name)) }
func isVideoFile(_ name: String) -> Bool { videoTypes.contains(ext(name)) }
func isMediaFile(_ name: String) -> Bool { mediaTypes.contains(ext(name)) }

private func mediaContentType(_ name: String) -> String {
    switch ext(name) {
    case "mp4", "m4v": return "video/mp4"
    case "mov": return "video/quicktime"
    case "3gp", "3gpp": return "video/3gpp"
    case "mp3": return "audio/mpeg"
    case "m4a", "alac": return "audio/mp4"
    case "aac": return "audio/aac"
    case "wav", "wave": return "audio/wav"
    case "flac": return "audio/flac"
    case "aif", "aiff": return "audio/aiff"
    case "caf": return "audio/x-caf"
    case "mkv": return "video/x-matroska"
    case "webm": return "video/webm"
    case "avi": return "video/x-msvideo"
    case "wmv": return "video/x-ms-wmv"
    case "flv": return "video/x-flv"
    case "ts", "m2ts", "mts": return "video/mp2t"
    case "mpg", "mpeg": return "video/mpeg"
    case "ogv": return "video/ogg"
    case "ogg", "oga": return "audio/ogg"
    case "opus": return "audio/opus"
    case "wma": return "audio/x-ms-wma"
    case "mka": return "audio/x-matroska"
    default: return "application/octet-stream"
    }
}

/// Loopback-only HTTP server exposing remote FTP media with byte-range seeking
/// (PORT + REST <offset> + RETR <file>) for MobileVLCKit and AVURLAsset.
final class FTPStreamProxy {
    static let shared = FTPStreamProxy()

    private struct Entry {
        let remote: String
        var size: Int64
        let name: String
        let host: String
        let user: String
        let password: String
        var driveFileID: String? = nil
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var entryOrder: [String] = []
    private var serverFD: Int32 = -1
    private var port: UInt16 = 0
    private let transferGate = DispatchSemaphore(value: 4)

    private init() {}

    func url(remote: String, size: Int64, name: String) -> URL? {
        guard startIfNeeded() else { return nil }
        let defaults = UserDefaults.standard
        let entry = Entry(
            remote: remote,
            size: size,
            name: name,
            host: defaults.string(forKey: "host") ?? "192.168.1.1",
            user: defaults.string(forKey: "user") ?? "admin",
            password: Keychain.load()
        )
        let token = UUID().uuidString
        lock.lock()
        entries[token] = entry
        entryOrder.append(token)
        while entryOrder.count > 1000 {
            let old = entryOrder.removeFirst()
            entries.removeValue(forKey: old)
        }
        let currentPort = port
        lock.unlock()

        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(currentPort)
        components.path = "/\(token)/\(name)"
        return components.url
    }

    func driveURL(fileID: String, size: Int64, name: String) -> URL? {
        guard startIfNeeded() else { return nil }
        let entry = Entry(remote: "", size: size, name: name, host: "", user: "", password: "", driveFileID: fileID)
        let token = UUID().uuidString
        lock.lock()
        entries[token] = entry
        entryOrder.append(token)
        while entryOrder.count > 1000 {
            let old = entryOrder.removeFirst()
            entries.removeValue(forKey: old)
        }
        let currentPort = port
        lock.unlock()
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(currentPort)
        components.path = "/\(token)/\(name)"
        return components.url
    }

    private func startIfNeeded() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if serverFD >= 0 && port > 0 { return true }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            return false
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            Darwin.close(fd)
            return false
        }
        serverFD = fd
        port = UInt16(bigEndian: actual.sin_port)
        Thread.detachNewThread { [weak self] in
            self?.acceptLoop(fd)
        }
        return true
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handle(client)
                Darwin.close(client)
            }
        }
    }

    private func entry(for token: String) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        return entries[token]
    }

    private func updateSize(_ size: Int64, for token: String) {
        lock.lock()
        entries[token]?.size = size
        lock.unlock()
    }

    private func handle(_ fd: Int32) {
        guard let request = readRequest(fd) else { return }
        let lines = request.components(separatedBy: "\r\n")
        guard let first = lines.first else { return }
        let parts = first.split(separator: " ").map(String.init)
        guard parts.count >= 2 else { return }
        let method = parts[0].uppercased()
        guard method == "GET" || method == "HEAD" else {
            send(fd, status: "405 Method Not Allowed", headers: [:], body: Data())
            return
        }

        let path = parts[1].split(separator: "?").first.map(String.init) ?? parts[1]
        let components = path.split(separator: "/").map(String.init)
        guard let token = components.first, var entry = entry(for: token) else {
            send(fd, status: "404 Not Found", headers: [:], body: Data())
            return
        }

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range:") {
                rangeHeader = String(line.dropFirst("range:".count)).trimmingCharacters(in: .whitespaces)
            }
        }

        if entry.size <= 0, entry.driveFileID == nil {
            transferGate.wait()
            defer { transferGate.signal() }
            do {
                let ftp = FTP()
                defer { ftp.quit() }
                try ftp.open(host: entry.host, user: entry.user, password: entry.password)
                entry.size = try ftp.size(entry.remote)
                updateSize(entry.size, for: token)
            } catch {
                send(fd, status: "502 Bad Gateway", headers: [:], body: Data(error.localizedDescription.utf8))
                return
            }
        }
        guard entry.size > 0 else {
            send(fd, status: "404 Not Found", headers: [:], body: Data())
            return
        }

        var start: Int64 = 0
        var end: Int64 = entry.size - 1
        var partial = false
        if let rangeHeader, rangeHeader.lowercased().hasPrefix("bytes=") {
            let spec = String(rangeHeader.dropFirst("bytes=".count)).split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            if bounds.count == 2 {
                if bounds[0].isEmpty {
                    guard let suffix = Int64(bounds[1]), suffix > 0 else {
                        send(fd, status: "416 Range Not Satisfiable", headers: ["Content-Range": "bytes */\(entry.size)"], body: Data())
                        return
                    }
                    start = max(0, entry.size - suffix)
                    end = entry.size - 1
                    partial = true
                } else {
                    guard let requestedStart = Int64(bounds[0]) else {
                        send(fd, status: "416 Range Not Satisfiable", headers: ["Content-Range": "bytes */\(entry.size)"], body: Data())
                        return
                    }
                    start = requestedStart
                    if bounds[1].isEmpty {
                        end = entry.size - 1
                    } else {
                        guard let requestedEnd = Int64(bounds[1]) else {
                            send(fd, status: "416 Range Not Satisfiable", headers: ["Content-Range": "bytes */\(entry.size)"], body: Data())
                            return
                        }
                        end = min(entry.size - 1, requestedEnd)
                    }
                    partial = true
                }
            } else {
                send(fd, status: "416 Range Not Satisfiable", headers: ["Content-Range": "bytes */\(entry.size)"], body: Data())
                return
            }
        }
        guard start >= 0, start < entry.size, end >= start else {
            send(
                fd,
                status: "416 Range Not Satisfiable",
                headers: ["Content-Range": "bytes */\(entry.size)"],
                body: Data()
            )
            return
        }

        let length = end - start + 1
        var headers: [String: String] = [
            "Content-Type": mediaContentType(entry.name),
            "Content-Length": "\(length)",
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-store",
            "Connection": "close",
            "Content-Disposition": "inline"
        ]
        if partial {
            headers["Content-Range"] = "bytes \(start)-\(end)/\(entry.size)"
        }
        if method == "HEAD" {
            send(fd, status: partial ? "206 Partial Content" : "200 OK", headers: headers, body: Data())
            return
        }

        transferGate.wait()
        defer { transferGate.signal() }
        var headersSent = false
        do {
            if let driveFileID = entry.driveFileID {
                // Folio principle: exact ranges direct from Drive, in bounded
                // chunks, never a whole-file download fallback.
                var cursor = start
                while cursor <= end {
                    let chunkEnd = min(end, cursor + 4 * 1024 * 1024 - 1)
                    let data = try DriveStore.fetchRange(fileID: driveFileID, start: cursor, end: chunkEnd)
                    if !headersSent {
                        headersSent = true
                        guard send(fd, status: partial ? "206 Partial Content" : "200 OK", headers: headers, body: Data()) else { return }
                    }
                    guard sendAll(fd, data) else { return }
                    cursor += Int64(data.count)
                    if data.isEmpty { break }
                }
                if !headersSent {
                    send(fd, status: "502 Bad Gateway", headers: [:], body: Data("Empty stream from Drive".utf8))
                }
                return
            }
            let ftp = FTP()
            defer { ftp.quit() }
            try ftp.open(host: entry.host, user: entry.user, password: entry.password)
            try ftp.stream(entry.remote, offset: start, maxBytes: length) { data in
                if !headersSent {
                    headersSent = true
                    guard self.send(fd, status: partial ? "206 Partial Content" : "200 OK", headers: headers, body: Data()) else {
                        return false
                    }
                }
                return self.sendAll(fd, data)
            }
            if !headersSent {
                send(fd, status: "502 Bad Gateway", headers: [:], body: Data("Empty stream from router".utf8))
            }
        } catch {
            if !headersSent {
                send(fd, status: "502 Bad Gateway", headers: [:], body: Data(error.localizedDescription.utf8))
            }
            return
        }
    }

    private func readRequest(_ fd: Int32) -> String? {
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while data.count < 65536 {
            let count = recv(fd, &chunk, chunk.count, 0)
            if count == 0 { return nil }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            data.append(contentsOf: chunk[0..<count])
            if data.range(of: Data("\r\n\r\n".utf8)) != nil {
                return String(data: data, encoding: .utf8)
            }
        }
        return nil
    }

    @discardableResult
    private func send(_ fd: Int32, status: String, headers: [String: String], body: Data) -> Bool {
        var text = "HTTP/1.1 \(status)\r\n"
        for (key, value) in headers.sorted(by: { $0.key < $1.key }) {
            text += "\(key): \(value)\r\n"
        }
        if headers["Content-Length"] == nil {
            text += "Content-Length: \(body.count)\r\n"
        }
        if headers["Connection"] == nil {
            text += "Connection: close\r\n"
        }
        text += "\r\n"
        return sendAll(fd, Data(text.utf8)) && (body.isEmpty || sendAll(fd, body))
    }

    private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < data.count {
                let count = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if count <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                sent += count
            }
            return true
        }
    }
}

// MARK: - Media Models

struct MediaSubtitleOption: Identifiable, Hashable {
    var id: String { url.absoluteString }
    let name: String
    let url: URL
}

struct MediaQueueItem: Identifiable, Hashable {
    var id: String { resumeKey }
    let title: String
    let url: URL
    let isVideo: Bool
    let resumeKey: String
    var subtitles: [MediaSubtitleOption] = []
    var lyrics: [MediaSubtitleOption] = []
}

enum MediaRepeatMode: String, CaseIterable {
    case off = "Off"
    case all = "All"
    case one = "One"
}

/// VyseTV-parity PictureShape aspect & crop presets.
enum PictureShape: String, CaseIterable, Identifiable {
    case fit = "Fit"
    case fill = "Fill"
    case stretch = "Stretch"
    case ratio16x9 = "16:9"
    case ratio4x3 = "4:3"
    case ratio21x9 = "21:9"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .fit: return "Original proportions"
        case .fill: return "Edge-to-edge crop"
        case .stretch: return "Fill entire display"
        case .ratio16x9: return "Widescreen TV"
        case .ratio4x3: return "Classic academy"
        case .ratio21x9: return "Ultrawide cinema"
        }
    }

    var icon: String {
        switch self {
        case .fit: return "rectangle.inset.filled"
        case .fill: return "arrow.up.left.and.arrow.down.right"
        case .stretch: return "rectangle.fill"
        case .ratio16x9: return "tv"
        case .ratio4x3: return "squareshape"
        case .ratio21x9: return "film"
        }
    }

    var shouldPersist: Bool {
        self == .fit || self == .fill || self == .stretch
    }
}

struct VideoChapter: Identifiable, Hashable {
    let id: Int
    let name: String
    let start: Double
    let duration: Double
}

// MARK: - Persistent System Volume Bridge (iOS 16+ Safe)

final class SystemVolumeBridge {
    static let shared = SystemVolumeBridge()
    private var volumeView: MPVolumeView?
    private weak var slider: UISlider?

    private init() {}

    private func ensureAttached() {
        if let slider, slider.window != nil { return }
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) ??
            UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first else {
            return
        }
        let view = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        window.addSubview(view)
        volumeView = view
        slider = view.subviews.compactMap { $0 as? UISlider }.first
    }

    var currentVolume: Float {
        AVAudioSession.sharedInstance().outputVolume
    }

    func setVolume(_ value: Float) {
        ensureAttached()
        let clamped = min(1, max(0, value))
        slider?.setValue(clamped, animated: false)
        slider?.sendActions(for: .valueChanged)
    }

    @discardableResult
    func adjust(by delta: Float) -> Float {
        let next = min(1, max(0, currentVolume + delta))
        setVolume(next)
        return next
    }
}

// MARK: - MediaController

final class MediaController: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    @Published var isPlaying = false
    @Published var isBuffering = true
    @Published var current: Double = 0
    @Published var duration: Double = 0
    @Published var rate: Float = 1
    @Published var title = ""
    @Published var artist = ""
    @Published var artwork: UIImage?
    @Published var error = ""
    @Published var queue: [MediaQueueItem] = []
    @Published var queueIndex = 0
    @Published var currentURL: URL?
    @Published var hasMedia = false
    @Published var isExpanded = false
    @Published var shuffle = false
    @Published var repeatMode: MediaRepeatMode = .off
    @Published var audioTracks: [(index: Int, name: String)] = []
    @Published var subtitleTracks: [(index: Int, name: String)] = []
    @Published var currentAudioTrack = -1
    @Published var currentSubtitleTrack = -1
    @Published var subtitleDelay = 0
    @Published var subtitleScale = 100
    @Published var pictureShape: PictureShape = {
        let raw = UserDefaults.standard.string(forKey: "vyse_picture_shape") ?? PictureShape.fit.rawValue
        return PictureShape(rawValue: raw) ?? .fit
    }()
    @Published var chapters: [VideoChapter] = []

    static let shared = MediaController()
    var currentItem: MediaQueueItem? { queue.indices.contains(queueIndex) ? queue[queueIndex] : nil }
    var canPrevious: Bool { queueIndex > 0 || repeatMode == .all || current > 5 }
    var canNext: Bool { queueIndex < queue.count - 1 || repeatMode == .all || (shuffle && queue.count > 1) }

    var audioFormatLabel: String {
        guard let item = currentItem else { return "" }
        let fileExt = ext(item.title).uppercased()
        return fileExt.isEmpty ? "AUDIO" : fileExt
    }

    var isLosslessAudio: Bool {
        guard let item = currentItem else { return false }
        let lossless: Set<String> = ["flac", "alac", "wav", "wave", "aif", "aiff", "ape"]
        return lossless.contains(ext(item.title))
    }

    var onEnded: (() -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?

    private lazy var vlc: VLCMediaPlayer = {
        let player = VLCMediaPlayer()
        player.delegate = self
        return player
    }()
    private var timer: Timer?
    private var resumeKey = ""
    private var pendingResume: Double = 0
    private var lastSavedSecond = -1
    private var isVideo = false
    private var didEnd = false
    private var lastViewportSize: CGSize = .zero
    private var attemptedArtworkURL: String? = nil

    // Monotonic high-precision clock anchor for 60fps word-by-word lyrics interpolation
    private var clockAnchorTime: Double = 0
    private var clockAnchorHostTime: CFTimeInterval = CACurrentMediaTime()

    // Owned C-string buffers for VLC videoAspectRatio / videoCropGeometry (prevents strdup leaks)
    private var aspectRatioPtr: UnsafeMutablePointer<CChar>?
    private var cropGeometryPtr: UnsafeMutablePointer<CChar>?
    private var artworkTask: Task<Void, Never>?

    override init() {
        super.init()
        vlc.delegate = self
    }

    deinit {
        if let aspectRatioPtr { free(aspectRatioPtr) }
        if let cropGeometryPtr { free(cropGeometryPtr) }
    }

    /// Smoothly interpolated playback clock in seconds for 60fps word-synced lyrics.
    func interpolatedTime() -> Double {
        guard isPlaying, !isBuffering else { return current }
        let elapsed = max(0, CACurrentMediaTime() - clockAnchorHostTime)
        let projected = clockAnchorTime + elapsed * Double(rate)
        if duration > 0 {
            return min(duration, max(0, projected))
        }
        return max(0, projected)
    }

    private func anchorClock(to seconds: Double) {
        clockAnchorTime = max(0, seconds)
        clockAnchorHostTime = CACurrentMediaTime()
    }

    func attachDrawable(_ view: UIView) {
        if (vlc.drawable as? UIView) !== view {
            vlc.drawable = view
        }
    }

    func detachDrawable(_ view: UIView) {
        if (vlc.drawable as? UIView) === view {
            vlc.drawable = nil
        }
    }

    func setQueue(_ items: [MediaQueueItem], startAt index: Int) {
        guard items.indices.contains(index) else { return }
        if queue == items && queueIndex == index && hasMedia && currentURL == items[index].url {
            return
        }
        queue = items
        queueIndex = index
        let item = items[index]
        configure(url: item.url, title: item.title, isVideo: item.isVideo, resumeKey: item.resumeKey)
    }

    func playQueueItem(at index: Int) {
        guard queue.indices.contains(index) else { return }
        queueIndex = index
        let item = queue[index]
        configure(url: item.url, title: item.title, isVideo: item.isVideo, resumeKey: item.resumeKey)
    }

    func next() {
        guard !queue.isEmpty else { return }
        if shuffle && queue.count > 1 {
            var nextIndex = queueIndex
            while nextIndex == queueIndex { nextIndex = Int.random(in: queue.indices) }
            playQueueItem(at: nextIndex)
        } else if queueIndex < queue.count - 1 {
            playQueueItem(at: queueIndex + 1)
        } else if repeatMode == .all {
            playQueueItem(at: 0)
        }
    }

    func previous() {
        guard !queue.isEmpty else { return }
        if current > 5 {
            seek(to: 0)
        } else if queueIndex > 0 {
            playQueueItem(at: queueIndex - 1)
        } else if repeatMode == .all {
            playQueueItem(at: queue.count - 1)
        }
    }

    func close() {
        stop(savePosition: true)
        artworkTask?.cancel()
        artworkTask = nil
        attemptedArtworkURL = nil
        vlc.media = nil
        vlc.drawable = nil
        hasMedia = false
        isExpanded = false
        currentURL = nil
        queue = []
        queueIndex = 0
        chapters = []
        audioTracks = []
        subtitleTracks = []
        currentAudioTrack = -1
        currentSubtitleTrack = -1
        subtitleDelay = 0
        title = ""
        artist = ""
        artwork = nil
        error = ""
        current = 0
        duration = 0
        didEnd = false
        resumeKey = ""
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func setAudioTrack(_ index: Int) {
        vlc.currentAudioTrackIndex = Int32(index)
        currentAudioTrack = index
    }

    func setSubtitleTrack(_ index: Int) {
        vlc.currentVideoSubTitleIndex = Int32(index)
        currentSubtitleTrack = index
    }

    func loadExternalSubtitle(_ option: MediaSubtitleOption) {
        vlc.addPlaybackSlave(option.url, type: .subtitle, enforce: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.refreshTracks()
        }
    }

    func setSubtitleDelay(_ milliseconds: Int) {
        subtitleDelay = milliseconds
        vlc.currentVideoSubTitleDelay = milliseconds * 1000
    }

    func setSubtitleScale(_ scale: Int) {
        subtitleScale = max(50, min(200, scale))
        // MobileVLCKit applies freetype-rel-fontsize on media load; reload position seamlessly if needed
        let savedTime = current
        if let item = currentItem, item.isVideo {
            configure(url: item.url, title: item.title, isVideo: true, resumeKey: item.resumeKey)
            if savedTime > 1 {
                pendingResume = savedTime
            }
        }
    }

    /// Leak-free VyseTV PictureShape application using real viewport aspect ratio.
    func applyPictureShape(_ shape: PictureShape, viewportSize: CGSize? = nil) {
        pictureShape = shape
        if shape.shouldPersist {
            UserDefaults.standard.set(shape.rawValue, forKey: "vyse_picture_shape")
        }
        if let size = viewportSize, size.width > 10, size.height > 10 {
            lastViewportSize = size
        }

        let size = lastViewportSize.width > 10 ? lastViewportSize : UIScreen.main.bounds.size
        let w = max(1, Int(round(size.width)))
        let h = max(1, Int(round(size.height)))
        let viewportRatio = "\(w):\(h)"

        switch shape {
        case .fit:
            vlc.scaleFactor = 0
            setVLCString(nil, storage: &cropGeometryPtr) { self.vlc.videoCropGeometry = $0 }
            setVLCString(nil, storage: &aspectRatioPtr) { self.vlc.videoAspectRatio = $0 }
        case .fill:
            vlc.scaleFactor = 0
            setVLCString(nil, storage: &aspectRatioPtr) { self.vlc.videoAspectRatio = $0 }
            setVLCString(viewportRatio, storage: &cropGeometryPtr) { self.vlc.videoCropGeometry = $0 }
        case .stretch:
            vlc.scaleFactor = 0
            setVLCString(nil, storage: &cropGeometryPtr) { self.vlc.videoCropGeometry = $0 }
            setVLCString(viewportRatio, storage: &aspectRatioPtr) { self.vlc.videoAspectRatio = $0 }
        case .ratio16x9:
            vlc.scaleFactor = 0
            setVLCString(nil, storage: &cropGeometryPtr) { self.vlc.videoCropGeometry = $0 }
            setVLCString("16:9", storage: &aspectRatioPtr) { self.vlc.videoAspectRatio = $0 }
        case .ratio4x3:
            vlc.scaleFactor = 0
            setVLCString(nil, storage: &cropGeometryPtr) { self.vlc.videoCropGeometry = $0 }
            setVLCString("4:3", storage: &aspectRatioPtr) { self.vlc.videoAspectRatio = $0 }
        case .ratio21x9:
            vlc.scaleFactor = 0
            setVLCString(nil, storage: &cropGeometryPtr) { self.vlc.videoCropGeometry = $0 }
            setVLCString("21:9", storage: &aspectRatioPtr) { self.vlc.videoAspectRatio = $0 }
        }
    }

    private func setVLCString(
        _ value: String?,
        storage: inout UnsafeMutablePointer<CChar>?,
        assign: (UnsafeMutablePointer<CChar>?) -> Void
    ) {
        let old = storage
        if let value, !value.isEmpty {
            let ptr = strdup(value)
            storage = ptr
            assign(ptr)
        } else {
            storage = nil
            assign(nil)
        }
        if let old {
            free(old)
        }
    }

    private func refreshTracks() {
        let audioIndexes = (vlc.audioTrackIndexes as? [NSNumber]) ?? []
        let audioNames = (vlc.audioTrackNames as? [String]) ?? []
        let newAudio = zip(audioIndexes, audioNames).map { (index: $0.intValue, name: $1) }
        if newAudio.map(\.index) != audioTracks.map(\.index) || newAudio.map(\.name) != audioTracks.map(\.name) {
            audioTracks = newAudio
        }
        let subtitleIndexes = (vlc.videoSubTitlesIndexes as? [NSNumber]) ?? []
        let subtitleNames = (vlc.videoSubTitlesNames as? [String]) ?? []
        let newSubtitles = zip(subtitleIndexes, subtitleNames).map { (index: $0.intValue, name: $1) }
        if newSubtitles.map(\.index) != subtitleTracks.map(\.index) || newSubtitles.map(\.name) != subtitleTracks.map(\.name) {
            subtitleTracks = newSubtitles
        }
        let newAudioIndex = Int(vlc.currentAudioTrackIndex)
        if newAudioIndex != currentAudioTrack { currentAudioTrack = newAudioIndex }
        let newSubtitleIndex = Int(vlc.currentVideoSubTitleIndex)
        if newSubtitleIndex != currentSubtitleTrack { currentSubtitleTrack = newSubtitleIndex }

        if isVideo && chapters.isEmpty && duration > 0 {
            let titleIdx = vlc.currentTitleIndex
            if titleIdx >= 0,
               let rawChapters = vlc.chapterDescriptions(ofTitle: titleIdx) as? [[String: Any]],
               rawChapters.count > 1 {
                var parsed: [VideoChapter] = []
                for (i, ch) in rawChapters.enumerated() {
                    let name = (ch[VLCChapterDescriptionName] as? String) ?? "Chapter \(i + 1)"
                    let startMs = (ch[VLCChapterDescriptionTimeOffset] as? NSNumber)?.doubleValue ?? 0
                    let durMs = (ch[VLCChapterDescriptionDuration] as? NSNumber)?.doubleValue ?? 0
                    parsed.append(VideoChapter(id: i, name: name, start: startMs / 1000.0, duration: durMs / 1000.0))
                }
                chapters = parsed
            }
        }
    }

    func configure(url: URL, title: String, isVideo: Bool, resumeKey: String) {
        stop(savePosition: true)
        artworkTask?.cancel()
        self.attemptedArtworkURL = nil
        self.title = title
        self.artist = ""
        self.artwork = nil
        self.error = ""
        self.current = 0
        self.duration = 0
        self.chapters = []
        self.audioTracks = []
        self.subtitleTracks = []
        self.currentAudioTrack = -1
        self.currentSubtitleTrack = -1
        self.subtitleDelay = 0
        self.isBuffering = true
        self.isVideo = isVideo
        self.resumeKey = resumeKey
        self.pendingResume = UserDefaults.standard.double(forKey: resumeKey)
        self.didEnd = false
        self.currentURL = url
        self.hasMedia = true
        lastSavedSecond = -1
        anchorClock(to: 0)

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: isVideo ? .moviePlayback : .default)
            try session.setActive(true)
        } catch {
            self.error = error.localizedDescription
        }

        let media = VLCMedia(url: url)
        media.addOptions([
            "network-caching": 3000,
            "http-reconnect": true,
            "freetype-rel-fontsize": max(8, 1600 / max(50, subtitleScale))
        ])
        vlc.media = media
        vlc.rate = rate
        installRemoteCommands()
        startTimer()
        play()

        if isVideo {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self else { return }
                self.applyPictureShape(self.pictureShape)
            }
        } else {
            loadArtworkFallback(url: url)
        }
    }

    private func loadArtworkFallback(url: URL) {
        artworkTask?.cancel()
        artworkTask = Task.detached(priority: .utility) { [weak self] in
            let asset = AVURLAsset(url: url)
            guard let metadata = try? await asset.load(.commonMetadata) else { return }
            var foundImage: UIImage?
            var foundArtist: String?
            var foundTitle: String?

            for item in metadata {
                if item.commonKey == .commonKeyArtwork,
                   let data = try? await item.load(.dataValue),
                   let img = UIImage(data: data) {
                    foundImage = img
                } else if item.commonKey == .commonKeyArtist,
                          let str = try? await item.load(.stringValue), !str.isEmpty {
                    foundArtist = str
                } else if item.commonKey == .commonKeyTitle,
                          let str = try? await item.load(.stringValue), !str.isEmpty {
                    foundTitle = str
                }
            }

            guard !Task.isCancelled else { return }
            let resolvedImage = foundImage
            let resolvedArtist = foundArtist
            let resolvedTitle = foundTitle
            let controller = self
            await MainActor.run {
                guard let controller, controller.currentURL == url else { return }
                if controller.artwork == nil, let resolvedImage { controller.artwork = resolvedImage }
                if controller.artist.isEmpty, let resolvedArtist { controller.artist = resolvedArtist }
                if let resolvedTitle, !resolvedTitle.isEmpty, controller.title == controller.currentItem?.title {
                    controller.title = resolvedTitle
                }
                controller.updateNowPlaying()
            }
        }
    }

    func play() {
        vlc.play()
        vlc.rate = rate
        isPlaying = true
        anchorClock(to: current)
        updateNowPlaying()
    }

    func pause() {
        vlc.pause()
        isPlaying = false
        anchorClock(to: current)
        savePosition(force: true)
        updateNowPlaying()
    }

    func toggle() {
        if isPlaying { pause() } else { play() }
    }

    func seek(to seconds: Double) {
        let target = min(max(0, seconds), max(0, duration))
        didEnd = false
        current = target
        anchorClock(to: target)
        pendingResume = 0
        vlc.time = VLCTime(int: Int32(target * 1000))
        savePosition(force: true)
        updateNowPlaying()
    }

    func skip(_ seconds: Double) {
        seek(to: current + seconds)
    }

    func setRate(_ newRate: Float) {
        anchorClock(to: interpolatedTime())
        rate = newRate
        vlc.rate = newRate
        updateNowPlaying()
    }

    func stop(savePosition shouldSave: Bool = false) {
        if shouldSave { savePosition(force: true) }
        timer?.invalidate()
        timer = nil
        vlc.stop()
        isPlaying = false
    }

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch self.vlc.state {
            case .playing:
                self.isPlaying = true
                self.isBuffering = false
                self.anchorClock(to: self.current)
            case .paused:
                self.isPlaying = false
                self.isBuffering = false
                self.anchorClock(to: self.current)
            case .buffering, .opening:
                self.isBuffering = true
            case .ended:
                self.isPlaying = false
                self.isBuffering = false
                if !self.didEnd {
                    self.didEnd = true
                    if !self.resumeKey.isEmpty {
                        UserDefaults.standard.removeObject(forKey: self.resumeKey)
                    }
                    if self.repeatMode == .one {
                        self.didEnd = false
                        if let item = self.currentItem {
                            self.configure(url: item.url, title: item.title, isVideo: item.isVideo, resumeKey: item.resumeKey)
                        } else {
                            self.seek(to: 0)
                            self.play()
                        }
                    } else if self.canNext {
                        self.next()
                    } else {
                        self.onEnded?()
                    }
                }
            case .error:
                self.isPlaying = false
                self.isBuffering = false
                self.error = "VLC couldn’t play this file."
            default:
                break
            }
            self.refresh()
        }
    }

    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.refresh()
        }
    }

    private func startTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func refresh() {
        var nowPlayingDirty = false
        let length = vlc.media?.length.intValue ?? 0
        if length > 0 {
            let newDuration = Double(length) / 1000
            if abs(newDuration - duration) > 0.1 {
                duration = newDuration
                nowPlayingDirty = true
            }
        }
        let time = vlc.time.intValue
        if time >= 0 {
            let newCurrent = Double(time) / 1000
            if abs(newCurrent - current) > 0.001 {
                current = newCurrent
                anchorClock(to: newCurrent)
            }
        }
        let state = vlc.state
        let nowPlaying = vlc.isPlaying
        if nowPlaying != isPlaying && !(state == .opening || state == .buffering) {
            isPlaying = nowPlaying
            nowPlayingDirty = true
        }
        if (nowPlaying || state == .playing) && isBuffering {
            isBuffering = false
        }
        if (nowPlaying || state == .playing) && abs(vlc.rate - rate) > 0.01 {
            vlc.rate = rate
        }
        if pendingResume > 5, duration > 0, (state == .playing || state == .paused) {
            let target = pendingResume
            pendingResume = 0
            if target < duration - 10 {
                seek(to: target)
            }
        }
        if loadMetadataIfNeeded() {
            nowPlayingDirty = true
        }
        refreshTracks()
        savePosition()
        if nowPlayingDirty {
            updateNowPlaying()
        }
    }

    @discardableResult
    private func loadMetadataIfNeeded() -> Bool {
        guard let metadata = vlc.media?.metaDictionary else { return false }
        var changed = false
        if let value = metadata[VLCMetaInformationTitle] as? String, !value.isEmpty, value != title {
            title = value
            changed = true
        }
        if let value = metadata[VLCMetaInformationArtist] as? String, !value.isEmpty, value != artist {
            artist = value
            changed = true
        }
        if artwork == nil, let value = metadata[VLCMetaInformationArtworkURL] as? String,
           let url = URL(string: value), url.isFileURL,
           value != attemptedArtworkURL {
            attemptedArtworkURL = value
            let expectedURL = self.currentURL
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let data = try? Data(contentsOf: url), let img = UIImage(data: data) else { return }
                DispatchQueue.main.async {
                    guard let self, self.currentURL == expectedURL, self.artwork == nil else { return }
                    self.artwork = img
                    self.updateNowPlaying()
                }
            }
        }
        return changed
    }

    private func savePosition(force: Bool = false) {
        guard !didEnd, !resumeKey.isEmpty, current > 0 else { return }
        let second = Int(current)
        guard force || abs(second - lastSavedSecond) >= 5 else { return }
        lastSavedSecond = second
        if duration > 0 && current > duration - 10 {
            UserDefaults.standard.removeObject(forKey: resumeKey)
        } else {
            UserDefaults.standard.set(current, forKey: resumeKey)
        }
    }

    private func installRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = canNext
        center.previousTrackCommand.isEnabled = canPrevious
        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [10]
        center.changePlaybackPositionCommand.isEnabled = true

        center.playCommand.removeTarget(nil)
        center.pauseCommand.removeTarget(nil)
        center.togglePlayPauseCommand.removeTarget(nil)
        center.nextTrackCommand.removeTarget(nil)
        center.previousTrackCommand.removeTarget(nil)
        center.skipForwardCommand.removeTarget(nil)
        center.skipBackwardCommand.removeTarget(nil)
        center.changePlaybackPositionCommand.removeTarget(nil)

        center.playCommand.addTarget { [weak self] _ in self?.play(); return .success }
        center.pauseCommand.addTarget { [weak self] _ in self?.pause(); return .success }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in self?.toggle(); return .success }
        center.nextTrackCommand.addTarget { [weak self] _ in self?.next(); return .success }
        center.previousTrackCommand.addTarget { [weak self] _ in self?.previous(); return .success }
        center.skipForwardCommand.addTarget { [weak self] _ in self?.skip(10); return .success }
        center.skipBackwardCommand.addTarget { [weak self] _ in self?.skip(-10); return .success }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let event = event as? MPChangePlaybackPositionCommandEvent {
                self?.seek(to: event.positionTime)
            }
            return .success
        }
    }

    private func updateNowPlaying() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: current,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0,
            MPNowPlayingInfoPropertyMediaType: isVideo ? MPNowPlayingInfoMediaType.video.rawValue : MPNowPlayingInfoMediaType.audio.rawValue
        ]
        if !artist.isEmpty {
            info[MPMediaItemPropertyArtist] = artist
        }
        if let artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
    }
}

// MARK: - Shared UIKit Bridges & Helpers

struct VLCVideoView: UIViewRepresentable {
    let controller: MediaController

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        controller.attachDrawable(view)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        controller.attachDrawable(view)
    }

    static func dismantleUIView(_ view: UIView, coordinator: ()) {
        MediaController.shared.detachDrawable(view)
    }
}

struct AirPlayRoutePickerView: UIViewRepresentable {
    var tintColor: UIColor = .white
    var activeTintColor: UIColor = UIColor(Theme.accent)

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = tintColor
        picker.activeTintColor = activeTintColor
        picker.prioritizesVideoDevices = false
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = tintColor
        uiView.activeTintColor = activeTintColor
    }
}

enum MediaPlayerHelper {
    static func setOrientation(_ orientation: UIInterfaceOrientationMask) {
        AppDelegate.orientationLock = orientation
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientation))
            scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }

    static func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds > 0 else { return "0:00" }
        let total = Int(seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    private static let endTimeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    static func endsAtText(remaining seconds: Double) -> String {
        guard seconds.isFinite && seconds > 10 else { return "" }
        let finish = Date().addingTimeInterval(seconds)
        return "Ends \(endTimeFormatter.string(from: finish))"
    }

    static func speedText(_ rate: Float) -> String {
        let formatted = String(format: "%.2f", rate)
            .replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
        return "\(formatted)×"
    }
}

// MARK: - MediaPlayerView Router

struct MediaPlayerView: View {
    let queue: [MediaQueueItem]
    let startIndex: Int
    let sessionOnly: Bool
    var onMinimize: (() -> Void)? = nil
    @ObservedObject private var controller = MediaController.shared
    @State private var didLockLandscape = false

    init(queue: [MediaQueueItem], startIndex: Int, sessionOnly: Bool = false, onMinimize: (() -> Void)? = nil) {
        self.queue = queue
        self.startIndex = startIndex
        self.sessionOnly = sessionOnly
        self.onMinimize = onMinimize
    }

    private var isVideo: Bool {
        controller.currentItem?.isVideo ?? (queue.indices.contains(startIndex) && queue[startIndex].isVideo)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if isVideo {
                VideoPlayerView()
            } else {
                MusicPlayerView(onMinimize: onMinimize)
            }
            if !controller.error.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title)
                        .foregroundColor(Theme.rose)
                    Text(controller.error)
                        .font(.subheadline)
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("Retry") {
                            if let item = controller.currentItem {
                                controller.configure(url: item.url, title: item.title, isVideo: item.isVideo, resumeKey: item.resumeKey)
                            }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 36)
                        .background(Theme.sage, in: Capsule())

                        Button("Close") {
                            controller.close()
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 36)
                        .background(Color.white.opacity(0.2), in: Capsule())
                    }
                }
                .padding(20)
                .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .padding(.horizontal, 28)
            }
        }
        .onAppear {
            if !sessionOnly {
                controller.setQueue(queue, startAt: startIndex)
            }
            if isVideo {
                didLockLandscape = true
                MediaPlayerHelper.setOrientation(.landscape)
            }
        }
        .onChange(of: isVideo) { video in
            if video {
                didLockLandscape = true
                MediaPlayerHelper.setOrientation(.landscape)
            } else if didLockLandscape {
                didLockLandscape = false
                MediaPlayerHelper.setOrientation(.all)
            }
        }
        .onDisappear {
            if didLockLandscape || isVideo {
                didLockLandscape = false
                MediaPlayerHelper.setOrientation(.all)
            }
        }
    }
}

// MARK: - Floating MiniPlayerView

struct MiniPlayerView: View {
    @ObservedObject private var controller = MediaController.shared
    @ObservedObject private var themeStore = ThemeStore.shared

    var body: some View {
        if controller.hasMedia && !controller.isExpanded {
            let accentColor = themeStore.current.accent
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Theme.raisedCard)
                    if let artwork = controller.artwork {
                        Image(uiImage: artwork).resizable().scaledToFill()
                    } else {
                        Image(systemName: controller.currentItem?.isVideo == true ? "play.rectangle.fill" : "music.note")
                            .foregroundColor(accentColor)
                    }
                }
                .frame(width: 46, height: 46)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    Text(controller.title.isEmpty ? (controller.currentItem?.title ?? "Playing") : controller.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    if !controller.artist.isEmpty {
                        Text(controller.artist)
                            .font(.caption2)
                            .foregroundColor(Theme.softText)
                            .lineLimit(1)
                    }
                    GeometryReader { g in
                        let frac = controller.duration > 0 ? min(1, max(0, controller.current / controller.duration)) : 0
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.14))
                            Capsule().fill(accentColor).frame(width: g.size.width * frac)
                        }
                    }
                    .frame(height: 3)
                }

                HStack(spacing: 10) {
                    Button { controller.previous() } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.subheadline)
                    }
                    .disabled(!controller.canPrevious)
                    .opacity(controller.canPrevious ? 1 : 0.35)

                    Button {
                        Theme.haptic(.light)
                        controller.toggle()
                    } label: {
                        Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.black)
                            .frame(width: 36, height: 36)
                            .background(accentColor, in: Circle())
                    }

                    Button { controller.next() } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.subheadline)
                    }
                    .disabled(!controller.canNext)
                    .opacity(controller.canNext ? 1 : 0.35)

                    Button { controller.close() } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundColor(Theme.softText)
                            .frame(width: 24, height: 24)
                    }
                }
            }
            .foregroundColor(Theme.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .background(Theme.raisedCard.opacity(0.75), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(accentColor.opacity(0.28), lineWidth: 1))
            .shadow(color: Color.black.opacity(0.32), radius: 14, x: 0, y: 6)
            .padding(.horizontal, 12)
            .onTapGesture {
                controller.isExpanded = true
            }
        }
    }
}

// MARK: - Artwork Color Extraction

extension UIImage {
    private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

    private func renderAverageRGBA() -> [UInt8]? {
        guard let input = CIImage(image: self) else { return nil }
        let extent = input.extent
        guard !extent.isEmpty, !extent.isNull, !extent.isInfinite else { return nil }
        guard let filter = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: input,
            kCIInputExtentKey: CIVector(cgRect: extent)
        ]), let output = filter.outputImage else { return nil }
        var bitmap = [UInt8](repeating: 0, count: 4)
        Self.sharedCIContext.render(output, toBitmap: &bitmap, rowBytes: 4,
                                    bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                    format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        return bitmap
    }

    var averageColor: UIColor? {
        guard let bitmap = renderAverageRGBA() else { return nil }
        let lift: (UInt8) -> CGFloat = { value in
            min(1, CGFloat(value) / 255 * 0.72 + 0.34)
        }
        return UIColor(red: lift(bitmap[0]), green: lift(bitmap[1]), blue: lift(bitmap[2]), alpha: 1)
    }

    var darkDominantColor: UIColor? {
        guard let bitmap = renderAverageRGBA() else { return nil }
        let darken: (UInt8) -> CGFloat = { value in
            max(0.04, CGFloat(value) / 255 * 0.32)
        }
        return UIColor(red: darken(bitmap[0]), green: darken(bitmap[1]), blue: darken(bitmap[2]), alpha: 1)
    }
}