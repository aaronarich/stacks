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

    private func makeWebView(_ coordinator: Coordinator) -> WKWebView {
        let configuration = Self.makeConfiguration()
        let webView = FittingWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.onWidthChange = { [weak coordinator] in coordinator?.measure() }
        coordinator.webView = webView
        #if os(iOS)
        webView.isOpaque = false
        webView.backgroundColor = .clear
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

        /// Asks the page how tall its content is. Runs in the app's own script world; the
        /// email's JavaScript stays off.
        func measure() {
            guard onHeight != nil, let webView else { return }
            let script = """
            (function () {
              var body = document.body;
              if (!body) { return 0; }
              var margin = parseFloat(getComputedStyle(body).marginBottom) || 0;
              var rectHeight = body.getBoundingClientRect().bottom + window.scrollY + margin;
              var scrollHeight = Math.max(body.scrollHeight || 0, document.documentElement ? document.documentElement.scrollHeight : 0);
              return Math.ceil(Math.max(rectHeight, scrollHeight)) + 8;
            })()
            """
            webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] result in
                guard let self, case .success(let value) = result,
                      let height = (value as? NSNumber)?.doubleValue, height > 0 else { return }
                self.onHeight?(height * self.zoom)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            measure()
            // Once more after late layout (fonts, inlined images settling).
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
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
