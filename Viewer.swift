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
        Group {
            HStack { Text("Cache size"); Spacer(); Text(bytes(size)).foregroundColor(.secondary) }
            Button("Clear cache", role: .destructive) {
                try? FileManager.default.removeItem(at: cacheDir)
                size = cacheSize()
            }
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
                    NoteConverter(note: note, progress: { status = "Preparing note…\n" + $0 }) { result in
                        self.note = nil
                        switch result {
                        case .success(let data):
                            let out = note.appendingPathExtension("pdf")
                            try? data.write(to: out)
                            show(out)
                        case .failure(let e): status = e.localizedDescription
                        }
                    }
                    .frame(width: 1, height: 1).opacity(0.01)
                }
                if let document = document {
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
                    if let d = document, d.pageCount > 1 { Text("Page \(page) of \(d.pageCount)") }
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

    func load() {
        document = nil
        note = nil
        page = 1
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
                    let converted = file.appendingPathExtension("pdf")
                    if ext(wanted.name) != "sdocx" { show(file) }
                    else if FileManager.default.fileExists(atPath: converted.path) { show(converted) }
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

/// Runs the bundled WebAssembly parser in a hidden web view and returns PDF data.
struct NoteConverter: UIViewRepresentable {
    let note: URL
    let progress: (String) -> Void
    let done: (Result<Data, Error>) -> Void

    final class Coordinator: NSObject, WKURLSchemeHandler, WKScriptMessageHandler, WKNavigationDelegate {
        var progress: (String) -> Void = { _ in }
        var note: URL?
        var done: (Result<Data, Error>) -> Void = { _ in }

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
          post('step:Drawing pages');
          const pdf = session.render_pdf(undefined, 'auto');
          post('step:Saving PDF');
          const reader = new FileReader();
          reader.onload = () => post('ok:' + reader.result.split(',')[1]);
          reader.readAsDataURL(new Blob([pdf]));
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
            done(.failure(FTPError(text: "The note converter crashed, possibly because it ran out of memory.")))
        }

        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
            let text = message.body as? String ?? ""
            if text.hasPrefix("step:") { progress(String(text.dropFirst(5))) }
            else if text.hasPrefix("ok:"), let data = Data(base64Encoded: String(text.dropFirst(3))) { done(.success(data)) }
            else { done(.failure(FTPError(text: "Couldn’t open this note. It may be locked or unsupported.\n\(text.prefix(200))"))) }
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
