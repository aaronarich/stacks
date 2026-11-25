import SwiftUI
import WebKit

/// Renders email HTML with JavaScript off, an in-memory data store (nothing is written to disk,
/// and with all loading blocked no cookie can be set), and every navigation blocked. Tapped
/// links open in the default browser.
struct EmailWebView {
    let html: String
    /// From `EmailDocument.facts`, worked out once per email.
    let appearance: EmailDocument.Appearance
    let allowRemoteContent: Bool
    var smartDark = false
    var zoom = 1.0
    /// When set, the view reports how tall the email is so it can be laid out at full height
    /// inside a scrolling list of messages, and leaves scrolling to that list.
    var contentHeight: Binding<CGFloat>? = nil
    @Environment(\.openURL) private var openURL

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// One in-memory store for every email view. A new store per view made WebKit start its
    /// helper processes from cold each time an email was opened, which was most of the wait.
    private static let dataStore = WKWebsiteDataStore.nonPersistent()
    private static var warmView: WKWebView?

    private static func makeConfiguration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = dataStore
        return configuration
    }

    /// Starts WebKit's processes before the first email is opened. Call once, early.
    static func warmUp() {
        guard warmView == nil else { return }
        let view = WKWebView(frame: .zero, configuration: makeConfiguration())
        view.loadHTMLString("<html><body></body></html>", baseURL: nil)
        warmView = view
    }

    /// Drops the idle warm-up view (when backgrounding on iOS or once a real email view exists)
    /// so WebKit doesn't hold an extra blank page in memory.
    static func releaseWarmView() {
        warmView = nil
    }

    private func makeWebView(_ coordinator: Coordinator) -> WKWebView {
        // The real view now shares `dataStore` and keeps WebKit warm; no need to retain the stub.
        Self.warmView = nil
        let configuration = Self.makeConfiguration()
        let webView = FittingWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.onWidthChange = { [weak coordinator] in
            coordinator?.handleWidthChange()
        }
        coordinator.webView = webView
        #if os(iOS)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        coordinator.observeScrollContentSize(of: webView)
        #endif
        return webView
    }

    private func update(_ webView: WKWebView, _ coordinator: Coordinator) {
        coordinator.openURL = openURL
        coordinator.zoom = zoom
        coordinator.onHeight = contentHeight.map { binding in
            { height in
                if abs(binding.wrappedValue - height) > 1 {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        binding.wrappedValue = height
                    }
                }
            }
        }
        (webView as? FittingWebView)?.passesScrollToParent = contentHeight != nil
        #if os(iOS)
        webView.scrollView.isScrollEnabled = contentHeight == nil
        webView.scrollView.bounces = contentHeight == nil
        #endif
        if webView.pageZoom != zoom {
            webView.pageZoom = zoom
            coordinator.measure()
        }
        // Only build and load the document when something that affects it changed; this runs on
        // every SwiftUI update.
        let source = Coordinator.Source(html: html, adaptive: appearance == .adaptive, allowRemoteContent: allowRemoteContent, smartDark: smartDark)
        guard source != coordinator.loaded else { return }
        coordinator.loaded = source
        coordinator.cancelPendingMeasurements()
        webView.loadHTMLString(
            EmailDocument.render(html, appearance: appearance, allowRemoteContent: allowRemoteContent, smartDark: smartDark),
            baseURL: nil
        )
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        struct Source: Equatable {
            let html: String
            let adaptive: Bool
            let allowRemoteContent: Bool
            let smartDark: Bool
        }

        var loaded: Source?
        var openURL: OpenURLAction?
        var onHeight: ((CGFloat) -> Void)?
        var zoom = 1.0
        weak var webView: WKWebView?
        private var remeasureTask: Task<Void, Never>?
        private var widthMeasureTask: Task<Void, Never>?
        #if os(iOS)
        private var contentSizeObservation: NSKeyValueObservation?
        private var scrollMeasureTask: Task<Void, Never>?
        private var lastObservedScrollHeight: CGFloat = 0

        func observeScrollContentSize(of webView: WKWebView) {
            contentSizeObservation = webView.scrollView.observe(\.contentSize, options: [.new]) { [weak self] _, change in
                guard let newHeight = change.newValue?.height, newHeight > 0 else { return }
                Task { @MainActor [weak self] in
                    guard let self, abs(newHeight - self.lastObservedScrollHeight) > 2 else { return }
                    self.lastObservedScrollHeight = newHeight
                    self.scrollMeasureTask?.cancel()
                    self.scrollMeasureTask = Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(60))
                        guard !Task.isCancelled else { return }
                        self?.measure()
                    }
                }
            }
        }
        #endif

        func handleWidthChange() {
            measure()
            widthMeasureTask?.cancel()
            widthMeasureTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                self?.measure()
            }
        }

        func cancelPendingMeasurements() {
            remeasureTask?.cancel()
            remeasureTask = nil
            widthMeasureTask?.cancel()
            widthMeasureTask = nil
            #if os(iOS)
            scrollMeasureTask?.cancel()
            scrollMeasureTask = nil
            lastObservedScrollHeight = 0
            #endif
        }

        /// Asks the page how tall its content is. Runs in the app's own script world; the
        /// email's JavaScript stays off. Collapses `html`/`body` height while measuring and avoids
        /// `documentElement.scrollHeight` so the result never depends on the web view's current
        /// height (which otherwise feeds back into `observeScrollContentSize` and grows forever).
        func measure() {
            guard onHeight != nil, let webView, webView.bounds.width > 1 else { return }
            let script = """
            (function () {
              var html = document.documentElement;
              var body = document.body;
              if (!html || !body) { return 0; }
              var prevHtmlH = html.style.getPropertyValue('height');
              var prevHtmlHP = html.style.getPropertyPriority('height');
              var prevHtmlMinH = html.style.getPropertyValue('min-height');
              var prevHtmlMinHP = html.style.getPropertyPriority('min-height');
              var prevBodyH = body.style.getPropertyValue('height');
              var prevBodyHP = body.style.getPropertyPriority('height');
              var prevBodyMinH = body.style.getPropertyValue('min-height');
              var prevBodyMinHP = body.style.getPropertyPriority('min-height');
              html.style.setProperty('height', 'auto', 'important');
              html.style.setProperty('min-height', '0', 'important');
              body.style.setProperty('height', 'auto', 'important');
              body.style.setProperty('min-height', '0', 'important');
              var margin = parseFloat(getComputedStyle(body).marginBottom) || 0;
              var bodyRect = body.getBoundingClientRect();
              var maxBottom = bodyRect.bottom + window.scrollY;
              var children = body.children;
              for (var i = 0; i < children.length; i++) {
                var r = children[i].getBoundingClientRect();
                if (r.height > 0 && r.width > 0) {
                  var b = r.bottom + window.scrollY;
                  if (b > maxBottom) { maxBottom = b; }
                }
              }
              var result = maxBottom + margin;
              if (document.compatMode !== 'BackCompat') {
                var bodyScroll = body.scrollHeight + (bodyRect.top + window.scrollY) + margin;
                if (bodyScroll > result) { result = bodyScroll; }
              }
              if (prevHtmlH) { html.style.setProperty('height', prevHtmlH, prevHtmlHP); } else { html.style.removeProperty('height'); }
              if (prevHtmlMinH) { html.style.setProperty('min-height', prevHtmlMinH, prevHtmlMinHP); } else { html.style.removeProperty('min-height'); }
              if (prevBodyH) { body.style.setProperty('height', prevBodyH, prevBodyHP); } else { body.style.removeProperty('height'); }
              if (prevBodyMinH) { body.style.setProperty('min-height', prevBodyMinH, prevBodyMinHP); } else { body.style.removeProperty('min-height'); }
              return Math.ceil(result);
            })()
            """
            webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self, weak webView] result in
                guard let self, let webView, case .success(let value) = result,
                      let height = (value as? NSNumber)?.doubleValue, height > 0 else { return }
                #if os(iOS)
                // Fixed-width newsletters (e.g. 600px) shrink-to-fit on iPhone via scrollView.zoomScale;
                // convert CSS pixels into the scaled view height so no blank tail is left underneath.
                let scale = webView.scrollView.zoomScale > 0 ? webView.scrollView.zoomScale : 1
                self.onHeight?(height * self.zoom * scale)
                #else
                self.onHeight?(height * self.zoom)
                #endif
            }
        }

        /// Waits in our isolated script world for all inlined images to finish decoding, then
        /// re-measures so tall image-heavy newsletters never stay clipped at their pre-decode height.
        private func measureAfterImagesDecode() {
            guard onHeight != nil, let webView else { return }
            let asyncScript = """
            var imgs = Array.from(document.images || []);
            if (imgs.length > 0) {
              await Promise.all(imgs.map(function (img) {
                if (img.complete) {
                  return img.decode ? img.decode().catch(function () {}) : Promise.resolve();
                }
                return new Promise(function (resolve) {
                  var done = function () { resolve(); };
                  img.addEventListener('load', done, { once: true });
                  img.addEventListener('error', done, { once: true });
                  setTimeout(done, 2500);
                });
              }));
            }
            return true;
            """
            webView.callAsyncJavaScript(asyncScript, arguments: [:], in: nil, in: .defaultClient) { [weak self] _ in
                self?.measure()
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            measure()
            measureAfterImagesDecode()
            // One short safety re-check for late CSS/font layout; image decode callbacks and
            // scrollView.contentSize KVO catch any further size shifts without multi-second polling.
            remeasureTask?.cancel()
            remeasureTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                self?.measure()
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            // Our own loadHTMLString() is the only navigation allowed.
            if action.navigationType == .other, action.targetFrame?.isMainFrame == true,
               action.request.url.map({ $0.scheme == "about" }) ?? true {
                return .allow
            }
            // Links (including target=_blank) open outside the app. Everything else (meta refresh,
            // form submits, frames) is dropped.
            if action.navigationType == .linkActivated, let url = action.request.url,
               let scheme = url.scheme?.lowercased(), ["http", "https", "mailto", "tel"].contains(scheme) {
                // With a privacy proxy, tracking redirects are unwrapped first so the browser goes
                // straight to the destination.
                let openURL = openURL
                Task { openURL?(await PrivacyProxy.resolve(url)) }
            }
            return .cancel
        }
    }
}

/// A web view that can hand scrolling to the list it sits in, and says when its width changes
/// (the email reflows, so its height needs measuring again).
final class FittingWebView: WKWebView {
    var passesScrollToParent = false
    var onWidthChange: (() -> Void)?
    private var lastWidth: CGFloat = 0

    private func noteWidth() {
        guard abs(bounds.width - lastWidth) > 0.5 else { return }
        lastWidth = bounds.width
        onWidthChange?()
    }

    #if os(macOS)
    override func scrollWheel(with event: NSEvent) {
        if passesScrollToParent {
            nextResponder?.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func layout() {
        super.layout()
        noteWidth()
    }
    #else
    override func layoutSubviews() {
        super.layoutSubviews()
        noteWidth()
    }
    #endif
}

#if os(macOS)
extension EmailWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(context.coordinator) }
    func updateNSView(_ webView: WKWebView, context: Context) { update(webView, context.coordinator) }
}
#else
extension EmailWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context.coordinator) }
    func updateUIView(_ webView: WKWebView, context: Context) { update(webView, context.coordinator) }
}
#endif
