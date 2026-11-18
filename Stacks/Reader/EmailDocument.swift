import Foundation

/// Prepares untrusted email HTML for display.
///
/// Security comes from a Content-Security-Policy injected into the document (no scripts, frames,
/// forms, or remote loads unless allowed) plus JavaScript disabled and navigation blocked in
/// `EmailWebView`.
///
/// Dark mode: emails that declare dark support render with `color-scheme: light dark`.
/// Light-only emails render on a light "paper" background, or, with smart dark on, get recolored
/// in Dark Mode: lightness is inverted and hue rotated back so colors keep their hue, then images
/// are flipped back so photos and logos look normal. This approximates WebKit's Adaptive Dark Mode
/// (Safari 27.3), which can replace it once it's in macOS.
nonisolated enum EmailDocument {
    enum Appearance {
        case adaptive
        case paper
    }

    /// What the reader needs to know about an email before drawing it.
    struct Facts: Sendable {
        let appearance: Appearance
        /// True if the email references remote images, stylesheets, or fonts (trackers, mostly).
        let hasRemoteContent: Bool
    }

    private final class CachedFacts: Sendable {
        let facts: Facts
        init(_ facts: Facts) { self.facts = facts }
    }

    nonisolated(unsafe) private static let factsCache: NSCache<NSString, CachedFacts> = {
        let cache = NSCache<NSString, CachedFacts>()
        cache.countLimit = 500
        return cache
    }()

    /// Scans the email once and remembers the answer. The reader asks on every redraw, and
    /// scanning a long newsletter each time is what made switching emails lag. `key` is the
    /// email's ID; always pass the email's own HTML, not a copy with images inlined.
    static func facts(for html: String, key: String) -> Facts {
        if let cached = factsCache.object(forKey: key as NSString) { return cached.facts }
        let facts = Facts(appearance: appearance(of: html), hasRemoteContent: hasRemoteContent(html))
        factsCache.setObject(CachedFacts(facts), forKey: key as NSString)
        return facts
    }

    // NSRegularExpression, not Swift Regex: it's many times faster on documents this size.
    private static let darkSupport = try! NSRegularExpression(pattern: #"prefers-color-scheme:\s?dark|color-scheme[^;>]*dark"#, options: .caseInsensitive)
    private static let remoteContent = try! NSRegularExpression(
        pattern: #"(src|background)\s*=\s*["']?\s*(https?:)?//|url\(\s*["']?\s*(https?:)?//|<link[^>]+href\s*=\s*["']?\s*(https?:)?//"#,
        options: .caseInsensitive
    )

    private static func found(_ regex: NSRegularExpression, in html: String) -> Bool {
        regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)) != nil
    }

    static func appearance(of html: String) -> Appearance {
        found(darkSupport, in: html) ? .adaptive : .paper
    }

    static func hasRemoteContent(_ html: String) -> Bool {
        found(remoteContent, in: html)
    }

    /// `appearance` comes from `facts(for:key:)`, so the (possibly image-filled) document isn't
    /// scanned again here.
    static func render(_ html: String, appearance: Appearance, allowRemoteContent: Bool, smartDark: Bool) -> String {
        let remote = allowRemoteContent ? " https: http:" : ""
        let csp = [
            "default-src 'none'",
            "img-src data: cid:\(remote)",
            "style-src 'unsafe-inline'\(remote)",
            "font-src data:\(remote)",
            "form-action 'none'",
            "frame-src 'none'",
            "base-uri 'none'",
        ].joined(separator: "; ")

        // Blocked remote images otherwise render as an empty frame or their alt text in a box.
        // Hide them but keep their space so the layout doesn't collapse.
        let blockedImageStyle = allowRemoteContent ? "" : """
          img[src^="http:"], img[src^="https:"], img[src^="//"] { visibility: hidden !important; }
        """

        let scheme = appearance == .adaptive ? "light dark" : "light only"
        var paperStyle = appearance == .paper ? "html { background: #ffffff; color: #1d1d1f; }" : ""
        if appearance == .paper && smartDark {
            paperStyle += """

              @media (prefers-color-scheme: dark) {
                html { filter: invert(1) hue-rotate(180deg) contrast(0.88); }
                img, video, picture, canvas, [background], [style*="background-image"] {
                  filter: invert(1) hue-rotate(180deg);
                }
              }
            """
        }

        let head = """
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="color-scheme" content="\(scheme)">
        <style>
          :root { color-scheme: \(scheme); }
          \(paperStyle)
          \(blockedImageStyle)
          html { -webkit-text-size-adjust: 100%; }
          body { margin: 16px; font-family: -apple-system, system-ui, sans-serif; overflow-wrap: anywhere; }
          img { max-width: 100%; height: auto; }
          pre { white-space: pre-wrap; }
        </style>
        """

        return insert(head, into: html)
    }

    /// Put our tags inside the email's <head> when it has one; otherwise before its content,
    /// keeping any <!DOCTYPE> first so the email's layout mode doesn't change.
    private static func insert(_ head: String, into html: String) -> String {
        // These tags are at the very top when present. Looking only there keeps an email without
        // them (and megabytes of inlined images) from being scanned end to end three times.
        let top = html.prefix(8192)
        if let match = top.firstMatch(of: #/(?i)<head\b[^>]*>/#) {
            var result = html
            result.insert(contentsOf: head, at: match.range.upperBound)
            return result
        }
        if let match = top.firstMatch(of: #/(?i)<html\b[^>]*>/#) {
            var result = html
            result.insert(contentsOf: "<head>\(head)</head>", at: match.range.upperBound)
            return result
        }
        if let match = top.firstMatch(of: #/(?i)^\s*<!doctype[^>]*>/#) {
            var result = html
            result.insert(contentsOf: head, at: match.range.upperBound)
            return result
        }
        return head + html
    }
}
