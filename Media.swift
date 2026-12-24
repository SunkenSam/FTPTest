import SwiftUI
import UIKit
import AVFoundation
import MediaPlayer
import MobileVLCKit
import MediaPlayer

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

/// AVPlayer cannot open ftp:// URLs, so remote media is exposed through a
/// loopback-only HTTP server. Each HTTP byte-range request becomes one
/// active-mode FTP transfer: PORT + REST <offset> + RETR <file>.
final class FTPStreamProxy {
    static let shared = FTPStreamProxy()

    private struct Entry {
        let remote: String
        var size: Int64
        let name: String
        let host: String
        let user: String
        let password: String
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

        if entry.size <= 0 {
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

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range:") {
                rangeHeader = String(line.dropFirst("range:".count)).trimmingCharacters(in: .whitespaces)
            }
        }

        var start: Int64 = 0
        var end: Int64 = entry.size - 1
        var partial = false
        if let rangeHeader, rangeHeader.hasPrefix("bytes=") {
            let spec = String(rangeHeader.dropFirst("bytes=".count)).split(separator: ",").first.map(String.init) ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            if bounds.count == 2 {
                if bounds[0].isEmpty, let suffix = Int64(bounds[1]), suffix > 0 {
                    start = max(0, entry.size - suffix)
                    end = entry.size - 1
                    partial = true
                } else if let requestedStart = Int64(bounds[0]) {
                    start = requestedStart
                    end = bounds[1].isEmpty ? entry.size - 1 : min(entry.size - 1, Int64(bounds[1]) ?? entry.size - 1)
                    partial = true
                }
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
        guard send(fd, status: partial ? "206 Partial Content" : "200 OK", headers: headers, body: Data()) else { return }
        if method == "HEAD" { return }

        transferGate.wait()
        defer { transferGate.signal() }
        do {
            let ftp = FTP()
            defer { ftp.quit() }
            try ftp.open(host: entry.host, user: entry.user, password: entry.password)
            try ftp.stream(entry.remote, offset: start, maxBytes: length) { data in
                self.sendAll(fd, data)
            }
        } catch {
            // Headers may already be on the wire. Closing the socket is the
            // clearest failure signal AVPlayer can act on; it will retry the
            // range if playback still needs those bytes.
            return
        }
    }

    private func readRequest(_ fd: Int32) -> String? {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while data.count < 65536 {
            let count = recv(fd, &chunk, chunk.count, 0)
            if count <= 0 { return nil }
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
}

enum MediaRepeatMode: String, CaseIterable {
    case off = "Off"
    case all = "All"
    case one = "One"
}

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

    static let shared = MediaController()
    var currentItem: MediaQueueItem? { queue.indices.contains(queueIndex) ? queue[queueIndex] : nil }
    var canPrevious: Bool { queueIndex > 0 || repeatMode == .all }
    var canNext: Bool { queueIndex < queue.count - 1 || repeatMode == .all || shuffle }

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

    override init() {
        super.init()
        vlc.delegate = self
    }

    func attachDrawable(_ view: UIView) {
        vlc.drawable = view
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
        hasMedia = false
        isExpanded = false
        currentURL = nil
        queue = []
        queueIndex = 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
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
        vlc.currentVideoSubTitleDelay = milliseconds
    }

    func setAspectFill(_ fill: Bool) {
        vlc.scaleFactor = fill ? 1.35 : 0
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
    }

    func configure(url: URL, title: String, isVideo: Bool, resumeKey: String) {
        stop(savePosition: true)
        self.title = title
        self.artist = ""
        self.artwork = nil
        self.error = ""
        self.current = 0
        self.duration = 0
        self.isBuffering = true
        self.isVideo = isVideo
        self.resumeKey = resumeKey
        self.pendingResume = UserDefaults.standard.double(forKey: resumeKey)
        self.didEnd = false
        self.currentURL = url
        self.hasMedia = true
        lastSavedSecond = -1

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
            "freetype-rel-fontsize": max(10, 10000 / max(50, subtitleScale))
        ])
        vlc.media = media
        vlc.rate = rate
        installRemoteCommands()
        startTimer()
        play()
    }

    func play() {
        vlc.play()
        vlc.rate = rate
        isPlaying = true
        updateNowPlaying()
    }

    func pause() {
        vlc.pause()
        isPlaying = false
        savePosition(force: true)
        updateNowPlaying()
    }

    func toggle() {
        if isPlaying { pause() } else { play() }
    }

    func seek(to seconds: Double) {
        let target = min(max(0, seconds), max(0, duration))
        current = target
        pendingResume = 0
        vlc.time = VLCTime(int: Int32(target * 1000))
        savePosition(force: true)
        updateNowPlaying()
    }

    func skip(_ seconds: Double) {
        seek(to: current + seconds)
    }

    func setRate(_ newRate: Float) {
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
            case .paused:
                self.isPlaying = false
                self.isBuffering = false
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
                        self.seek(to: 0)
                        self.play()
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
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    private func refresh() {
        let length = vlc.media?.length.intValue ?? 0
        if length > 0 {
            duration = Double(length) / 1000
        }
        let time = vlc.time.intValue
        if time >= 0 {
            current = Double(time) / 1000
        }
        isPlaying = vlc.isPlaying
        if vlc.isPlaying || vlc.state == .playing {
            isBuffering = false
        }
        if pendingResume > 5, duration > 0 {
            let target = pendingResume
            pendingResume = 0
            if target < duration - 10 {
                seek(to: target)
            }
        }
        loadMetadataIfNeeded()
        refreshTracks()
        savePosition()
    }

    private func loadMetadataIfNeeded() {
        guard let metadata = vlc.media?.metaDictionary else { return }
        if let value = metadata[VLCMetaInformationTitle] as? String, !value.isEmpty {
            title = value
        }
        if let value = metadata[VLCMetaInformationArtist] as? String {
            artist = value
        }
        if artwork == nil, let value = metadata[VLCMetaInformationArtworkURL] as? String,
           let url = URL(string: value), url.isFileURL,
           let data = try? Data(contentsOf: url) {
            artwork = UIImage(data: data)
        }
    }

    private func savePosition(force: Bool = false) {
        guard !resumeKey.isEmpty, current > 0 else { return }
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

private struct VLCVideoView: UIViewRepresentable {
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
}

struct MediaPlayerView: View {
    let queue: [MediaQueueItem]
    let startIndex: Int
    let sessionOnly: Bool
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var controller = MediaController.shared
    @State private var scrubValue: Double = 0
    @State private var scrubbing = false
    @State private var showControls = true
    @State private var locked = false
    @State private var fill = false
    @State private var fullscreen = false
    @State private var gestureText = ""
    @State private var hideTask: Task<Void, Never>?

    init(queue: [MediaQueueItem], startIndex: Int, sessionOnly: Bool = false) {
        self.queue = queue
        self.startIndex = startIndex
        self.sessionOnly = sessionOnly
    }

    private var isVideo: Bool { controller.currentItem?.isVideo ?? queue.indices.contains(startIndex) && queue[startIndex].isVideo }
    private var displayTitle: String { controller.title.isEmpty ? (controller.currentItem?.title ?? "") : controller.title }

    var body: some View {
        ZStack {
            (isVideo ? Color.black : Theme.background).ignoresSafeArea()
            if isVideo {
                videoBody
            } else {
                audioBody
            }
            if controller.isBuffering && !controller.isPlaying && controller.error.isEmpty {
                VStack(spacing: 12) {
                    ProgressView().tint(Theme.sage).controlSize(.large)
                    Text("Streaming…")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(Theme.softText)
                }
                .padding(18)
                .background(Theme.raisedCard.opacity(0.92), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            if !gestureText.isEmpty {
                Text(gestureText)
                    .font(.headline.weight(.semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.55), in: Capsule())
            }
            if !controller.error.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title)
                        .foregroundColor(Theme.rose)
                    Text(controller.error)
                        .font(.subheadline)
                        .foregroundColor(Theme.text)
                        .multilineTextAlignment(.center)
                }
                .padding(20)
                .background(Theme.raisedCard.opacity(0.96), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .padding(.horizontal, 28)
            }
        }
        .onAppear {
            if !sessionOnly {
                controller.setQueue(queue, startAt: startIndex)
            }
            scheduleHide()
        }
        .onDisappear {
            hideTask?.cancel()
            if fullscreen {
                setOrientation(.portrait)
            }
        }
        .onChange(of: controller.current) { value in
            if !scrubbing { scrubValue = value }
        }
        .statusBarHidden(isVideo && !showControls)
    }

    private var videoBody: some View {
        GeometryReader { geo in
            ZStack {
                VLCVideoView(controller: controller)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .background(Color.black)
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(videoGestures(size: geo.size))
                if showControls || locked {
                    VStack {
                        topBar
                        Spacer()
                        if !locked {
                            mediaControls
                                .padding(.horizontal, Theme.screenPadding)
                                .padding(.bottom, 18)
                        }
                    }
                    .transition(.opacity)
                }
            }
        }
        .ignoresSafeArea()
    }

    private func videoGestures(size: CGSize) -> some Gesture {
        let doubleTap = SpatialTapGesture(count: 2)
            .onEnded { value in
                guard !locked else { return }
                if value.location.x < size.width / 2 {
                    controller.skip(-10)
                    flashGesture("-10s")
                } else {
                    controller.skip(10)
                    flashGesture("+10s")
                }
                scheduleHide()
            }
        let singleTap = SpatialTapGesture(count: 1)
            .onEnded { _ in
                withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
                scheduleHide()
            }
        let drag = DragGesture(minimumDistance: 24)
            .onChanged { value in
                guard !locked, abs(value.translation.height) > abs(value.translation.width) else { return }
                let delta = Float(-value.translation.height / max(1, size.height)) * 0.02
                if value.startLocation.x < size.width / 2 {
                    UIScreen.main.brightness = min(1, max(0, UIScreen.main.brightness + CGFloat(delta)))
                    flashGesture("Brightness \(Int(UIScreen.main.brightness * 100))%")
                } else {
                    setSystemVolume(delta)
                    flashGesture("Volume")
                }
            }
        return doubleTap.exclusively(before: singleTap).simultaneously(with: drag)
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                controller.isExpanded = false
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.black.opacity(0.45), in: Circle())
            }
            Text(displayTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.white)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !locked {
                trackMenu
                Button {
                    fill.toggle()
                    controller.setAspectFill(fill)
                    flashGesture(fill ? "Fill" : "Fit")
                    scheduleHide()
                } label: {
                    Image(systemName: fill ? "rectangle.arrowtriangle.2.inward" : "rectangle.arrowtriangle.2.outward")
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .background(Color.black.opacity(0.45), in: Circle())
                }
                Button {
                    fullscreen.toggle()
                    setOrientation(fullscreen ? .landscape : .portrait)
                    scheduleHide()
                } label: {
                    Image(systemName: fullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .background(Color.black.opacity(0.45), in: Circle())
                }
            }
            Button {
                locked.toggle()
                showControls = true
                scheduleHide()
            } label: {
                Image(systemName: locked ? "lock.fill" : "lock.open.fill")
                    .foregroundColor(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.black.opacity(0.45), in: Circle())
            }
        }
        .padding(.horizontal, Theme.screenPadding)
        .padding(.top, 10)
    }

    private var trackMenu: some View {
        Menu {
            Menu {
                ForEach(controller.audioTracks, id: \.index) { track in
                    Button {
                        controller.setAudioTrack(track.index)
                    } label: {
                        Label(track.name, systemImage: controller.currentAudioTrack == track.index ? "checkmark" : "speaker.wave.2")
                    }
                }
            } label: {
                Label("Audio track", systemImage: "speaker.wave.2")
            }
            Menu {
                Button {
                    controller.setSubtitleTrack(-1)
                } label: {
                    Label("Off", systemImage: controller.currentSubtitleTrack == -1 ? "checkmark" : "captions.bubble")
                }
                ForEach(controller.subtitleTracks, id: \.index) { track in
                    Button {
                        controller.setSubtitleTrack(track.index)
                    } label: {
                        Label(track.name, systemImage: controller.currentSubtitleTrack == track.index ? "checkmark" : "captions.bubble")
                    }
                }
                if let subtitles = controller.currentItem?.subtitles, !subtitles.isEmpty {
                    Divider()
                    ForEach(subtitles) { option in
                        Button {
                            controller.loadExternalSubtitle(option)
                        } label: {
                            Label(option.name, systemImage: "doc.text")
                        }
                    }
                }
            } label: {
                Label("Subtitles", systemImage: "captions.bubble")
            }
            Menu {
                ForEach([-2000, -1000, -500, 0, 500, 1000, 2000], id: \.self) { value in
                    Button {
                        controller.setSubtitleDelay(value)
                    } label: {
                        Label(value == 0 ? "No delay" : "\(value > 0 ? "+" : "")\(value) ms",
                              systemImage: controller.subtitleDelay == value ? "checkmark" : "timer")
                    }
                }
            } label: {
                Label("Subtitle delay", systemImage: "timer")
            }
            Menu {
                ForEach([75, 100, 125, 150, 200], id: \.self) { value in
                    Button {
                        controller.subtitleScale = value
                    } label: {
                        Label("\(value)%", systemImage: controller.subtitleScale == value ? "checkmark" : "textformat.size")
                    }
                }
            } label: {
                Label("Subtitle size", systemImage: "textformat.size")
            }
        } label: {
            Image(systemName: "captions.bubble")
                .foregroundColor(.white)
                .frame(width: 40, height: 40)
                .background(Color.black.opacity(0.45), in: Circle())
        }
    }

    private var audioBody: some View {
        ScrollView {
            VStack(spacing: 22) {
                HStack {
                    Button {
                        controller.isExpanded = false
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(Theme.text)
                            .frame(width: 40, height: 40)
                            .background(Theme.raisedCard, in: Circle())
                    }
                    Spacer()
                    trackMenu
                        .foregroundColor(Theme.text)
                }
                .padding(.horizontal, Theme.screenPadding)
                .padding(.top, 8)
                ZStack {
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .fill(Theme.raisedCard)
                    if let artwork = controller.artwork {
                        Image(uiImage: artwork)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: "music.note")
                            .font(.system(size: 72, weight: .semibold))
                            .foregroundColor(Theme.sage)
                    }
                }
                .frame(width: 260, height: 260)
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .strokeBorder(Theme.outline, lineWidth: 1)
                )
                VStack(spacing: 6) {
                    Text(displayTitle)
                        .font(.title3.weight(.semibold))
                        .foregroundColor(Theme.text)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                    if !controller.artist.isEmpty {
                        Text(controller.artist)
                            .font(.subheadline)
                            .foregroundColor(Theme.softText)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 24)
                mediaControls
                    .padding(.horizontal, Theme.screenPadding)
                Spacer(minLength: 28)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var mediaControls: some View {
        VStack(spacing: 14) {
            VStack(spacing: 6) {
                Slider(
                    value: $scrubValue,
                    in: 0...max(1, controller.duration),
                    onEditingChanged: { editing in
                        scrubbing = editing
                        if !editing { controller.seek(to: scrubValue) }
                        scheduleHide()
                    }
                )
                .tint(Theme.sage)
                HStack {
                    Text(timeText(scrubbing ? scrubValue : controller.current))
                    Spacer()
                    Text(timeText(controller.duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundColor(isVideo ? .white.opacity(0.85) : Theme.softText)
            }
            HStack(spacing: 20) {
                Button {
                    controller.shuffle.toggle()
                    scheduleHide()
                } label: {
                    Image(systemName: "shuffle")
                        .foregroundColor(controller.shuffle ? Theme.sage : (isVideo ? .white : Theme.softText))
                }
                Button(action: controller.previous) {
                    Image(systemName: "backward.end.fill").font(.title3)
                }
                .disabled(!controller.canPrevious)
                Button { controller.skip(-10); scheduleHide() } label: {
                    Image(systemName: "gobackward.10").font(.title2)
                }
                Button { controller.toggle(); scheduleHide() } label: {
                    Image(systemName: controller.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 62))
                        .foregroundColor(Theme.sage)
                }
                .accessibilityLabel(controller.isPlaying ? "Pause" : "Play")
                Button { controller.skip(10); scheduleHide() } label: {
                    Image(systemName: "goforward.10").font(.title2)
                }
                Button(action: controller.next) {
                    Image(systemName: "forward.end.fill").font(.title3)
                }
                .disabled(!controller.canNext)
                Button {
                    controller.repeatMode = controller.repeatMode == .off ? .all : controller.repeatMode == .all ? .one : .off
                    scheduleHide()
                } label: {
                    Image(systemName: controller.repeatMode == .one ? "repeat.1" : "repeat")
                        .foregroundColor(controller.repeatMode == .off ? (isVideo ? .white : Theme.softText) : Theme.sage)
                }
            }
            .foregroundColor(isVideo ? .white : Theme.text)
            HStack(spacing: 12) {
                Menu {
                    ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) { value in
                        Button {
                            controller.setRate(value)
                        } label: {
                            Label(value == 1 ? "Normal speed" : "\(String(format: "%g", value))×",
                                  systemImage: controller.rate == value ? "checkmark" : "speedometer")
                        }
                    }
                } label: {
                    Label(controller.rate == 1 ? "1×" : "\(String(format: "%g", controller.rate))×", systemImage: "speedometer")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .background(isVideo ? Color.black.opacity(0.45) : Theme.raisedCard, in: Capsule())
                }
                if !controller.queue.isEmpty {
                    Text("\(controller.queueIndex + 1) of \(controller.queue.count)")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(isVideo ? .white.opacity(0.85) : Theme.softText)
                }
                Spacer()
                Button(role: .destructive) {
                    controller.close()
                    dismiss()
                } label: {
                    Label("Stop", systemImage: "stop.circle")
                        .font(.caption.weight(.semibold))
                }
            }
            .foregroundColor(isVideo ? .white : Theme.softText)
        }
        .padding(16)
        .background((isVideo ? Color.black.opacity(0.55) : Theme.card.opacity(0.96)), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(isVideo ? Color.white.opacity(0.18) : Theme.outline, lineWidth: 1)
        )
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard isVideo, showControls, !locked else { return }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if !Task.isCancelled {
                await MainActor.run {
                    withAnimation(.easeInOut(duration: 0.25)) { showControls = false }
                }
            }
        }
    }

    private func flashGesture(_ text: String) {
        gestureText = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if gestureText == text { gestureText = "" }
        }
    }

    private func setSystemVolume(_ delta: Float) {
        let volumeView = MPVolumeView(frame: .zero)
        if let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first {
            slider.value = min(1, max(0, slider.value + delta))
        }
    }

    private func setOrientation(_ orientation: UIInterfaceOrientationMask) {
        AppDelegate.orientationLock = orientation
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientation))
            scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }

    private func timeText(_ seconds: Double) -> String {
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
}

struct MiniPlayerView: View {
    @ObservedObject private var controller = MediaController.shared

    var body: some View {
        if controller.hasMedia && !controller.isExpanded {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Theme.raisedCard)
                    if let artwork = controller.artwork {
                        Image(uiImage: artwork).resizable().scaledToFill()
                    } else {
                        Image(systemName: controller.currentItem?.isVideo == true ? "play.rectangle.fill" : "music.note")
                            .foregroundColor(Theme.sage)
                    }
                }
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(controller.title.isEmpty ? (controller.currentItem?.title ?? "Playing") : controller.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    ProgressView(value: min(max(controller.current, 0), max(1, controller.duration)), total: max(1, controller.duration))
                        .tint(Theme.sage)
                }
                Button { controller.previous() } label: {
                    Image(systemName: "backward.end.fill")
                }
                .disabled(!controller.canPrevious)
                Button { controller.toggle() } label: {
                    Image(systemName: controller.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 38))
                        .foregroundColor(Theme.sage)
                }
                Button { controller.next() } label: {
                    Image(systemName: "forward.end.fill")
                }
                .disabled(!controller.canNext)
                Button { controller.close() } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundColor(Theme.softText)
                }
            }
            .foregroundColor(Theme.text)
            .padding(10)
            .background(Theme.raisedCard.opacity(0.97), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.outline, lineWidth: 1))
            .shadow(color: Color.black.opacity(0.25), radius: 12, x: 0, y: 4)
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            .onTapGesture {
                controller.isExpanded = true
            }
        }
    }
}
