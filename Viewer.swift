import SwiftUI
import UIKit
import PDFKit
import WebKit
import CryptoKit
import AVFoundation
import ImageIO
import Compression

let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("view")
let photoTypes: Set<String> = ["jpg", "jpeg", "png", "heic", "gif", "webp"]
func ext(_ name: String) -> String { (name as NSString).pathExtension.lowercased() }
func canView(_ name: String) -> Bool { photoTypes.contains(ext(name)) || mediaTypes.contains(ext(name)) || ["pdf", "sdocx"].contains(ext(name)) }

func cacheSize() -> Int64 {
    let files = FileManager.default.enumerator(at: cacheDir, includingPropertiesForKeys: [.fileSizeKey])
    var total: Int64 = 0
    while let url = files?.nextObject() as? URL {
        total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
    return total
}

func cacheKey(remote: String, size: Int64, stamp: String) -> String {
    SHA256.hash(data: Data("\(remote)|\(size)|\(stamp)".utf8)).map { String(format: "%02x", $0) }.joined()
}

func cachedImageThumbnail(remote: String, size: Int64, stamp: String, name: String) -> UIImage? {
    guard photoTypes.contains(ext(name)) else { return nil }
    let key = cacheKey(remote: remote, size: size, stamp: stamp)
    let file = cacheDir.appendingPathComponent(key).appendingPathComponent("file." + ext(name))
    guard FileManager.default.fileExists(atPath: file.path) else { return nil }
    return downsampledThumbnail(at: file, maxPixel: 160)
}

func downsampleImageData(_ data: Data, maxPixel: CGFloat = 160) -> UIImage? {
    let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
    guard let src = CGImageSourceCreateWithData(data as CFData, srcOpts as CFDictionary) else { return nil }
    let thumbOpts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else { return nil }
    return UIImage(cgImage: cg)
}

func downsampledThumbnail(at url: URL, maxPixel: CGFloat = 160) -> UIImage? {
    guard photoTypes.contains(ext(url.lastPathComponent)) else { return nil }
    let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
    guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else { return nil }
    let thumbOpts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else { return nil }
    return UIImage(cgImage: cg)
}


func pruneCacheIfNeeded() {
    let limitMB = UserDefaults.standard.integer(forKey: "cacheLimitMB")
    let limit = Int64(limitMB > 0 ? limitMB : 1024) * 1024 * 1024
    guard cacheSize() > limit,
          let dirs = try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else { return }
    let sorted = dirs.sorted {
        let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        return a < b
    }
    for dir in sorted {
        if cacheSize() <= limit { break }
        try? FileManager.default.removeItem(at: dir)
    }
}

private actor ThumbnailLimiter {
    private var available: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.available = limit }

    func acquire() async {
        if available > 0 {
            available -= 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else {
            available += 1
        }
    }
}

private let thumbnailLimiter = ThumbnailLimiter(limit: 3)

struct RemoteThumbnailView: View {
    let folder: String
    let item: Item
    let size: CGFloat
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        if isVideoFile(item.name) {
                            Image(systemName: "play.fill")
                                .font(.system(size: size * 0.22, weight: .bold))
                                .foregroundColor(.white)
                                .padding(size * 0.08)
                                .background(Color.black.opacity(0.55), in: Circle())
                                .padding(3)
                        }
                    }
            } else {
                FileBadge(name: item.name, size: size)
            }
        }
        .task(id: "\(join(folder, item.name))|\(item.size)|\(item.stamp)") {
            await load()
        }
    }

    private func load() async {
        let remote = join(folder, item.name)
        let isPhoto = photoTypes.contains(ext(item.name))
        let isVideoThumb = ["mp4", "mov", "m4v"].contains(ext(item.name))
        guard isPhoto || isVideoThumb else { return }

        let key = cacheKey(remote: remote, size: item.size, stamp: item.stamp)
        let thumbDir = cacheDir.appendingPathComponent("thumbs")
        let thumbFile = thumbDir.appendingPathComponent(key + ".jpg")

        let existing: UIImage? = await Task.detached(priority: .utility) {
            if let cached = cachedImageThumbnail(remote: remote, size: item.size, stamp: item.stamp, name: item.name) {
                return cached
            }
            return UIImage(contentsOfFile: thumbFile.path)
        }.value
        if let existing {
            image = existing
            return
        }
        guard !Task.isCancelled else { return }
        guard let url = FTPStreamProxy.shared.url(remote: remote, size: item.size, name: item.name) else { return }

        await thumbnailLimiter.acquire()
        let loaded: UIImage? = await { () -> UIImage? in
            if Task.isCancelled { return nil }
            if isPhoto {
                if item.size > 0 && item.size <= 8 * 1024 * 1024 {
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 20
                    if let (data, resp) = try? await URLSession.shared.data(for: req),
                       (resp as? HTTPURLResponse)?.statusCode == 200 {
                        return downsampleImageData(data, maxPixel: 200)
                    }
                }
                return nil
            }
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 240, height: 240)
            if let result = try? await generator.image(at: .zero) {
                return UIImage(cgImage: result.image)
            }
            return nil
        }()
        await thumbnailLimiter.release()

        guard !Task.isCancelled, let loaded else { return }
        image = loaded
        Task.detached(priority: .background) {
            try? FileManager.default.createDirectory(at: thumbDir, withIntermediateDirectories: true)
            if let jpeg = loaded.jpegData(compressionQuality: 0.72) {
                try? jpeg.write(to: thumbFile, options: .atomic)
            }
            pruneCacheIfNeeded()
        }
    }
}

struct CacheRow: View {
    @State var size: Int64 = 0
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Viewer cache")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(Theme.text)
                Text(bytes(size))
                    .font(.caption)
                    .foregroundColor(Theme.softText)
            }
            Spacer()
            Button {
                Theme.haptic(.light)
                try? FileManager.default.removeItem(at: cacheDir)
                size = cacheSize()
            } label: {
                Text("Clear")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(size > 0 ? Theme.rose : Theme.softText)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 36)
                    .background(Theme.raisedCard, in: Capsule())
            }
            .disabled(size == 0)
        }
        .onAppear { pruneCacheIfNeeded(); size = cacheSize() }
    }
}

let viewQueue = DispatchQueue(label: "view")

struct ViewerView: View {
    @EnvironmentObject var model: Model
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss

    let folder: String
    let siblings: [Item]
    let localURL: URL?
    let localURLs: [String: URL]

    @State private var item: Item
    @State private var document: PDFDocument?
    @State private var photoImage: UIImage?
    @State private var mediaURL: URL?
    @State private var note: URL?
    @State private var status = "Loading…"
    @State private var page = 1
    @State private var totalPages = 0
    @State private var incomplete = false
    @State private var noteDir: URL?
    @State private var noteSizes: [PageSize] = []
    @State private var jumpTarget: Int?
    @State private var showJump = false
    @State private var showNoteSearch = false
    @State private var noteSearchText = ""
    @State private var jumpText = ""
    @State private var showChrome = true
    @State private var flag = Flag()

    init(folder: String, siblings: [Item], item: Item, localURL: URL? = nil, localURLs: [String: URL] = [:]) {
        self.folder = folder
        self.siblings = siblings
        self.localURL = localURL
        self.localURLs = localURLs
        _item = State(initialValue: item)
    }

    private var remotePath: String { join(folder, item.name) }
    private var currentLocalURL: URL? { localURLs.isEmpty ? localURL : localURLs[item.name] }
    private var fileKey: String {
        currentLocalURL.map { "local|\($0.path)" } ?? cacheKey(remote: remotePath, size: item.size, stamp: item.stamp)
    }
    private var isPhoto: Bool { photoTypes.contains(ext(item.name)) }
    private var isMedia: Bool { isMediaFile(item.name) }
    private var siblingIndex: Int? { siblings.firstIndex(where: { $0.name == item.name }) }
    private var canPreviousMedia: Bool { (siblingIndex ?? 0) > 0 }
    private var canNextMedia: Bool { (siblingIndex ?? Int.max) < siblings.count - 1 }
    private var isStarred: Bool { currentLocalURL == nil && store.isStarred(remotePath) }
    private var mediaQueue: [MediaQueueItem] {
        let folderItems = model.visited[folder] ?? siblings
        let subtitleItems = folderItems.filter { ["srt", "ass", "ssa", "vtt", "sub"].contains(ext($0.name)) }
        let lyricItems = folderItems.filter { ["ttml", "elrc", "lrc"].contains(ext($0.name)) }
        return siblings.compactMap { sibling in
            let url: URL?
            if let local = localURLs[sibling.name] ?? (sibling.name == item.name ? localURL : nil) {
                url = local
            } else {
                url = FTPStreamProxy.shared.url(remote: join(folder, sibling.name), size: sibling.size, name: sibling.name)
            }
            guard let url else { return nil }
            let base = (sibling.name as NSString).deletingPathExtension.lowercased()
            let subtitles = subtitleItems.compactMap { subtitle -> MediaSubtitleOption? in
                let subtitleBase = (subtitle.name as NSString).deletingPathExtension.lowercased()
                guard subtitleBase == base || subtitleBase.hasPrefix(base + ".") || subtitleBase.hasPrefix(base + "-") else { return nil }
                let subtitleURL: URL?
                if let local = localURLs[subtitle.name] {
                    subtitleURL = local
                } else {
                    subtitleURL = FTPStreamProxy.shared.url(remote: join(folder, subtitle.name), size: subtitle.size, name: subtitle.name)
                }
                return subtitleURL.map { MediaSubtitleOption(name: subtitle.name, url: $0) }
            }
            let lyrics = lyricItems.compactMap { lyric -> MediaSubtitleOption? in
                let lyricBase = (lyric.name as NSString).deletingPathExtension.lowercased()
                guard lyricBase == base || lyricBase.hasPrefix(base + ".") || lyricBase.hasPrefix(base + "-") else { return nil }
                let lyricURL: URL?
                if let local = localURLs[lyric.name] {
                    lyricURL = local
                } else {
                    lyricURL = FTPStreamProxy.shared.url(remote: join(folder, lyric.name), size: lyric.size, name: lyric.name)
                }
                return lyricURL.map { MediaSubtitleOption(name: lyric.name, url: $0) }
            }.sorted {
                let order = ["ttml": 0, "elrc": 1, "lrc": 2]
                return (order[ext($0.name)] ?? 3) < (order[ext($1.name)] ?? 3)
            }
            let key = (localURLs[sibling.name] ?? (sibling.name == item.name ? localURL : nil)).map { "local|\($0.path)" }
                ?? cacheKey(remote: join(folder, sibling.name), size: sibling.size, stamp: sibling.stamp)
            return MediaQueueItem(
                title: sibling.name,
                url: url,
                isVideo: isVideoFile(sibling.name),
                resumeKey: "rf_media_pos_" + key,
                subtitles: subtitles,
                lyrics: lyrics
            )
        }
    }

    var body: some View {
        ZStack {
            VyseAmbientBackground()

            // Hidden converter for .sdocx
            if let note = note {
                NoteConverter(note: note, progress: { status = "Preparing note…\n" + $0 }) { count, error in
                    self.note = nil
                    if count > 0 {
                        let dir = note.appendingPathExtension("svg2")
                        if error == nil {
                            try? String(count).write(to: dir.appendingPathComponent("done"), atomically: true, encoding: .utf8)
                        }
                        openNote(dir, count: count, partial: error != nil)
                    } else {
                        status = error ?? "Couldn’t open this note."
                    }
                }
                .frame(width: 1, height: 1)
                .opacity(0.01)
            }

            // Content
            if let dir = noteDir, totalPages > 0 {
                NoteScrollView(
                    dir: dir,
                    count: totalPages,
                    sizes: noteSizes,
                    initialPage: store.lastPage(for: fileKey),
                    jumpTarget: $jumpTarget,
                    onPageChange: { n in
                        page = n
                        store.setLastPage(n, for: fileKey)
                    },
                    onTap: { toggleChrome() }
                )
                .id(dir)
                .ignoresSafeArea()
            } else if isMedia, mediaURL != nil {
                MediaPlayerView(queue: mediaQueue, startIndex: siblingIndex ?? 0, onMinimize: { MediaController.shared.isExpanded = false; dismiss() })
                    .id(item.id)
                    .ignoresSafeArea(.all)
            } else if isPhoto, let img = photoImage {
                PhotoZoomView(
                    image: img,
                    canSwipe: siblings.count > 1,
                    onSwipe: move,
                    onTap: { toggleChrome() }
                )
                .id(item.id)
                .ignoresSafeArea()
            } else if let doc = document {
                PDFViewer(
                    document: doc,
                    initialPage: store.lastPage(for: fileKey),
                    jumpTarget: $jumpTarget,
                    onPageChange: { n in
                        page = n
                        store.setLastPage(n, for: fileKey)
                    },
                    onTap: { toggleChrome() }
                )
                .ignoresSafeArea(.all)
            } else {
                VStack(spacing: 16) {
                    if status.hasPrefix("Loading") || status.hasPrefix("Preparing") {
                        ProgressView().tint(Theme.sage).controlSize(.large)
                    } else {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                            .foregroundColor(Theme.rose)
                    }
                    Text(status)
                        .font(.subheadline)
                        .foregroundColor(Theme.softText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
            }

            // Floating Chrome Overlay
            if showChrome && !isMedia {
                VStack {
                    topBar
                    Spacer()
                    if totalPages > 1 || (isPhoto && siblings.count > 1) {
                        bottomPill
                    }
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(!showChrome)
        .onAppear { load() }
        .alert("Search in note", isPresented: $showNoteSearch) {
            TextField("Text", text: $noteSearchText)
            Button("Search") { searchNote() }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Jump to page", isPresented: $showJump) {
            TextField("1–\(max(1, totalPages))", text: $jumpText)
                .keyboardType(.numberPad)
            Button("Go") {
                if let n = Int(jumpText.trimmingCharacters(in: .whitespaces)), n >= 1, n <= totalPages {
                    jumpTarget = n
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                flag.on = true
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(Theme.text)
                    .frame(width: 40, height: 40)
                    .background(Theme.raisedCard.opacity(0.92), in: Circle())
                    .overlay(Circle().strokeBorder(Theme.outline, lineWidth: 1))
            }
            .accessibilityLabel("Close viewer")

            Text(item.name)
                .font(.subheadline.weight(.medium))
                .foregroundColor(Theme.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .frame(height: 40)
                .background(Theme.raisedCard.opacity(0.92), in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.outline, lineWidth: 1))

            Menu {
                if currentLocalURL == nil {
                    Button {
                        store.toggleStar(item, in: folder)
                    } label: {
                        Label(isStarred ? "Unstar" : "Star", systemImage: isStarred ? "star.slash" : "star")
                    }
                    Button {
                        model.enqueue(Job(upload: false, remote: remotePath, local: downloads, total: item.size))
                    } label: {
                        Label("Download", systemImage: "arrow.down.circle")
                    }
                } else if let url = currentLocalURL {
                    ShareLink(item: url) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }
                if totalPages > 1 {
                    Button {
                        jumpText = "\(page)"
                        showJump = true
                    } label: {
                        Label("Jump to page…", systemImage: "arrow.right.doc.on.clipboard")
                    }
                    if noteDir != nil {
                        Button {
                            showNoteSearch = true
                        } label: {
                            Label("Search in note…", systemImage: "magnifyingglass")
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(Theme.text)
                    .frame(width: 40, height: 40)
                    .background(Theme.raisedCard.opacity(0.92), in: Circle())
                    .overlay(Circle().strokeBorder(Theme.outline, lineWidth: 1))
            }
            .accessibilityLabel("Viewer options")
        }
        .padding(.horizontal, Theme.screenPadding)
        .padding(.top, 8)
    }

    private var bottomPill: some View {
        Group {
            if isPhoto && siblings.count > 1 {
                let idx = (siblings.firstIndex(of: item) ?? 0) + 1
                HStack(spacing: 16) {
                    Button { move(-1) } label: { Image(systemName: "chevron.left") }
                        .disabled(idx <= 1)
                    Text("\(idx) of \(siblings.count)")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(Theme.text)
                    Button { move(1) } label: { Image(systemName: "chevron.right") }
                        .disabled(idx >= siblings.count)
                }
                .foregroundColor(Theme.sage)
                .padding(.horizontal, 18)
                .frame(height: 40)
                .background(Theme.raisedCard.opacity(0.94), in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.outline, lineWidth: 1))
            } else if totalPages > 1 {
                Button {
                    jumpText = "\(page)"
                    showJump = true
                } label: {
                    HStack(spacing: 6) {
                        Text("Page \(page) of \(totalPages)" + (incomplete ? " · partial" : ""))
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(Theme.text)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                            .foregroundColor(Theme.sage)
                    }
                    .padding(.horizontal, 18)
                    .frame(height: 40)
                    .background(Theme.raisedCard.opacity(0.94), in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.outline, lineWidth: 1))
                }
                .accessibilityLabel("Page \(page) of \(totalPages). Tap to jump to a page.")
            }
        }
        .padding(.bottom, 16)
    }

    private func searchNote() {
        let query = noteSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let dir = noteDir else { return }
        status = "Searching note…"
        DispatchQueue.global(qos: .userInitiated).async {
            var found: Int?
            for pageNumber in 1...max(1, totalPages) {
                let file = dir.appendingPathComponent("\(pageNumber).svg")
                if let text = try? String(contentsOf: file, encoding: .utf8),
                   text.localizedCaseInsensitiveContains(query) {
                    found = pageNumber
                    break
                }
            }
            DispatchQueue.main.async {
                if let found {
                    jumpTarget = found
                    page = found
                    status = ""
                } else {
                    status = "No match found in this note."
                }
            }
        }
    }

    private func toggleChrome() {
        withAnimation(.easeInOut(duration: 0.2)) {
            showChrome.toggle()
        }
    }

    private func move(_ step: Int) {
        guard let i = siblings.firstIndex(of: item), siblings.indices.contains(i + step) else { return }
        flag.on = true
        item = siblings[i + step]
        load()
    }

    private func showFile(_ url: URL) {
        if photoTypes.contains(ext(item.name)) {
            if let img = UIImage(contentsOfFile: url.path) {
                photoImage = img
                totalPages = 1
                page = 1
            } else {
                status = "This image can’t be displayed."
            }
        } else if let doc = PDFDocument(url: url) {
            document = doc
            totalPages = doc.pageCount
            page = min(max(1, store.lastPage(for: fileKey)), max(1, doc.pageCount))
        } else {
            status = "This file can’t be displayed."
        }
    }

    private func openNote(_ dir: URL, count: Int, partial: Bool) {
        noteSizes = loadNotePageSizes(dir: dir, count: count)
        noteDir = dir
        totalPages = count
        incomplete = partial
        page = min(max(1, store.lastPage(for: fileKey)), max(1, count))
    }

    private func load() {
        noteDir = nil
        noteSizes = []
        document = nil
        photoImage = nil
        mediaURL = nil
        note = nil
        page = 1
        totalPages = 0
        incomplete = false
        jumpTarget = nil
        status = "Loading…"
        flag = Flag()

        if currentLocalURL == nil {
            store.recordRecent(item, in: folder)
        }

        if isMedia {
            if let local = currentLocalURL {
                mediaURL = local
            } else {
                mediaURL = FTPStreamProxy.shared.url(remote: remotePath, size: item.size, name: item.name)
                if mediaURL == nil {
                    status = "Couldn’t start the local media stream."
                }
            }
            return
        }

        // Direct local file path (from Offline tab)
        if let local = currentLocalURL {
            if ext(local.lastPathComponent) != "sdocx" {
                showFile(local)
            } else {
                let pages = local.appendingPathExtension("svg2")
                if let text = try? String(contentsOf: pages.appendingPathComponent("done"), encoding: .utf8),
                   let count = Int(text) {
                    openNote(pages, count: count, partial: false)
                } else {
                    status = "Preparing note…"
                    note = local
                }
            }
            return
        }

        let current = flag, wanted = item, remote = join(folder, item.name)
        let key = cacheKey(remote: remote, size: item.size, stamp: item.stamp)
        let dir = cacheDir.appendingPathComponent(key)
        let file = dir.appendingPathComponent("file." + ext(item.name))
        let m = model

        viewQueue.async {
            do {
                if !FileManager.default.fileExists(atPath: file.path) {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let part = dir.appendingPathComponent("part")
                    try m.session { ftp in
                        var last = Date.distantPast
                        try ftp.download(remote, to: part) { n in
                            if current.on { throw FTPError(text: "Cancelled") }
                            if Date().timeIntervalSince(last) > 0.3 {
                                last = Date()
                                DispatchQueue.main.async {
                                    if !current.on { status = "Loading \(bytes(n)) of \(bytes(wanted.size))" }
                                }
                            }
                        }
                    }
                    try FileManager.default.moveItem(at: part, to: file)
                }
                DispatchQueue.main.async {
                    if current.on { return }
                    let pages = file.appendingPathExtension("svg2")
                    if ext(wanted.name) != "sdocx" {
                        showFile(file)
                    } else if let text = try? String(contentsOf: pages.appendingPathComponent("done"), encoding: .utf8),
                              let count = Int(text) {
                        openNote(pages, count: count, partial: false)
                    } else {
                        status = "Preparing note…"
                        note = file
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    if !current.on { status = error.localizedDescription }
                }
            }
        }
    }
}

// MARK: - Continuous Vertical PDF Viewer

struct PDFViewer: UIViewRepresentable {
    let document: PDFDocument
    let initialPage: Int
    @Binding var jumpTarget: Int?
    let onPageChange: (Int) -> Void
    let onTap: () -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onPageChange: (Int) -> Void = { _ in }
        var onTap: () -> Void = {}
        weak var pdfView: PDFView?
        var observer: NSObjectProtocol?

        @objc func tapped(_ g: UITapGestureRecognizer) {
            onTap()
        }

        func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool { true }

        deinit {
            if let o = observer { NotificationCenter.default.removeObserver(o) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.autoScales = true
        view.backgroundColor = .clear
        view.document = document

        if initialPage > 1, let p = document.page(at: min(initialPage - 1, document.pageCount - 1)) {
            DispatchQueue.main.async { view.go(to: p) }
        }

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.numberOfTapsRequired = 1
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)

        context.coordinator.pdfView = view
        context.coordinator.onPageChange = onPageChange
        context.coordinator.onTap = onTap
        let coord = context.coordinator
        coord.observer = NotificationCenter.default.addObserver(
            forName: .PDFViewPageChanged, object: view, queue: .main
        ) { [weak view, weak coord] _ in
            guard let v = view, let coord, let p = v.currentPage, let d = v.document else { return }
            let idx = d.index(for: p)
            if idx != NSNotFound {
                coord.onPageChange(idx + 1)
            }
        }
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        context.coordinator.onPageChange = onPageChange
        context.coordinator.onTap = onTap
        if view.document !== document { view.document = document }
        if let target = jumpTarget, let p = document.page(at: max(0, min(target - 1, document.pageCount - 1))) {
            DispatchQueue.main.async {
                view.go(to: p)
                self.jumpTarget = nil
            }
        }
    }

    static func dismantleUIView(_ view: PDFView, coordinator: Coordinator) {
        if let o = coordinator.observer {
            NotificationCenter.default.removeObserver(o)
            coordinator.observer = nil
        }
    }
}

// MARK: - Photo Viewer (Pinch + Double-Tap Zoom + Horizontal Swipe)

struct PhotoZoomView: UIViewRepresentable {
    let image: UIImage
    let canSwipe: Bool
    let onSwipe: (Int) -> Void
    let onTap: () -> Void

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var onSwipe: (Int) -> Void = { _ in }
        var onTap: () -> Void = {}
        weak var scrollView: UIScrollView?
        weak var imageView: UIImageView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc func doubleTapped(_ g: UITapGestureRecognizer) {
            guard let sv = scrollView else { return }
            if sv.zoomScale > 1.05 {
                sv.setZoomScale(1.0, animated: true)
            } else {
                let pt = g.location(in: imageView)
                let size = CGSize(width: sv.bounds.width / 2.5, height: sv.bounds.height / 2.5)
                let rect = CGRect(x: pt.x - size.width / 2, y: pt.y - size.height / 2, width: size.width, height: size.height)
                sv.zoom(to: rect, animated: true)
            }
        }

        @objc func singleTapped(_ g: UITapGestureRecognizer) {
            onTap()
        }

        @objc func swiped(_ g: UISwipeGestureRecognizer) {
            guard let sv = scrollView, sv.zoomScale <= 1.05 else { return }
            onSwipe(g.direction == .left ? 1 : -1)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let sv = UIScrollView()
        sv.delegate = context.coordinator
        sv.minimumZoomScale = 1.0
        sv.maximumZoomScale = 5.0
        sv.showsVerticalScrollIndicator = false
        sv.showsHorizontalScrollIndicator = false
        sv.backgroundColor = .clear

        let iv = UIImageView(image: image)
        iv.contentMode = .scaleAspectFit
        iv.frame = sv.bounds
        iv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        sv.addSubview(iv)

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        sv.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.singleTapped(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        sv.addGestureRecognizer(singleTap)

        if canSwipe {
            for dir in [UISwipeGestureRecognizer.Direction.left, .right] {
                let s = UISwipeGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.swiped(_:)))
                s.direction = dir
                sv.addGestureRecognizer(s)
            }
        }

        context.coordinator.scrollView = sv
        context.coordinator.imageView = iv
        context.coordinator.onSwipe = onSwipe
        context.coordinator.onTap = onTap
        return sv
    }

    func updateUIView(_ sv: UIScrollView, context: Context) {
        context.coordinator.onSwipe = onSwipe
        context.coordinator.onTap = onTap
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            sv.setZoomScale(1.0, animated: false)
        }
    }
}

// MARK: - Note Converter (WASM -> SVG pages + sizes.json)

/// Runs the bundled WebAssembly parser in a hidden web view and saves one SVG per page.
struct NoteConverter: UIViewRepresentable {
    let note: URL
    let progress: (String) -> Void
    let done: (Int, String?) -> Void

    final class Coordinator: NSObject, WKURLSchemeHandler, WKScriptMessageHandler, WKNavigationDelegate {
        var progress: (String) -> Void = { _ in }
        var note: URL?
        var done: (Int, String?) -> Void = { _, _ in }
        private var saved = 0
        private var pageSizes: [PageSize] = []
        private var pdfs: [Int: PDFDocument] = [:]
        private var papers: [[Double]] = []
        private var missing = false
        private var step = "Starting"
        private var finished = false
        private let workQueue = DispatchQueue(label: "note.convert")
        private var zipData: Data?

        private func finish(_ error: String?) {
            DispatchQueue.main.async {
                if self.finished { return }
                self.finished = true
                if let note = self.note, !self.pageSizes.isEmpty {
                    let dir = note.appendingPathExtension("svg2")
                    if let data = try? JSONEncoder().encode(self.pageSizes) {
                        try? data.write(to: dir.appendingPathComponent("sizes.json"), options: .atomic)
                    }
                }
                self.done(self.saved, error)
            }
        }

        private func extractZipEntry(named name: String, from data: Data) -> Data? {
            let bytes = [UInt8](data)
            func u16(_ o: Int) -> Int {
                guard o + 1 < bytes.count else { return 0 }
                return Int(bytes[o]) | (Int(bytes[o + 1]) << 8)
            }
            func u32(_ o: Int) -> Int {
                guard o + 3 < bytes.count else { return 0 }
                return Int(bytes[o]) | (Int(bytes[o + 1]) << 8) | (Int(bytes[o + 2]) << 16) | (Int(bytes[o + 3]) << 24)
            }
            guard bytes.count >= 22 else { return nil }
            var end = bytes.count - 22
            while end >= 0 && u32(end) != 0x06054b50 { end -= 1 }
            guard end >= 0 else { return nil }
            let totalEntries = u16(end + 10)
            var p = u32(end + 16)
            for _ in 0..<totalEntries {
                guard p + 46 <= bytes.count, u32(p) == 0x02014b50 else { break }
                let method = u16(p + 10)
                let compSize = u32(p + 20)
                let uncompSize = u32(p + 24)
                let nameLen = u16(p + 28)
                let extraLen = u16(p + 30)
                let commentLen = u16(p + 32)
                let localOffset = u32(p + 42)
                guard p + 46 + nameLen <= bytes.count else { break }
                let entryName = String(decoding: bytes[(p + 46)..<(p + 46 + nameLen)], as: UTF8.self)
                if entryName == name {
                    guard localOffset + 30 <= bytes.count else { return nil }
                    let lNameLen = u16(localOffset + 26)
                    let lExtraLen = u16(localOffset + 28)
                    let start = localOffset + 30 + lNameLen + lExtraLen
                    guard start + compSize <= bytes.count else { return nil }
                    if method == 0 {
                        return Data(bytes[start..<(start + compSize)])
                    } else if method == 8 {
                        var dstSize = max(uncompSize, compSize * 4, 4096)
                        for _ in 0..<4 {
                            var dst = Data(count: dstSize)
                            let decoded = dst.withUnsafeMutableBytes { dstBuf -> Int in
                                bytes.withUnsafeBytes { srcBuf in
                                    let srcPtr = srcBuf.baseAddress!.assumingMemoryBound(to: UInt8.self).advanced(by: start)
                                    let dstPtr = dstBuf.baseAddress!.assumingMemoryBound(to: UInt8.self)
                                    return compression_decode_buffer(dstPtr, dstSize, srcPtr, compSize, nil, COMPRESSION_ZLIB)
                                }
                            }
                            if decoded > 0 && decoded < dstSize {
                                dst.count = decoded
                                return dst
                            }
                            dstSize *= 4
                        }
                    }
                    return nil
                }
                p += 46 + nameLen + extraLen + commentLen
            }
            return nil
        }

        static let html = """
        <script>
        const post = m => webkit.messageHandlers.out.postMessage(m);
        addEventListener('error', e => post('error:' + (e.message || 'A script failed to load')), true);
        addEventListener('unhandledrejection', e => post('error:' + e.reason));
        </script>
        <script type="module">
        try {
          post('step:Loading parser');
          const lib = await import('./sdocx.js');
          await lib.default();
          post('step:Reading note');
          const data = new Uint8Array(await (await fetch('note')).arrayBuffer());
          post('step:Parsing note');
          const session = new lib.DocumentSession(data);
          const total = session.page_count;
          const { document: note, layout } = session.inspection();
          const media = note.metadata.media_manifest?.entries ?? [];
          const sentIds = new Set();
          let missing = false;
          for (let i = 0; i < total; i++) {
            post('step:Drawing page ' + (i + 1) + ' of ' + total);
            const papers = [];
            for (const r of note.pages[layout.pages[i].source_page_index]?.background?.pdf_paper ?? []) {
              const file = media.find(e => e.bind_id === r.media_id)?.file_name;
              if (file && !sentIds.has(r.media_id)) {
                post('pdfref:' + r.media_id + ':' + file);
                sentIds.add(r.media_id);
              }
              if (!file) { missing = true; continue; }
              const [left, top, right, bottom] = Object.values(r.rectangle)[0];
              papers.push([r.media_id, r.page_index, left, top, right - left, bottom - top]);
            }
            post('paper:' + JSON.stringify(papers));
            post('page:' + session.render_svg(i, 'light'));
          }
          post(missing ? 'done:missing' : 'done:');
        } catch (e) { post('error:' + e); }
        </script>
        """

        func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
            guard let url = task.request.url else { return }
            let name = url.lastPathComponent
            var data: Data?
            var type = "text/html"
            if name == "index.html" { data = Data(Self.html.utf8) }
            else if name == "note", let n = note {
                if let cached = zipData { data = cached }
                else if let loaded = try? Data(contentsOf: n) { zipData = loaded; data = loaded }
                type = "application/octet-stream"
            }
            else if let file = Bundle.main.url(forResource: name, withExtension: nil) {
                data = try? Data(contentsOf: file)
                type = name.hasSuffix(".wasm") ? "application/wasm" : "text/javascript"
            }
            let response = HTTPURLResponse(url: url, statusCode: data == nil ? 404 : 200, httpVersion: nil, headerFields: ["Content-Type": type])!
            task.didReceive(response)
            task.didReceive(data ?? Data())
            task.didFinish()
        }

        func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            finish("The note converter crashed, possibly out of memory.\nLast step: \(step)")
        }

        private func addPaper(to svg: String, currentPapers: [[Double]]) -> String {
            var images = ""
            for p in currentPapers where p.count == 6 && p[4] > 0 && p[5] > 0 {
                autoreleasepool {
                    guard let page = pdfs[Int(p[0])]?.page(at: Int(p[1])) else { missing = true; return }
                    let size = CGSize(width: 1400, height: 1400 * p[5] / p[4])
                    let thumb = page.thumbnail(of: size, for: .cropBox)
                    let format = UIGraphicsImageRendererFormat()
                    format.scale = 1
                    let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { c in
                        UIColor.white.setFill()
                        c.fill(CGRect(origin: .zero, size: size))
                        thumb.draw(in: CGRect(origin: .zero, size: size))
                    }
                    images += "<image x=\"\(p[2])\" y=\"\(p[3])\" width=\"\(p[4])\" height=\"\(p[5])\" preserveAspectRatio=\"none\" href=\"data:image/jpeg;base64,\(jpeg.base64EncodedString())\"/>"
                }
            }
            if images.isEmpty { return svg }
            guard let paper = svg.range(of: "^\\s*<svg\\b[^>]*>\\s*<rect\\b[^>]*/>", options: .regularExpression) else {
                missing = true
                return svg
            }
            var out = svg
            out.insert(contentsOf: images, at: paper.upperBound)
            return out
        }

        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
            if finished { return }
            let text = message.body as? String ?? ""
            if text.hasPrefix("step:") {
                step = String(text.dropFirst(5))
                progress(step)
            } else if text.hasPrefix("pdfref:") {
                let fields = text.split(separator: ":", maxSplits: 2)
                if fields.count == 3, let id = Int(fields[1]) {
                    let fileName = String(fields[2])
                    workQueue.async {
                        guard !self.finished else { return }
                        if self.zipData == nil, let n = self.note { self.zipData = try? Data(contentsOf: n) }
                        if let raw = self.zipData, let pdfData = self.extractZipEntry(named: "media/" + fileName, from: raw) {
                            self.pdfs[id] = PDFDocument(data: pdfData)
                        } else {
                            self.missing = true
                        }
                    }
                }
            } else if text.hasPrefix("paper:") {
                let decoded = (try? JSONDecoder().decode([[Double]].self, from: Data(text.dropFirst(6).utf8))) ?? []
                workQueue.async { self.papers = decoded }
            } else if text.hasPrefix("page:") {
                guard let note = note else {
                    return finish("A page couldn’t be read.\nLast step: \(step)")
                }
                let svgText = String(text.dropFirst(5))
                workQueue.async {
                    guard !self.finished else { return }
                    do {
                        let dir = note.appendingPathExtension("svg2")
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        let svgURL = dir.appendingPathComponent("\(self.saved + 1).svg")
                        try Data(self.addPaper(to: svgText, currentPapers: self.papers).utf8).write(to: svgURL)
                        self.pageSizes.append(parseSVGSize(at: svgURL))
                        self.saved += 1
                    } catch {
                        self.finish("Couldn’t save a page: \(error.localizedDescription)")
                    }
                }
            } else if text == "done:" {
                workQueue.async {
                    self.finish(self.missing ? "Some PDF pages couldn’t be drawn." : self.saved > 0 ? nil : "This note has no pages to show.")
                }
            } else if text == "done:missing" {
                workQueue.async {
                    self.finish("Some PDF pages couldn’t be drawn.")
                }
            } else {
                finish("Couldn’t open this note.\n\(text.prefix(200))\nLast step: \(step)")
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        // Clear any stale partial conversion output before starting fresh.
        try? FileManager.default.removeItem(at: note.appendingPathExtension("svg2"))
        context.coordinator.note = note
        context.coordinator.done = done
        context.coordinator.progress = progress
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(context.coordinator, forURLScheme: "app")
        config.userContentController.add(context.coordinator, name: "out")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: URL(string: "app://local/index.html")!))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.stopLoading()
        view.navigationDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "out")
    }
}