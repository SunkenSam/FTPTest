import SwiftUI
import UIKit
import WebKit

struct PageSize: Codable {
    let w: Double
    let h: Double
}

/// Reads SVG dimensions from viewBox or width/height attributes.
func parseSVGSize(at url: URL) -> PageSize {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return PageSize(w: 1000, h: 1414) }
    defer { try? handle.close() }
    let headerData = (try? handle.read(upToCount: 1024)) ?? Data()
    let header = String(decoding: headerData, as: UTF8.self)

    if let vbRange = header.range(of: #"viewBox\s*=\s*["']([^"']+)["']"#, options: .regularExpression) {
        let match = String(header[vbRange])
        if let q1 = match.firstIndex(where: { $0 == "\"" || $0 == "'" }) {
            let inner = match[match.index(after: q1)...].dropLast()
            let nums = inner.split { $0 == " " || $0 == "," }.compactMap { Double($0) }
            if nums.count == 4, nums[2] > 0, nums[3] > 0 {
                return PageSize(w: nums[2], h: nums[3])
            }
        }
    }

    func attr(_ name: String) -> Double? {
        let pattern = #"\b"# + name + #"\s*=\s*["']([0-9.]+)"#
        guard let r = header.range(of: pattern, options: .regularExpression) else { return nil }
        let s = String(header[r])
        if let q = s.firstIndex(where: { $0 == "\"" || $0 == "'" }) {
            return Double(s[s.index(after: q)...])
        }
        return nil
    }

    if let w = attr("width"), let h = attr("height"), w > 0, h > 0 {
        return PageSize(w: w, h: h)
    }
    return PageSize(w: 1000, h: 1414)
}

func loadNotePageSizes(dir: URL, count: Int) -> [PageSize] {
    let sizesURL = dir.appendingPathComponent("sizes.json")
    if let data = try? Data(contentsOf: sizesURL),
       let saved = try? JSONDecoder().decode([PageSize].self, from: data),
       saved.count == count {
        return saved
    }
    var sizes: [PageSize] = []
    sizes.reserveCapacity(count)
    for i in 1...max(1, count) {
        sizes.append(parseSVGSize(at: dir.appendingPathComponent("\(i).svg")))
    }
    if let data = try? JSONEncoder().encode(sizes) {
        try? data.write(to: sizesURL, options: .atomic)
    }
    return sizes
}

/// Single-WKWebView continuous vertical scrolling viewer for .sdocx SVG pages.
/// Uses IntersectionObserver to lazily load visible + adjacent pages and unload distant ones.
struct NoteScrollView: UIViewRepresentable {
    let dir: URL
    let count: Int
    let sizes: [PageSize]
    let initialPage: Int
    @Binding var jumpTarget: Int?
    let onPageChange: (Int) -> Void
    let onTap: () -> Void

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var onPageChange: (Int) -> Void = { _ in }
        var onTap: () -> Void = {}
        var initialPage: Int = 1
        var didJumpInitial = false
        weak var webView: WKWebView?

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "page", let n = message.body as? Int {
                DispatchQueue.main.async { self.onPageChange(n) }
            } else if message.name == "tap" {
                DispatchQueue.main.async { self.onTap() }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if !didJumpInitial && initialPage > 1 {
                didJumpInitial = true
                webView.evaluateJavaScript("window.jumpTo(\(initialPage));", completionHandler: nil)
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            webView.reload()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private func buildHTML() -> String {
        var divs = ""
        for i in 0..<count {
            let s = i < sizes.count ? sizes[i] : PageSize(w: 1000, h: 1414)
            let w = max(1, s.w)
            let h = max(1, s.h)
            let pageNum = i + 1
            divs += "<div class='page' data-page='\(pageNum)' data-src='\(pageNum).svg' style='aspect-ratio:\(w)/\(h)'></div>\n"
        }
        return """
        <!doctype html>
        <html>
        <head>
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=6,user-scalable=yes">
        <style>
          * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
          html, body {
            margin: 0;
            padding: 0;
            background: #1B211D;
            width: 100%;
          }
          body {
            padding: 10px 0 80px 0;
          }
          .page {
            position: relative;
            width: 100%;
            background: #252C27;
            margin: 0 0 12px 0;
            overflow: hidden;
          }
          .page img {
            position: absolute;
            inset: 0;
            width: 100%;
            height: 100%;
            display: block;
            background: #FFFFFF;
          }
        </style>
        </head>
        <body>
        \(divs)
        <script>
        const pages = Array.from(document.querySelectorAll('.page'));
        let lastReported = 0;

        const io = new IntersectionObserver((entries) => {
          for (const entry of entries) {
            const el = entry.target;
            if (entry.isIntersecting) {
              if (!el.firstChild) {
                const img = document.createElement('img');
                img.decoding = 'async';
                img.src = el.dataset.src;
                el.appendChild(img);
              }
            } else {
              if (el.firstChild) {
                const img = el.firstChild;
                img.src = '';
                el.removeChild(img);
              }
            }
          }
        }, { rootMargin: '1400px 0px 1400px 0px' });

        pages.forEach(p => io.observe(p));

        function reportVisiblePage() {
          const mid = window.innerHeight * 0.4;
          let best = 1;
          let bestDist = Infinity;
          for (const p of pages) {
            const r = p.getBoundingClientRect();
            if (r.top <= mid && r.bottom >= mid) {
              best = Number(p.dataset.page);
              break;
            }
            const d = Math.abs(r.top - mid);
            if (d < bestDist) {
              bestDist = d;
              best = Number(p.dataset.page);
            }
          }
          if (best !== lastReported) {
            lastReported = best;
            window.webkit.messageHandlers.page.postMessage(best);
          }
        }

        let scrollTimer = null;
        window.addEventListener('scroll', () => {
          if (scrollTimer) return;
          scrollTimer = setTimeout(() => {
            scrollTimer = null;
            reportVisiblePage();
          }, 120);
        }, { passive: true });

        window.jumpTo = (n) => {
          const el = pages[Math.max(0, Math.min(pages.length - 1, n - 1))];
          if (el) {
            el.scrollIntoView({ behavior: 'auto', block: 'start' });
            reportVisiblePage();
          }
        };

        // Single tap toggles viewer controls
        let startX = 0, startY = 0, startT = 0;
        document.addEventListener('touchstart', (e) => {
          if (e.touches.length === 1) {
            startX = e.touches[0].clientX;
            startY = e.touches[0].clientY;
            startT = Date.now();
          }
        }, { passive: true });
        document.addEventListener('touchend', (e) => {
          if (e.changedTouches.length === 1 && Date.now() - startT < 260) {
            const dx = Math.abs(e.changedTouches[0].clientX - startX);
            const dy = Math.abs(e.changedTouches[0].clientY - startY);
            if (dx < 10 && dy < 10) {
              window.webkit.messageHandlers.tap.postMessage(1);
            }
          }
        }, { passive: true });

        setTimeout(reportVisiblePage, 150);
        </script>
        </body>
        </html>
        """
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "page")
        config.userContentController.add(context.coordinator, name: "tap")
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = UIColor(red: 0x1B/255.0, green: 0x21/255.0, blue: 0x1D/255.0, alpha: 1)
        view.scrollView.backgroundColor = view.backgroundColor
        view.navigationDelegate = context.coordinator

        context.coordinator.onPageChange = onPageChange
        context.coordinator.onTap = onTap
        context.coordinator.initialPage = initialPage
        context.coordinator.webView = view

        let htmlURL = dir.appendingPathComponent("scroll.html")
        try? buildHTML().write(to: htmlURL, atomically: true, encoding: .utf8)
        view.loadFileURL(htmlURL, allowingReadAccessTo: dir)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.onPageChange = onPageChange
        context.coordinator.onTap = onTap
        if let target = jumpTarget {
            DispatchQueue.main.async {
                view.evaluateJavaScript("window.jumpTo(\(target));", completionHandler: nil)
                self.jumpTarget = nil
            }
        }
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "page")
        view.configuration.userContentController.removeScriptMessageHandler(forName: "tap")
    }
}
