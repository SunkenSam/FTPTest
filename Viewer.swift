import SwiftUI
import UIKit
import PDFKit
import WebKit
import CryptoKit

let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("view")
let photoTypes: Set<String> = ["jpg", "jpeg", "png", "heic", "gif", "webp"]
func ext(_ name: String) -> String { (name as NSString).pathExtension.lowercased() }
func canView(_ name: String) -> Bool { photoTypes.contains(ext(name)) || ["pdf", "sdocx"].contains(ext(name)) }

func cacheSize() -> Int64 {
    let files = FileManager.default.enumerator(at: cacheDir, includingPropertiesForKeys: [.fileSizeKey])
    var total: Int64 = 0
    while let url = files?.nextObject() as? URL {
        total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
    return total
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
        .onAppear { size = cacheSize() }
    }
}

let viewQueue = DispatchQueue(label: "view")

struct ViewerView: View {
    @EnvironmentObject var model: Model
    @Environment(\.dismiss) private var dismiss
    let folder: String
    let siblings: [Item]
    @State private var item: Item
    @State private var document: PDFDocument?
    @State private var note: URL?
    @State private var status = "Loading…"
    @State private var page = 1
    @State private var incomplete = false
    @State private var noteDir: URL?
    @State private var noteCount = 0
    @State private var noteIndex = 1
    @State private var notePage: URL?
    @State private var flag = Flag()

    init(folder: String, siblings: [Item], item: Item) {
        self.folder = folder
        self.siblings = siblings
        _item = State(initialValue: item)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                paper.ignoresSafeArea()
                if let note = note {
                    NoteConverter(note: note, progress: { status = "Preparing note…\n" + $0 }) { count, error in
                        self.note = nil
                        if count > 0 {
                            let dir = note.appendingPathExtension("svg2")
                            // Written only after a complete run, so a partial result is converted again next time.
                            if error == nil { try? String(count).write(to: dir.appendingPathComponent("done"), atomically: true, encoding: .utf8) }
                            openNote(dir, count: count, partial: error != nil)
                        } else {
                            status = error ?? "Couldn’t open this note."
                        }
                    }
                    .frame(width: 1, height: 1).opacity(0.01)
                }
                if let notePage = notePage {
                    SVGPage(url: notePage).id(notePage)
                } else if let document = document {
                    PDFViewer(document: document, swipe: move)
                } else {
                    Text(status).multilineTextAlignment(.center).padding()
                }
            }
            .navigationTitle(item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button("Close") { flag.on = true; dismiss() } }
                ToolbarItem(placement: .bottomBar) {
                    if noteCount > 0 {
                        HStack(spacing: 24) {
                            Button { showNotePage(noteIndex - 1) } label: { Image(systemName: "chevron.left") }.disabled(noteIndex <= 1)
                            Text("Page \(noteIndex) of \(noteCount)" + (incomplete ? " (incomplete)" : ""))
                            Button { showNotePage(noteIndex + 1) } label: { Image(systemName: "chevron.right") }.disabled(noteIndex >= noteCount)
                        }
                    } else if let d = document, d.pageCount > 1 {
                        Text("Page \(page) of \(d.pageCount)")
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .PDFViewPageChanged)) { n in
                if let v = n.object as? PDFView, let p = v.currentPage, let d = v.document { page = d.index(for: p) + 1 }
            }
        }
        .onAppear { load() }
    }

    func move(_ step: Int) {
        guard let i = siblings.firstIndex(of: item), siblings.indices.contains(i + step) else { return }
        flag.on = true
        item = siblings[i + step]
        load()
    }

    func show(_ url: URL) {
        if photoTypes.contains(ext(item.name)) {
            if let image = UIImage(contentsOfFile: url.path), let p = PDFPage(image: image) {
                let d = PDFDocument()
                d.insert(p, at: 0)
                document = d
            }
        } else {
            document = PDFDocument(url: url)
        }
        if document == nil { status = "This file can’t be displayed." }
    }

    func openNote(_ dir: URL, count: Int, partial: Bool) {
        noteDir = dir
        noteCount = count
        incomplete = partial
        showNotePage(1)
    }

    // Only the page on screen is loaded into memory.
    func showNotePage(_ n: Int) {
        guard let dir = noteDir, n >= 1, n <= noteCount else { return }
        noteIndex = n
        // A small page around the SVG gives fit-to-width and pinch zoom.
        let html = "<meta name=viewport content='width=device-width,initial-scale=1,maximum-scale=8'><body style='margin:0'><img src='\(n).svg' style='width:100%'>"
        let url = dir.appendingPathComponent("\(n).html")
        do {
            try html.write(to: url, atomically: true, encoding: .utf8)
            notePage = url
        } catch {
            notePage = nil
            status = "Page \(n) can’t be displayed."
        }
    }

    func load() {
        noteDir = nil
        noteCount = 0
        notePage = nil
        document = nil
        note = nil
        page = 1
        incomplete = false
        status = "Loading…"
        flag = Flag()
        let current = flag, wanted = item, remote = join(folder, item.name)
        let key = SHA256.hash(data: Data("\(remote)|\(item.size)|\(item.stamp)".utf8)).map { String(format: "%02x", $0) }.joined()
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
                                DispatchQueue.main.async { if !current.on { status = "Loading \(bytes(n)) of \(bytes(wanted.size))" } }
                            }
                        }
                    }
                    try FileManager.default.moveItem(at: part, to: file)
                }
                DispatchQueue.main.async {
                    if current.on { return }
                    let pages = file.appendingPathExtension("svg2")
                    if ext(wanted.name) != "sdocx" { show(file) }
                    else if let text = try? String(contentsOf: pages.appendingPathComponent("done"), encoding: .utf8), let count = Int(text) {
                        openNote(pages, count: count, partial: false)
                    }
                    else { status = "Preparing note…"; note = file }
                }
            } catch {
                DispatchQueue.main.async { if !current.on { status = error.localizedDescription } }
            }
        }
    }
}

struct PDFViewer: UIViewRepresentable {
    let document: PDFDocument
    let swipe: (Int) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var swipe: (Int) -> Void = { _ in }
        @objc func swiped(_ g: UISwipeGestureRecognizer) {
            guard let v = g.view as? PDFView, v.scaleFactor <= v.scaleFactorForSizeToFit * 1.05 else { return }
            swipe(g.direction == .left ? 1 : -1)
        }
        func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool { true }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.backgroundColor = .clear
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let g = UISwipeGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.swiped(_:)))
            g.direction = direction
            g.delegate = context.coordinator
            view.addGestureRecognizer(g)
        }
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        context.coordinator.swipe = swipe
        if view.document !== document { view.document = document }
    }
}

struct SVGPage: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.isOpaque = false
        view.backgroundColor = .clear
        view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}
}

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
        private var pdfs: [Int: PDFDocument] = [:]
        private var papers: [[Double]] = []
        private var missing = false
        private var step = "Starting"
        private var finished = false

        private func finish(_ error: String?) {
            if finished { return }
            finished = true
            done(saved, error)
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
          // Pages imported from a PDF aren't in the SVG, so the app draws them underneath.
          const { document: note, layout } = session.inspection();
          const media = note.metadata.media_manifest?.entries ?? [];
          const dataURL = blob => new Promise((resolve, reject) => {
            const reader = new FileReader();
            reader.onload = () => resolve(reader.result);
            reader.onerror = () => reject(reader.error);
            reader.readAsDataURL(blob);
          });
          const zipEntry = async name => {
            const v = new DataView(data.buffer), dec = new TextDecoder();
            let end = data.length - 22;
            while (end >= 0 && v.getUint32(end, true) !== 0x06054b50) end--;
            if (end < 0) return null;
            let p = v.getUint32(end + 16, true);
            for (let n = v.getUint16(end + 10, true); n > 0; n--) {
              const method = v.getUint16(p + 10, true), size = v.getUint32(p + 20, true);
              const len = v.getUint16(p + 28, true), local = v.getUint32(p + 42, true);
              if (dec.decode(data.subarray(p + 46, p + 46 + len)) === name) {
                const start = local + 30 + v.getUint16(local + 26, true) + v.getUint16(local + 28, true);
                const raw = data.slice(start, start + size);
                if (method === 0) return new Blob([raw]);
                const stream = new Blob([raw]).stream().pipeThrough(new DecompressionStream('deflate-raw'));
                return await new Response(stream).blob();
              }
              p += 46 + len + v.getUint16(p + 30, true) + v.getUint16(p + 32, true);
            }
            return null;
          };
          const sent = new Set();
          let missing = false;
          for (let i = 0; i < total; i++) {
            post('step:Drawing page ' + (i + 1) + ' of ' + total);
            const papers = [];
            for (const r of note.pages[layout.pages[i].source_page_index]?.background?.pdf_paper ?? []) {
              const file = media.find(e => e.bind_id === r.media_id)?.file_name;
              if (file && !sent.has(file)) {
                const blob = await zipEntry('media/' + file);
                if (blob) {
                  post('pdf:' + r.media_id + ':' + (await dataURL(blob)).split(',')[1]);
                  sent.add(file);
                }
              }
              if (!file || !sent.has(file)) { missing = true; continue; }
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
            else if name == "note", let n = note { data = try? Data(contentsOf: n); type = "application/octet-stream" }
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

        // Puts the imported PDF pages over the SVG's background rectangle and under the ink.
        private func addPaper(to svg: String) -> String {
            var images = ""
            for p in papers where p.count == 6 && p[4] > 0 && p[5] > 0 {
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
            let text = message.body as? String ?? ""
            if text.hasPrefix("step:") {
                step = String(text.dropFirst(5))
                progress(step)
            } else if text.hasPrefix("pdf:") {
                let fields = text.split(separator: ":", maxSplits: 2)
                if fields.count == 3, let id = Int(fields[1]), let data = Data(base64Encoded: String(fields[2])) {
                    pdfs[id] = PDFDocument(data: data)
                }
            } else if text.hasPrefix("paper:") {
                papers = (try? JSONDecoder().decode([[Double]].self, from: Data(text.dropFirst(6).utf8))) ?? []
            } else if text.hasPrefix("page:") {
                guard let note = note else {
                    return finish("A page couldn’t be read.\nLast step: \(step)")
                }
                do {
                    let dir = note.appendingPathExtension("svg2")
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try Data(addPaper(to: String(text.dropFirst(5))).utf8).write(to: dir.appendingPathComponent("\(saved + 1).svg"))
                    saved += 1
                } catch {
                    finish("Couldn’t save a page: \(error.localizedDescription)")
                }
            } else if text == "done:" {
                finish(missing ? "Some PDF pages couldn’t be drawn." : saved > 0 ? nil : "This note has no pages to show.")
            } else if text == "done:missing" {
                finish("Some PDF pages couldn’t be drawn.")
            } else {
                finish("Couldn’t open this note.\n\(text.prefix(200))\nLast step: \(step)")
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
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
        view.configuration.userContentController.removeScriptMessageHandler(forName: "out")
    }
}
