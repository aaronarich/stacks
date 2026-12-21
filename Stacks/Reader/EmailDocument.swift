import Foundation

/// Prepares untrusted email HTML for display.
///
/// Security comes from a Content-Security-Policy injected into the document (no scripts, frames,
/// forms, or remote loads unless allowed) plus JavaScript disabled and navigation blocked in
/// `EmailWebView`.
///
/// Dark mode: emails that declare dark support—or already paint a dark page canvas—render with
/// `color-scheme: light dark` untouched. Light-only emails render on a light "paper" background,
/// or, with smart dark on, get recolored in Dark Mode: lightness is inverted and hue rotated back
/// so colors keep their hue, then media elements are flipped back so photos and logos look normal.
/// Safari 27.3's Adaptive Dark Mode is browser-only (no public `WKWebView`/`WebPage` API yet),
/// so Stacks keeps this until WebKit exposes it.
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
    private static let darkSupport = try! NSRegularExpression(
        pattern: #"prefers-color-scheme\s*:\s*dark|color-scheme[^;>}\r\n]*dark"#,
        options: .caseInsensitive
    )
    private static let remoteContent = try! NSRegularExpression(
        pattern: #"(src|background)\s*=\s*["']?\s*(https?:)?//|url\(\s*["']?\s*(https?:)?//|<link[^>]+href\s*=\s*["']?\s*(https?:)?//"#,
        options: .caseInsensitive
    )
    private static let bodyTag = try! NSRegularExpression(pattern: #"<body\b([^>]*)>"#, options: .caseInsensitive)
    private static let htmlTag = try! NSRegularExpression(pattern: #"<html\b([^>]*)>"#, options: .caseInsensitive)
    private static let styleBlock = try! NSRegularExpression(pattern: #"<style\b[^>]*>([\s\S]*?)</style>"#, options: .caseInsensitive)
    private static let cssComments = try! NSRegularExpression(pattern: #"/\*[\s\S]*?\*/"#)
    private static let cssAtMedia = try! NSRegularExpression(pattern: #"@media\b[^{]*\{(?:[^{}]|\{[^{}]*\})*\}"#, options: .caseInsensitive)
    private static let cssRule = try! NSRegularExpression(pattern: #"([^{}@]+)\{([^{}]*)\}"#)
    private static let styleAttr = try! NSRegularExpression(pattern: #"(?<![a-z0-9-])style\s*=\s*(?:"([^"]*)"|'([^']*)')"#, options: .caseInsensitive)
    private static let bgcolorAttr = try! NSRegularExpression(pattern: #"(?<![a-z0-9-])bgcolor\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#, options: .caseInsensitive)
    private static let backgroundColorDecl = try! NSRegularExpression(pattern: #"(?<![a-z0-9-])background-color\s*:\s*([^;!}]+)"#, options: .caseInsensitive)
    private static let backgroundDecl = try! NSRegularExpression(pattern: #"(?<![a-z0-9-])background\s*:\s*([^;!}]+)"#, options: .caseInsensitive)
    private static let cssUrlOrGradient = try! NSRegularExpression(pattern: #"(?:url|[a-z-]*gradient)\s*\([^)]*\)"#, options: .caseInsensitive)

    private static func found(_ regex: NSRegularExpression, in html: String) -> Bool {
        regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)) != nil
    }

    static func appearance(of html: String) -> Appearance {
        (found(darkSupport, in: html) || hasDarkCanvas(html)) ? .adaptive : .paper
    }

    /// Detects emails that already paint a dark page background without declaring
    /// `prefers-color-scheme: dark` or `color-scheme: dark`, so smart dark mode won't invert them
    /// back into blinding white. Checks CSS cascade order on `<body>` and `<html>` only (never
    /// inner banners or footers) within the top 64 KB of the document.
    static func hasDarkCanvas(_ html: String) -> Bool {
        let headSlice = String(html.prefix(65_536))
        let bodyAttrs = firstCapture(bodyTag, in: headSlice)
        let htmlAttrs = firstCapture(htmlTag, in: headSlice)

        // 1. Inline style on <body>
        if let bodyAttrs, let style = firstNonEmptyCapture(styleAttr, in: bodyAttrs),
           let dark = darkBackgroundFromDeclarations(style) {
            return dark
        }

        // 2. Top-level <style> rules targeting body (ignoring @media blocks)
        let styles = topLevelStyles(in: headSlice)
        if let dark = darkBackgroundFromRules(styles, matching: "body") {
            return dark
        }

        // 3. HTML bgcolor attribute on <body>
        if let bodyAttrs, let bg = firstNonEmptyCapture(bgcolorAttr, in: bodyAttrs),
           let dark = isDarkColor(bg, allowBareHex: true) {
            return dark
        }

        // 4. Inline style on <html>
        if let htmlAttrs, let style = firstNonEmptyCapture(styleAttr, in: htmlAttrs),
           let dark = darkBackgroundFromDeclarations(style) {
            return dark
        }

        // 5. Top-level <style> rules targeting html
        if let dark = darkBackgroundFromRules(styles, matching: "html") {
            return dark
        }

        // 6. HTML bgcolor attribute on <html>
        if let htmlAttrs, let bg = firstNonEmptyCapture(bgcolorAttr, in: htmlAttrs),
           let dark = isDarkColor(bg, allowBareHex: true) {
            return dark
        }

        return false
    }

    private static func firstCapture(_ regex: NSRegularExpression, in text: String) -> String? {
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1, match.range(at: 1).location != NSNotFound else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    private static func firstNonEmptyCapture(_ regex: NSRegularExpression, in text: String) -> String? {
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        for i in 1..<match.numberOfRanges {
            let range = match.range(at: i)
            if range.location != NSNotFound {
                return ns.substring(with: range)
            }
        }
        return nil
    }

    private static func topLevelStyles(in html: String) -> String {
        let ns = html as NSString
        let matches = styleBlock.matches(in: html, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return "" }
        var combined = ""
        for match in matches where match.numberOfRanges > 1 && match.range(at: 1).location != NSNotFound {
            combined.append(ns.substring(with: match.range(at: 1)))
            combined.append("\n")
        }
        let noComments = cssComments.stringByReplacingMatches(
            in: combined, range: NSRange(combined.startIndex..., in: combined), withTemplate: ""
        )
        return cssAtMedia.stringByReplacingMatches(
            in: noComments, range: NSRange(noComments.startIndex..., in: noComments), withTemplate: ""
        )
    }

    private static func darkBackgroundFromRules(_ css: String, matching tag: String) -> Bool? {
        guard !css.isEmpty else { return nil }
        let ns = css as NSString
        var result: Bool?
        for match in cssRule.matches(in: css, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges > 2 else { continue }
            let selectorList = ns.substring(with: match.range(at: 1))
            let targetsTag = selectorList.split(separator: ",").contains { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return trimmed == tag || (tag == "html" && trimmed == ":root")
            }
            guard targetsTag else { continue }
            let decls = ns.substring(with: match.range(at: 2))
            if let dark = darkBackgroundFromDeclarations(decls) {
                result = dark
            }
        }
        return result
    }

    private static func darkBackgroundFromDeclarations(_ decls: String) -> Bool? {
        // Walk declarations in source order so later overrides win, matching CSS cascade.
        let ns = decls as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        var candidates: [(location: Int, value: String, isShorthand: Bool)] = []
        for match in backgroundColorDecl.matches(in: decls, range: fullRange) where match.numberOfRanges > 1 {
            candidates.append((match.range.location, ns.substring(with: match.range(at: 1)), false))
        }
        for match in backgroundDecl.matches(in: decls, range: fullRange) where match.numberOfRanges > 1 {
            candidates.append((match.range.location, ns.substring(with: match.range(at: 1)), true))
        }
        candidates.sort { $0.location < $1.location }

        var result: Bool?
        for candidate in candidates {
            if candidate.isShorthand {
                let stripped = cssUrlOrGradient.stringByReplacingMatches(
                    in: candidate.value,
                    range: NSRange(candidate.value.startIndex..., in: candidate.value),
                    withTemplate: " "
                )
                if let dark = darkColorInShorthand(stripped) {
                    result = dark
                }
            } else if let dark = isDarkColor(candidate.value, allowBareHex: false) {
                result = dark
            }
        }
        return result
    }

    private static func darkColorInShorthand(_ value: String) -> Bool? {
        // Pull functional colors like rgb(...) / hsl(...) first so inner spaces don't split them.
        if let range = value.range(of: #"(?i)(?:rgba?|hsla?)\([^)]*\)"#, options: .regularExpression) {
            if let dark = isDarkColor(String(value[range]), allowBareHex: false) {
                return dark
            }
        }
        for token in value.split(whereSeparator: \.isWhitespace) {
            if let dark = isDarkColor(String(token), allowBareHex: false) {
                return dark
            }
        }
        return nil
    }

    /// Returns `true` if `raw` parses as an opaque dark CSS color (relative luminance < 0.12),
    /// `false` if it's an opaque light/mid color, or `nil` if transparent/unrecognized.
    static func isDarkColor(_ raw: String, allowBareHex: Bool = false) -> Bool? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else { return nil }

        // Named colors that commonly appear on email canvases
        switch s {
        case "transparent", "inherit", "initial", "unset", "none", "currentcolor":
            return nil
        case "black", "navy", "darkblue", "mediumblue", "darkgreen", "darkred", "maroon",
             "indigo", "midnightblue", "darkslategray", "darkslategrey", "dimgray", "dimgrey",
             "purple", "saddlebrown", "darkolivegreen", "darkmagenta", "darkviolet", "darkslateblue":
            return true
        case "white", "snow", "ivory", "whitesmoke", "ghostwhite", "aliceblue", "linen", "beige",
             "lightgray", "lightgrey", "silver", "gray", "grey", "gainsboro", "seashell",
             "oldlace", "floralwhite", "cornsilk", "antiquewhite", "lavender", "azure", "mintcream":
            return false
        default:
            break
        }

        // Hex: #RGB, #RGBA, #RRGGBB, #RRGGBBAA (or bare 6-digit hex in HTML bgcolor)
        if s.hasPrefix("#") || (allowBareHex && (s.count == 3 || s.count == 6)) {
            let hex = s.hasPrefix("#") ? String(s.dropFirst()) : s
            guard hex.allSatisfy(\.isHexDigit) else { return nil }
            let r, g, b, a: Double
            switch hex.count {
            case 3, 4:
                let chars = Array(hex)
                guard let rv = Int(String(repeating: chars[0], count: 2), radix: 16),
                      let gv = Int(String(repeating: chars[1], count: 2), radix: 16),
                      let bv = Int(String(repeating: chars[2], count: 2), radix: 16) else { return nil }
                r = Double(rv) / 255; g = Double(gv) / 255; b = Double(bv) / 255
                if hex.count == 4, let av = Int(String(repeating: chars[3], count: 2), radix: 16) {
                    a = Double(av) / 255
                } else {
                    a = 1
                }
            case 6, 8:
                let idx0 = hex.startIndex
                let idx2 = hex.index(idx0, offsetBy: 2)
                let idx4 = hex.index(idx2, offsetBy: 2)
                let idx6 = hex.index(idx4, offsetBy: 2)
                guard let rv = Int(hex[idx0..<idx2], radix: 16),
                      let gv = Int(hex[idx2..<idx4], radix: 16),
                      let bv = Int(hex[idx4..<idx6], radix: 16) else { return nil }
                r = Double(rv) / 255; g = Double(gv) / 255; b = Double(bv) / 255
                if hex.count == 8, let av = Int(hex[idx6...], radix: 16) {
                    a = Double(av) / 255
                } else {
                    a = 1
                }
            default:
                return nil
            }
            guard a >= 0.5 else { return nil }
            return relativeLuminance(r: r, g: g, b: b) < 0.12
        }

        // rgb(...) / rgba(...)
        if (s.hasPrefix("rgb(") || s.hasPrefix("rgba(")), s.hasSuffix(")") {
            let inner = s.dropFirst(s.hasPrefix("rgba(") ? 5 : 4).dropLast()
            let parts = inner.replacingOccurrences(of: "/", with: " ")
                .replacingOccurrences(of: ",", with: " ")
                .split(whereSeparator: \.isWhitespace)
            guard parts.count >= 3 else { return nil }
            func channel(_ tok: Substring) -> Double? {
                if tok.hasSuffix("%"), let v = Double(tok.dropLast()) { return min(max(v / 100, 0), 1) }
                if let v = Double(tok) { return min(max(v / 255, 0), 1) }
                return nil
            }
            guard let r = channel(parts[0]), let g = channel(parts[1]), let b = channel(parts[2]) else { return nil }
            if parts.count >= 4 {
                let aTok = parts[3]
                let a: Double? = aTok.hasSuffix("%") ? Double(aTok.dropLast()).map { $0 / 100 } : Double(aTok)
                if let a, a < 0.5 { return nil }
            }
            return relativeLuminance(r: r, g: g, b: b) < 0.12
        }

        // hsl(...) / hsla(...)
        if (s.hasPrefix("hsl(") || s.hasPrefix("hsla(")), s.hasSuffix(")") {
            let inner = s.dropFirst(s.hasPrefix("hsla(") ? 5 : 4).dropLast()
            let parts = inner.replacingOccurrences(of: "/", with: " ")
                .replacingOccurrences(of: ",", with: " ")
                .split(whereSeparator: \.isWhitespace)
            guard parts.count >= 3, parts[2].hasSuffix("%"), let l = Double(parts[2].dropLast()) else { return nil }
            if parts.count >= 4 {
                let aTok = parts[3]
                let a: Double? = aTok.hasSuffix("%") ? Double(aTok.dropLast()).map { $0 / 100 } : Double(aTok)
                if let a, a < 0.5 { return nil }
            }
            return l < 35
        }

        return nil
    }

    private static func relativeLuminance(r: Double, g: Double, b: Double) -> Double {
        func linear(_ c: Double) -> Double {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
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
            // Only un-invert actual image-backed containers (not `background-image: none` or CSS
            // gradients), and reset `filter: none` on nested media so `<picture><img>` or images
            // inside background-image table cells don't get inverted a third time into negatives.
            let imageContainers = """
            [background]:not([background=""]):not(html):not(body), \
            [style*="background-image" i][style*="url(" i]:not(html):not(body), \
            [style*="background:" i][style*="url(" i]:not(html):not(body)
            """
            paperStyle += """

              @media (prefers-color-scheme: dark) {
                html { filter: invert(1) hue-rotate(180deg) contrast(0.88); }
                img, video, picture, canvas, \(imageContainers) {
                  filter: invert(1) hue-rotate(180deg);
                }
                :is(picture, \(imageContainers)) :is(img, video, picture, canvas, \(imageContainers)) {
                  filter: none;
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
