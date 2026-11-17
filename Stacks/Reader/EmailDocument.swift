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

    static func appearance(of html: String) -> Appearance {
        let lower = html.lowercased()
        if lower.contains("prefers-color-scheme: dark") || lower.contains("prefers-color-scheme:dark") {
            return .adaptive
        }
        if lower.firstMatch(of: #/color-scheme[^;>]*dark/#) != nil {
            return .adaptive
        }
        return .paper
    }

    /// True if the email references remote images, stylesheets, or fonts (trackers, mostly).
    static func hasRemoteContent(_ html: String) -> Bool {
        html.firstMatch(of: #/(?i)(src|background)\s*=\s*["']?\s*(https?:)?\/\/|url\(\s*["']?\s*(https?:)?\/\//#) != nil
            || html.firstMatch(of: #/(?i)<link[^>]+href\s*=\s*["']?\s*(https?:)?\/\//#) != nil
    }

    static func render(_ html: String, allowRemoteContent: Bool, smartDark: Bool) -> String {
        let appearance = appearance(of: html)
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
        if let match = html.firstMatch(of: #/(?i)<head\b[^>]*>/#) {
            var result = html
            result.insert(contentsOf: head, at: match.range.upperBound)
            return result
        }
        if let match = html.firstMatch(of: #/(?i)<html\b[^>]*>/#) {
            var result = html
            result.insert(contentsOf: "<head>\(head)</head>", at: match.range.upperBound)
            return result
        }
        if let match = html.firstMatch(of: #/(?i)^\s*<!doctype[^>]*>/#) {
            var result = html
            result.insert(contentsOf: head, at: match.range.upperBound)
            return result
        }
        return head + html
    }
}
