import SwiftUI
import UIKit
import AVFoundation
import AVKit
import MediaPlayer
import Combine

let audioTypes: Set<String> = ["mp3", "m4a", "aac", "wav", "wave", "flac", "aif", "aiff", "caf", "alac"]
let videoTypes: Set<String> = ["mp4", "mov", "m4v", "3gp", "3gpp"]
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
    private let transferGate = DispatchSemaphore(value: 2)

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
        while entryOrder.count > 24 {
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

final class MediaController: ObservableObject {
    @Published var player: AVPlayer?
    @Published var isPlaying = false
    @Published var isBuffering = true
    @Published var current: Double = 0
    @Published var duration: Double = 0
    @Published var rate: Float = 1
    @Published var title = ""
    @Published var artist = ""
    @Published var artwork: UIImage?
    @Published var error = ""

    var onEnded: (() -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?

    private var item: AVPlayerItem?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()
    private var resumeKey = ""
    private var lastSavedSecond = -1
    private var isVideo = false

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
        lastSavedSecond = -1

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: isVideo ? .moviePlayback : .default)
            try session.setActive(true)
        } catch {
            self.error = error.localizedDescription
        }

        let asset = AVURLAsset(url: url)
        let playerItem = AVPlayerItem(asset: asset)
        playerItem.preferredForwardBufferDuration = isVideo ? 30 : 20
        item = playerItem

        let player = AVPlayer(playerItem: playerItem)
        player.automaticallyWaitsToMinimizeStalling = true
        player.actionAtItemEnd = .pause
        self.player = player

        observe(playerItem)
        loadMetadata(asset)
        installRemoteCommands()

        let saved = UserDefaults.standard.double(forKey: resumeKey)
        if saved > 5 {
            player.seek(to: CMTime(seconds: saved, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            current = saved
        }
        play()
    }

    func play() {
        guard let player else { return }
        player.rate = rate
        isPlaying = true
        updateNowPlaying()
    }

    func pause() {
        player?.pause()
        isPlaying = false
        savePosition()
        updateNowPlaying()
    }

    func toggle() {
        if isPlaying { pause() } else { play() }
    }

    func seek(to seconds: Double) {
        let target = min(max(0, seconds), max(0, duration))
        current = target
        player?.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: CMTime(seconds: 0.5, preferredTimescale: 600),
            toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600)
        )
        savePosition(force: true)
        updateNowPlaying()
    }

    func skip(_ seconds: Double) {
        seek(to: current + seconds)
    }

    func setRate(_ newRate: Float) {
        rate = newRate
        if isPlaying { player?.rate = newRate }
        updateNowPlaying()
    }

    func stop(savePosition shouldSave: Bool = false) {
        if shouldSave { savePosition(force: true) }
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        cancellables.removeAll()
        player?.pause()
        player = nil
        item = nil
        isPlaying = false
    }

    private func observe(_ playerItem: AVPlayerItem) {
        playerItem.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                if status == .readyToPlay {
                    let seconds = CMTimeGetSeconds(playerItem.duration)
                    if seconds.isFinite && seconds > 0 { self.duration = seconds }
                    self.isBuffering = false
                    self.updateNowPlaying()
                } else if status == .failed {
                    self.isBuffering = false
                    self.isPlaying = false
                    self.error = playerItem.error?.localizedDescription ?? "This media file can’t be played."
                }
            }
            .store(in: &cancellables)

        playerItem.publisher(for: \.isPlaybackLikelyToKeepUp)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] likely in
                if likely { self?.isBuffering = false }
            }
            .store(in: &cancellables)

        playerItem.publisher(for: \.isPlaybackBufferEmpty)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] empty in
                if empty { self?.isBuffering = true }
            }
            .store(in: &cancellables)

        if let player {
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
                queue: .main
            ) { [weak self] time in
                guard let self else { return }
                let seconds = CMTimeGetSeconds(time)
                if seconds.isFinite { self.current = max(0, seconds) }
                if let itemDuration = self.item?.duration {
                    let total = CMTimeGetSeconds(itemDuration)
                    if total.isFinite && total > 0 { self.duration = total }
                }
                self.isPlaying = (self.player?.rate ?? 0) > 0
                self.savePosition()
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isPlaying = false
            if !self.resumeKey.isEmpty {
                UserDefaults.standard.removeObject(forKey: self.resumeKey)
            }
            self.updateNowPlaying()
            self.onEnded?()
        }
    }

    private func loadMetadata(_ asset: AVURLAsset) {
        asset.loadValuesAsynchronously(forKeys: ["duration", "commonMetadata"]) { [weak self] in
            let metadata = asset.commonMetadata
            var loadedTitle: String?
            var loadedArtist: String?
            var loadedArtwork: UIImage?
            for entry in metadata {
                switch entry.commonKey {
                case .commonKeyTitle:
                    loadedTitle = entry.stringValue
                case .commonKeyArtist:
                    loadedArtist = entry.stringValue
                case .commonKeyArtwork:
                    if let data = entry.dataValue {
                        loadedArtwork = UIImage(data: data)
                    }
                default:
                    break
                }
            }
            let seconds = CMTimeGetSeconds(asset.duration)
            DispatchQueue.main.async {
                guard let self else { return }
                if let loadedTitle, !loadedTitle.isEmpty { self.title = loadedTitle }
                if let loadedArtist { self.artist = loadedArtist }
                if let loadedArtwork { self.artwork = loadedArtwork }
                if seconds.isFinite && seconds > 0 { self.duration = seconds }
                self.updateNowPlaying()
            }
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
        center.nextTrackCommand.isEnabled = onNext != nil
        center.previousTrackCommand.isEnabled = onPrevious != nil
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
        center.nextTrackCommand.addTarget { [weak self] _ in self?.onNext?(); return .success }
        center.previousTrackCommand.addTarget { [weak self] _ in self?.onPrevious?(); return .success }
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

struct MediaPlayerView: View {
    let url: URL
    let title: String
    let isVideo: Bool
    let resumeKey: String
    let canPrevious: Bool
    let canNext: Bool
    let onPrevious: () -> Void
    let onNext: () -> Void

    @StateObject private var controller = MediaController()
    @State private var scrubValue: Double = 0
    @State private var scrubbing = false

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            if isVideo {
                videoBody
            } else {
                audioBody
            }
            if controller.isBuffering && controller.error.isEmpty {
                VStack(spacing: 12) {
                    ProgressView().tint(Theme.sage).controlSize(.large)
                    Text("Streaming…")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(Theme.softText)
                }
                .padding(18)
                .background(Theme.raisedCard.opacity(0.92), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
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
            controller.onPrevious = canPrevious ? onPrevious : nil
            controller.onNext = canNext ? onNext : nil
            controller.onEnded = canNext ? onNext : nil
            controller.configure(url: url, title: title, isVideo: isVideo, resumeKey: resumeKey)
        }
        .onDisappear {
            controller.stop(savePosition: true)
        }
        .onChange(of: controller.current) { value in
            if !scrubbing { scrubValue = value }
        }
    }

    private var videoBody: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 64)
            if let player = controller.player {
                VideoPlayer(player: player)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .background(Color.black)
            } else {
                Color.black.aspectRatio(16 / 9, contentMode: .fit)
            }
            Spacer()
            mediaControls
                .padding(.horizontal, Theme.screenPadding)
                .padding(.bottom, 22)
        }
    }

    private var audioBody: some View {
        ScrollView {
            VStack(spacing: 22) {
                Spacer(minLength: 72)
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
                    Text(controller.title.isEmpty ? title : controller.title)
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
                    }
                )
                .tint(Theme.sage)
                HStack {
                    Text(timeText(scrubbing ? scrubValue : controller.current))
                    Spacer()
                    Text(timeText(controller.duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundColor(Theme.softText)
            }

            HStack(spacing: 22) {
                Button(action: onPrevious) {
                    Image(systemName: "backward.end.fill")
                        .font(.title3)
                }
                .disabled(!canPrevious)

                Button { controller.skip(-10) } label: {
                    Image(systemName: "gobackward.10")
                        .font(.title2)
                }

                Button { controller.toggle() } label: {
                    Image(systemName: controller.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 62))
                        .foregroundColor(Theme.sage)
                }
                .accessibilityLabel(controller.isPlaying ? "Pause" : "Play")

                Button { controller.skip(10) } label: {
                    Image(systemName: "goforward.10")
                        .font(.title2)
                }

                Button(action: onNext) {
                    Image(systemName: "forward.end.fill")
                        .font(.title3)
                }
                .disabled(!canNext)
            }
            .foregroundColor(Theme.text)

            Menu {
                ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) { value in
                    Button {
                        controller.setRate(value)
                    } label: {
                        Label(
                            value == 1 ? "Normal speed" : "\(String(format: "%g", value))×",
                            systemImage: controller.rate == value ? "checkmark" : "speedometer"
                        )
                    }
                }
            } label: {
                Label(controller.rate == 1 ? "1×" : "\(String(format: "%g", controller.rate))×", systemImage: "speedometer")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Theme.softText)
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .background(Theme.raisedCard, in: Capsule())
            }
        }
        .padding(16)
        .background(Theme.card.opacity(0.96), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Theme.outline, lineWidth: 1)
        )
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
