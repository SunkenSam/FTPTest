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
    guard count > 0 else { return [] }
    let sizesURL = dir.appendingPathComponent("sizes.json")
    if let data = try? Data(contentsOf: sizesURL),
       let saved = try? JSONDecoder().decode([PageSize].self, from: data),
       saved.count == count {
        return saved
    }
    var sizes: [PageSize] = []
    sizes.reserveCapacity(count)
    for i in 1...count {
        sizes.append(parseSVGSize(at: dir.appendingPathComponent("\(i).svg")))
    }
    if let data = try? JSONEncoder().encode(sizes) {
        try? data.write(to: sizesURL, options: .atomic)
    }
    return sizes
}

/// Overlay scrollbar + pinch-to-zoom-out multi-page controller for the .sdocx web view.
/// Pinching below 1.0x smoothly transitions into a scaled single-column or 2/3-column
/// multi-page overview; tapping any miniature page or pinching back to 1.0x returns to
/// native 1.0x–6.0x WebKit zooming.
final class NoteScrollContainerView: UIView, UIGestureRecognizerDelegate {
    let webView: WKWebView
    private let thumbHitArea = UIView()
    private let thumb = UIView()
    private let pageLabel = UILabel()
    private let zoomBadge = UILabel()
    var totalPages = 1
    private var observations: [NSKeyValueObservation] = []
    private var hideWorkItem: DispatchWorkItem?
    private var badgeHideWorkItem: DispatchWorkItem?
    private var isDraggingThumb = false

    var zoomKey = "rf_note_zoom"
    private(set) var overviewScale: CGFloat = 1.0
    private var pinchStartOverviewScale: CGFloat = 1.0
    private var isPinchingOverview = false
    private let minOverviewScale: CGFloat = 0.28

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
        pageLabel.backgroundColor = UIColor.black.withAlphaComponent(0.68)
        pageLabel.layer.cornerRadius = 14
        pageLabel.layer.masksToBounds = true
        pageLabel.alpha = 0
        addSubview(pageLabel)

        zoomBadge.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        zoomBadge.textColor = .white
        zoomBadge.textAlignment = .center
        zoomBadge.backgroundColor = UIColor.black.withAlphaComponent(0.72)
        zoomBadge.layer.cornerRadius = 14
        zoomBadge.layer.masksToBounds = true
        zoomBadge.alpha = 0
        addSubview(zoomBadge)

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

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handleOverviewPinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)

        observations = [
            webView.scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                self?.updateThumb(show: true)
            },
            webView.scrollView.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
                self?.updateThumb(show: false)
            },
            webView.scrollView.observe(\.zoomScale, options: [.new]) { [weak self] scrollView, _ in
                guard let self, self.overviewScale >= 0.999 else { return }
                UserDefaults.standard.set(Double(scrollView.zoomScale), forKey: self.zoomKey)
            }
        ]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        webView.frame = bounds
        zoomBadge.frame = CGRect(x: (bounds.width - 110) / 2, y: safeAreaInsets.top + 60, width: 110, height: 28)
        updateThumb(show: false)
    }

    func flashScrollbar() {
        updateThumb(show: true)
    }

    func applyOverviewScale(_ scale: CGFloat, anchorPage: Int? = nil, persist: Bool = true) {
        let clamped = min(1.0, max(minOverviewScale, scale))
        overviewScale = clamped
        webView.scrollView.maximumZoomScale = clamped < 0.999 ? 1.0 : 6.0
        if clamped < 0.999 && webView.scrollView.zoomScale > 1.0 {
            webView.scrollView.setZoomScale(1.0, animated: false)
        }
        let anchorArg = anchorPage.map { "\($0)" } ?? "null"
        let js = String(format: "window.setOverviewScale && window.setOverviewScale(%.4f, %@);", Double(clamped), anchorArg)
        webView.evaluateJavaScript(js) { [weak self] _, _ in
            self?.updateThumb(show: false)
        }
        if persist {
            UserDefaults.standard.set(Double(clamped), forKey: zoomKey)
        }
    }

    private func showZoomBadge(_ text: String) {
        zoomBadge.text = text
        badgeHideWorkItem?.cancel()
        UIView.animate(withDuration: 0.14) { self.zoomBadge.alpha = 1 }
        let work = DispatchWorkItem { [weak self] in
            UIView.animate(withDuration: 0.3) { self?.zoomBadge.alpha = 0 }
        }
        badgeHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: work)
    }

    @objc private func handleOverviewPinch(_ gesture: UIPinchGestureRecognizer) {
        let webZoom = webView.scrollView.zoomScale
        switch gesture.state {
        case .began:
            pinchStartOverviewScale = overviewScale
            isPinchingOverview = overviewScale < 0.999 || (webZoom <= 1.02 && gesture.scale < 1.0)
        case .changed:
            if !isPinchingOverview && webZoom <= 1.02 && gesture.scale < 0.97 {
                isPinchingOverview = true
                pinchStartOverviewScale = 1.0
            }
            guard isPinchingOverview else { return }
            let next = min(1.0, max(minOverviewScale, pinchStartOverviewScale * gesture.scale))
            applyOverviewScale(next, persist: false)
            let pct = Int((next * 100).rounded())
            let cols = next < 0.42 ? "3 cols" : (next < 0.62 ? "2 cols" : "\(pct)%")
            showZoomBadge(next < 0.62 ? "\(pct)% · \(cols)" : "\(pct)%")
        case .ended, .cancelled, .failed:
            guard isPinchingOverview else { return }
            isPinchingOverview = false
            // Snap cleanly back to 100% if close to full width
            if overviewScale > 0.94 {
                applyOverviewScale(1.0, persist: true)
                showZoomBadge("100%")
            } else {
                UserDefaults.standard.set(Double(overviewScale), forKey: zoomKey)
            }
        default:
            break
        }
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
        let topInset = max(8, safeAreaInsets.top + 4)
        let bottomInset = max(8, safeAreaInsets.bottom + 4)
        let trackHeight = max(44, bounds.height - topInset - bottomInset)
        let thumbHeight = max(44, trackHeight * viewport / contentHeight)
        let maxOffset = contentHeight - viewport
        let fraction = min(1, max(0, scrollView.contentOffset.y / maxOffset))
        let thumbY = topInset + fraction * (trackHeight - thumbHeight)
        thumbHitArea.frame = CGRect(x: bounds.width - 30, y: thumbY, width: 30, height: thumbHeight)
        let pillWidth: CGFloat = isDraggingThumb ? 10 : 6
        thumb.frame = CGRect(x: 30 - pillWidth - 3, y: 0, width: pillWidth, height: thumbHeight)
        thumb.layer.cornerRadius = pillWidth / 2
        let page = min(totalPages, max(1, Int(fraction * Double(max(1, totalPages - 1))) + 1))
        pageLabel.text = "Page \(page) of \(totalPages)"
        pageLabel.frame = CGRect(x: bounds.width - 132, y: min(bounds.height - bottomInset - 36, max(topInset, thumbY + thumbHeight / 2 - 14)), width: 92, height: 28)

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
/// Supports extra pinch-to-zoom-out multi-page overview (0.28x–1.0x) and native 1.0x–6.0x zoom-in.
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
        var initialOverviewZoom: CGFloat = 1.0
        var didJumpInitial = false
        weak var webView: WKWebView?
        weak var container: NoteScrollContainerView?

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "page", let n = message.body as? Int {
                DispatchQueue.main.async { self.onPageChange(n) }
            } else if message.name == "tap" {
                DispatchQueue.main.async { self.onTap() }
            } else if message.name == "pickPage", let n = message.body as? Int {
                DispatchQueue.main.async {
                    self.container?.applyOverviewScale(1.0, anchorPage: n, persist: true)
                    self.onPageChange(n)
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if !didJumpInitial {
                didJumpInitial = true
                if initialOverviewZoom < 0.999 {
                    container?.applyOverviewScale(initialOverviewZoom, anchorPage: initialPage, persist: false)
                } else if initialPage > 1 {
                    webView.evaluateJavaScript("window.jumpTo(\(initialPage));", completionHandler: nil)
                }
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            webView.reload()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private func buildHTML() -> String {
        let bgHex = ThemeStore.shared.darkBgHexString
        let cardHex = ThemeStore.shared.darkCardHexString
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
        <meta name="viewport" content="width=device-width,initial-scale=1,minimum-scale=1,maximum-scale=6,user-scalable=yes,viewport-fit=cover">
        <style>
          :root {
            --overview-scale: 1;
            --cols: 1;
          }
          * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
          html, body {
            margin: 0;
            padding: 0;
            background: \(bgHex);
            width: 100%;
            min-height: 100%;
          }
          body {
            padding: env(safe-area-inset-top, 10px) 0 calc(env(safe-area-inset-bottom, 20px) + 64px) 0;
          }
          #sheet {
            width: 100%;
            display: grid;
            grid-template-columns: repeat(var(--cols), minmax(0, 1fr));
            gap: 12px;
            justify-items: center;
            align-items: start;
          }
          body.is-overview #sheet {
            gap: 10px;
            padding: 6px 10px;
          }
          .page {
            position: relative;
            width: calc(100% * var(--overview-scale));
            background: \(cardHex);
            overflow: hidden;
            border-radius: 0px;
            transition: border-radius 120ms ease;
          }
          body.is-grid .page {
            width: 100%;
            border-radius: 10px;
            box-shadow: 0 4px 14px rgba(0,0,0,0.45);
          }
          body.is-overview:not(.is-grid) .page {
            border-radius: 8px;
          }
          .page img {
            position: absolute;
            inset: 0;
            width: 100%;
            height: 100%;
            display: block;
            background: #FFFFFF;
          }
          body.is-overview .page::after {
            content: attr(data-page);
            position: absolute;
            right: 6px;
            bottom: 6px;
            padding: 2px 7px;
            border-radius: 999px;
            background: rgba(7, 8, 15, 0.72);
            color: #FFFFFF;
            font: 600 11px/1.3 -apple-system, BlinkMacSystemFont, sans-serif;
            pointer-events: none;
          }
        </style>
        </head>
        <body>
        <div id="sheet">
        \(divs)
        </div>
        <script>
        const pages = Array.from(document.querySelectorAll('.page'));
        let lastReported = 0;
        let currentOverviewScale = 1;
        let io = null;

        function buildObserver(marginPx) {
          if (io) io.disconnect();
          io = new IntersectionObserver((entries) => {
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
                  img.removeAttribute('src');
                  el.removeChild(img);
                }
              }
            }
          }, { rootMargin: `${marginPx}px 0px ${marginPx}px 0px` });
          pages.forEach(p => io.observe(p));
        }

        buildObserver(1200);

        function currentVisiblePage() {
          const mid = window.innerHeight * 0.4;
          let best = 1;
          let bestDist = Infinity;
          for (const p of pages) {
            const r = p.getBoundingClientRect();
            if (r.top <= mid && r.bottom >= mid) {
              return Number(p.dataset.page);
            }
            const d = Math.abs(r.top - mid);
            if (d < bestDist) {
              bestDist = d;
              best = Number(p.dataset.page);
            }
          }
          return best;
        }

        function reportVisiblePage() {
          const best = currentVisiblePage();
          if (best !== lastReported) {
            lastReported = best;
            window.webkit.messageHandlers.page.postMessage(best);
          }
        }

        let overviewRAF = null;
        let pendingOverview = null;
        window.setOverviewScale = (scale, anchorPage) => {
          pendingOverview = { scale, anchorPage };
          if (overviewRAF) return;
          overviewRAF = requestAnimationFrame(() => {
            overviewRAF = null;
            const { scale: rawScale, anchorPage: reqAnchor } = pendingOverview || {};
            pendingOverview = null;
            const s = Math.max(0.28, Math.min(1.0, Number(rawScale) || 1.0));
            const anchor = reqAnchor || currentVisiblePage();
            const prevCols = currentOverviewScale < 0.42 ? 3 : (currentOverviewScale < 0.62 ? 2 : 1);
            const nextCols = s < 0.42 ? 3 : (s < 0.62 ? 2 : 1);
            currentOverviewScale = s;
            document.documentElement.style.setProperty('--overview-scale', s.toFixed(4));
            document.documentElement.style.setProperty('--cols', String(nextCols));
            document.body.classList.toggle('is-overview', s < 0.99);
            document.body.classList.toggle('is-grid', nextCols > 1);
            if (prevCols !== nextCols) {
              buildObserver(nextCols > 1 ? 900 : 1200);
            }
            if (reqAnchor) {
              const el = pages[Math.max(0, Math.min(pages.length - 1, anchor - 1))];
              if (el) el.scrollIntoView({ behavior: 'auto', block: 'center' });
            }
            reportVisiblePage();
          });
        };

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

        // Single tap: ignore lifts after multi-touch pinch gestures; in overview zoom back in; otherwise toggle chrome.
        let startX = 0, startY = 0, startT = 0, hadMultiTouch = false;
        document.addEventListener('touchstart', (e) => {
          if (e.touches.length > 1) {
            hadMultiTouch = true;
            return;
          }
          if (e.touches.length === 1 && !hadMultiTouch) {
            startX = e.touches[0].clientX;
            startY = e.touches[0].clientY;
            startT = Date.now();
          }
        }, { passive: true });
        document.addEventListener('touchcancel', () => { hadMultiTouch = true; }, { passive: true });
        document.addEventListener('touchend', (e) => {
          const wasMulti = hadMultiTouch;
          if (e.touches.length === 0) hadMultiTouch = false;
          if (wasMulti) return;
          if (e.changedTouches.length === 1 && Date.now() - startT < 260) {
            const dx = Math.abs(e.changedTouches[0].clientX - startX);
            const dy = Math.abs(e.changedTouches[0].clientY - startY);
            if (dx < 10 && dy < 10) {
              if (currentOverviewScale < 0.94) {
                const pageEl = e.target.closest && e.target.closest('.page');
                if (pageEl) {
                  window.webkit.messageHandlers.pickPage.postMessage(Number(pageEl.dataset.page));
                  return;
                }
              }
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
        config.userContentController.add(context.coordinator, name: "pickPage")
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = UIColor(hex: 0x07080F)
        view.scrollView.backgroundColor = view.backgroundColor
        view.navigationDelegate = context.coordinator

        let container = NoteScrollContainerView(webView: view)
        container.totalPages = count
        container.zoomKey = "rf_note_zoom_" + dir.path

        context.coordinator.onPageChange = onPageChange
        context.coordinator.onTap = onTap
        context.coordinator.initialPage = initialPage
        context.coordinator.webView = view
        context.coordinator.container = container

        let savedZoom = UserDefaults.standard.double(forKey: container.zoomKey)
        if savedZoom > 0.25 && savedZoom < 0.999 {
            context.coordinator.initialOverviewZoom = CGFloat(savedZoom)
        } else if savedZoom > 1.0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                view.scrollView.setZoomScale(CGFloat(savedZoom), animated: false)
            }
        }

        let htmlURL = dir.appendingPathComponent("scroll.html")
        try? buildHTML().write(to: htmlURL, atomically: true, encoding: .utf8)
        view.loadFileURL(htmlURL, allowingReadAccessTo: dir)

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
        container.webView.configuration.userContentController.removeScriptMessageHandler(forName: "pickPage")
    }
}