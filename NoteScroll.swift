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


/// iOS-style overlay scrollbar for the note web view. It appears while
/// scrolling, fades out when the page is still, and can be long-pressed and
/// dragged to scrub through the whole note.
final class NoteScrollContainerView: UIView {
    let webView: WKWebView
    private let thumbHitArea = UIView()
    private let thumb = UIView()
    private let pageLabel = UILabel()
    var totalPages = 1
    private var observations: [NSKeyValueObservation] = []
    private var hideWorkItem: DispatchWorkItem?
    private var isDraggingThumb = false

    var zoomKey = "rf_note_zoom"

    init(webView: WKWebView) {
        self.webView = webView
        super.init(frame: .zero)
        backgroundColor = webView.backgroundColor
        addSubview(webView)

        thumb.backgroundColor = UIColor.white.withAlphaComponent(0.55)
        thumb.layer.cornerRadius = 3
        thumb.isUserInteractionEnabled = false
        thumbHitArea.backgroundColor = .clear
        thumbHitArea.addSubview(thumb)
        addSubview(thumbHitArea)
        pageLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        pageLabel.textColor = .white
        pageLabel.textAlignment = .center
        pageLabel.backgroundColor = UIColor.black.withAlphaComponent(0.62)
        pageLabel.layer.cornerRadius = 14
        pageLabel.layer.masksToBounds = true
        pageLabel.alpha = 0
        addSubview(pageLabel)

        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.contentInset = .zero
        webView.scrollView.scrollIndicatorInsets = .zero
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        webView.scrollView.panGestureRecognizer.addTarget(self, action: #selector(scrollPanChanged(_:)))

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(thumbLongPressed(_:)))
        longPress.minimumPressDuration = 0.22
        longPress.allowableMovement = 10000
        thumbHitArea.addGestureRecognizer(longPress)

        observations = [
            webView.scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                self?.updateThumb(show: true)
            },
            webView.scrollView.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
                self?.updateThumb(show: false)
            },
            webView.scrollView.observe(\.zoomScale, options: [.new]) { [weak self] scrollView, _ in
                guard let self else { return }
                UserDefaults.standard.set(Double(scrollView.zoomScale), forKey: self.zoomKey)
            }
        ]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        webView.frame = bounds
        updateThumb(show: false)
    }

    func flashScrollbar() {
        updateThumb(show: true)
    }

    @objc private func scrollPanChanged(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began || gesture.state == .changed {
            updateThumb(show: true)
        } else if gesture.state == .ended || gesture.state == .cancelled {
            scheduleHide()
        }
    }

    @objc private func thumbLongPressed(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            isDraggingThumb = true
            hideWorkItem?.cancel()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            UIView.animate(withDuration: 0.15) {
                self.thumbHitArea.alpha = 1
                self.thumb.backgroundColor = UIColor.white.withAlphaComponent(0.85)
            }
            scrub(to: gesture.location(in: self).y)
        case .changed:
            scrub(to: gesture.location(in: self).y)
        case .ended, .cancelled, .failed:
            isDraggingThumb = false
            thumb.backgroundColor = UIColor.white.withAlphaComponent(0.55)
            scheduleHide()
        default:
            break
        }
    }

    private func scrub(to y: CGFloat) {
        let scrollView = webView.scrollView
        let viewport = scrollView.bounds.height
        let contentHeight = scrollView.contentSize.height
        guard contentHeight > viewport, bounds.height > 0 else { return }
        let fraction = min(1, max(0, y / bounds.height))
        let maxOffset = contentHeight - viewport
        scrollView.setContentOffset(CGPoint(x: 0, y: fraction * maxOffset), animated: false)
        updateThumb(show: true)
    }

    private func updateThumb(show: Bool) {
        let scrollView = webView.scrollView
        let viewport = scrollView.bounds.height
        let contentHeight = scrollView.contentSize.height
        guard bounds.width > 0, bounds.height > 0, viewport > 0, contentHeight > viewport else {
            thumbHitArea.isHidden = true
            return
        }
        thumbHitArea.isHidden = false
        let trackHeight = bounds.height - 16
        let thumbHeight = max(44, trackHeight * viewport / contentHeight)
        let maxOffset = contentHeight - viewport
        let fraction = min(1, max(0, scrollView.contentOffset.y / maxOffset))
        let thumbY = 8 + fraction * (trackHeight - thumbHeight)
        thumbHitArea.frame = CGRect(x: bounds.width - 30, y: thumbY, width: 30, height: thumbHeight)
        let pillWidth: CGFloat = isDraggingThumb ? 10 : 6
        thumb.frame = CGRect(x: 30 - pillWidth - 3, y: 0, width: pillWidth, height: thumbHeight)
        thumb.layer.cornerRadius = pillWidth / 2
        let page = min(totalPages, max(1, Int(fraction * Double(max(1, totalPages - 1))) + 1))
        pageLabel.text = "Page \(page) of \(totalPages)"
        pageLabel.frame = CGRect(x: bounds.width - 132, y: min(bounds.height - 44, max(8, thumbY + thumbHeight / 2 - 14)), width: 92, height: 28)

        if show || isDraggingThumb {
            hideWorkItem?.cancel()
            UIView.animate(withDuration: 0.15) {
                self.thumbHitArea.alpha = 1
                self.pageLabel.alpha = self.isDraggingThumb ? 1 : 0
            }
            if !isDraggingThumb {
                scheduleHide()
            }
        }
    }

    private func scheduleHide() {
        hideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isDraggingThumb else { return }
            UIView.animate(withDuration: 0.35) {
                self.thumbHitArea.alpha = 0
                self.pageLabel.alpha = 0
            }
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: work)
    }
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

    func makeUIView(context: Context) -> NoteScrollContainerView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "page")
        config.userContentController.add(context.coordinator, name: "tap")
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.backgroundColor = view.backgroundColor
        view.navigationDelegate = context.coordinator

        context.coordinator.onPageChange = onPageChange
        context.coordinator.onTap = onTap
        context.coordinator.initialPage = initialPage
        context.coordinator.webView = view

        let htmlURL = dir.appendingPathComponent("scroll.html")
        try? buildHTML().write(to: htmlURL, atomically: true, encoding: .utf8)
        view.loadFileURL(htmlURL, allowingReadAccessTo: dir)
        let container = NoteScrollContainerView(webView: view)
        container.totalPages = count
        container.zoomKey = "rf_note_zoom_" + dir.path
        let savedZoom = UserDefaults.standard.double(forKey: container.zoomKey)
        if savedZoom > 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                view.scrollView.setZoomScale(CGFloat(savedZoom), animated: false)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            container.flashScrollbar()
        }
        return container
    }

    func updateUIView(_ container: NoteScrollContainerView, context: Context) {
        let view = container.webView
        context.coordinator.onPageChange = onPageChange
        context.coordinator.onTap = onTap
        if let target = jumpTarget {
            DispatchQueue.main.async {
                view.evaluateJavaScript("window.jumpTo(\(target));", completionHandler: nil)
                self.jumpTarget = nil
            }
        }
    }

    static func dismantleUIView(_ container: NoteScrollContainerView, coordinator: Coordinator) {
        container.webView.configuration.userContentController.removeScriptMessageHandler(forName: "page")
        container.webView.configuration.userContentController.removeScriptMessageHandler(forName: "tap")
    }
}
