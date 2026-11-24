import Foundation
import ImageIO

/// Loads an email's remote images without letting the email reach the network.
///
/// Stacks downloads each image itself (no cookies, no cache, no referrer, a generic Mail-style
/// User-Agent), skips likely tracking pixels before requesting them, and inlines the results as
/// `data:` URIs. The web view's Content-Security-Policy stays fully locked down.
///
/// With a privacy proxy set up (`PrivacyProxy`), every image is fetched by the proxy, so the
/// sender's server sees Cloudflare, not you. Without one, it still sees your IP address and the
/// time you loaded the images.
///
/// The loading functions are `@concurrent` on purpose. This project builds with approachable
/// concurrency, where a plain `async` function runs on its caller's actor, and the caller is a
/// view: scanning the HTML, decoding and base64-encoding every image on the main thread froze
/// scrolling until the last image was in.
nonisolated enum PrivateImageLoader {
    struct Outcome: Sendable, Hashable, Codable {
        var html: String
        var loaded = 0
        var trackersSkipped = 0
        var failed = 0
        var viaProxy = false
    }

    /// Finished loads, so going back to an email doesn't download its images again.
    private final class CachedOutcome: Sendable {
        let outcome: Outcome
        init(_ outcome: Outcome) { self.outcome = outcome }
    }

    nonisolated(unsafe) private static let cache: NSCache<NSString, CachedOutcome> = {
        let cache = NSCache<NSString, CachedOutcome>()
        cache.countLimit = 60
        return cache
    }()

    /// An email whose images were loaded earlier in this run, available without waiting.
    static func remembered(key: String) -> Outcome? {
        cache.object(forKey: key as NSString)?.outcome
    }

    /// `key` identifies the email. Finished loads are kept in memory and on disk (in Caches), so
    /// an email's images are downloaded once, not every time it's opened or the app restarts.
    @concurrent
    static func load(_ html: String, key: String) async -> Outcome {
        if let cached = cache.object(forKey: key as NSString) { return cached.outcome }
        let file = diskFile(for: key)
        let saved = await Task.detached(priority: .userInitiated) { () -> Outcome? in
            guard let data = try? Data(contentsOf: file) else { return nil }
            return try? JSONDecoder().decode(Outcome.self, from: data)
        }.value
        if let saved {
            cache.setObject(CachedOutcome(saved), forKey: key as NSString)
            return saved
        }

        let outcome = await load(html)
        guard !Task.isCancelled else { return outcome }
        cache.setObject(CachedOutcome(outcome), forKey: key as NSString)
        // Only complete loads are kept, so a failed image gets another try next time.
        if outcome.failed == 0, outcome.html.utf8.count < maxSavedBytes {
            Task.detached(priority: .utility) {
                guard let data = try? JSONEncoder().encode(outcome) else { return }
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: file, options: .atomic)
            }
        }
        return outcome
    }

    private static let maxSavedBytes = 12_000_000

    private static func diskFile(for key: String) -> URL {
        let safe = String(key.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        return URL.cachesDirectory.appending(path: "Stacks/images/\(safe).json")
    }

    private static let maxImages = 80
    private static let maxBytes = 5_000_000
    private static let concurrency = 10

    private static let imageHeaders = [
        "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)",
        "Accept": "image/*",
    ]

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 10
        config.httpAdditionalHeaders = imageHeaders
        return URLSession(configuration: config)
    }()

    @concurrent
    static func load(_ html: String) async -> Outcome {
        let proxy = PrivacyProxy.active
        var outcome = Outcome(html: html, viaProxy: proxy != nil)
        var toFetch: [String] = []
        var skipped = Set<String>()

        func consider(_ raw: String, tag: String?) {
            guard isRemote(raw), !toFetch.contains(raw), !skipped.contains(raw) else { return }
            if looksLikeTracker(url: raw, tag: tag) || isFont(raw) {
                skipped.insert(raw)
            } else if toFetch.count < maxImages {
                toFetch.append(raw)
            }
        }

        for match in html.matches(of: #/(?i)<img\b[^>]*>/#) {
            let tag = String(match.output)
            if let src = attribute("src", in: tag) { consider(src, tag: tag) }
        }
        for match in html.matches(of: #/(?i)\sbackground\s*=\s*["']([^"']+)["']/#) {
            consider(String(match.output.1), tag: nil)
        }
        for match in html.matches(of: #/(?i)url\(\s*(?:&quot;|["'])?((?:https?:)?\/\/[^"')\s]+?)(?:&quot;|["'])?\s*\)/#) {
            consider(String(match.output.1), tag: nil)
        }
        outcome.trackersSkipped = skipped.count

        // A fixed number in flight at once, each slot refilled as soon as its image is in, so
        // one slow image doesn't hold up the nine behind it (as fixed batches did).
        var inlined: [String: String] = [:]
        await withTaskGroup(of: (String, FetchResult).self) { group in
            var waiting = toFetch.makeIterator()
            for _ in 0..<concurrency {
                guard let raw = waiting.next() else { break }
                group.addTask { (raw, await fetch(raw, proxy: proxy)) }
            }
            for await (raw, result) in group {
                switch result {
                case .image(let dataURI): inlined[raw] = dataURI; outcome.loaded += 1
                case .tracker: outcome.trackersSkipped += 1
                case .failed: outcome.failed += 1
                }
                if let raw = waiting.next() {
                    group.addTask { (raw, await fetch(raw, proxy: proxy)) }
                }
            }
        }

        var rewritten = html
        for (raw, dataURI) in inlined {
            rewritten = rewritten.replacingOccurrences(of: raw, with: dataURI)
        }
        // Responsive image sources would still point at the network; the inlined `src` is enough.
        rewritten = rewritten.replacing(#/(?i)\s(srcset|data-srcset)\s*=\s*("[^"]*"|'[^']*'|[^\s>]+)/#, with: "")
        outcome.html = rewritten
        return outcome
    }

    // MARK: - Fetching

    private enum FetchResult: Sendable {
        case image(String)
        case tracker
        case failed
    }

    @concurrent
    private static func fetch(_ raw: String, proxy: PrivacyProxy.Active?) async -> FetchResult {
        guard let url = url(from: raw) else { return .failed }
        do {
            let data: Data
            let response: URLResponse
            switch proxy {
            case .worker(let config):
                (data, response) = try await session.data(for: PrivacyProxy.request("image", target: url, config: config))
            case .native(let native):
                guard let proxySession = PrivacyProxy.imageSession(for: native, headers: imageHeaders) else { return .failed }
                (data, response) = try await proxySession.data(for: URLRequest(url: url))
            case nil:
                (data, response) = try await session.data(for: URLRequest(url: url))
            }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  data.count <= maxBytes else { return .failed }
            let mime = (http.mimeType ?? "").lowercased()
            guard mime.hasPrefix("image/") else { return .failed }
            if let size = pixelSize(of: data), size.width <= 2, size.height <= 2 { return .tracker }
            return .image("data:\(mime);base64,\(data.base64EncodedString())")
        } catch {
            return .failed
        }
    }

    private static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (width, height)
    }

    // MARK: - Heuristics

    private static func isRemote(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("//")
    }

    private static func isFont(_ raw: String) -> Bool {
        raw.lowercased().firstMatch(of: #/\.(woff2?|ttf|otf|eot)(\?|$)/#) != nil
    }

    private static let trackerPatterns = [
        "/open", "open.aspx", "open.php", "/wf/open", "/e2t/to", "/trk", "track/open", "tracking",
        "pixel", "beacon", "emltrk", "mailtrack", "impression", "/o.gif", "/t.gif", "spacer.gif", "blank.gif",
    ]

    /// Tiny or hidden images, or URLs that look like open-tracking endpoints.
    private static func looksLikeTracker(url raw: String, tag: String?) -> Bool {
        let lower = raw.lowercased()
        if trackerPatterns.contains(where: lower.contains) { return true }
        guard let tag else { return false }

        let width = attribute("width", in: tag).flatMap { Int($0.filter(\.isNumber)) }
        let height = attribute("height", in: tag).flatMap { Int($0.filter(\.isNumber)) }
        if let width, let height, width <= 3, height <= 3 { return true }
        if width == 0 || height == 0 || width == 1 || height == 1 { return true }

        let style = (attribute("style", in: tag) ?? "").lowercased().replacingOccurrences(of: " ", with: "")
        let hiddenMarkers = ["display:none", "visibility:hidden", "opacity:0", "width:1px", "height:1px", "width:0", "height:0", "max-height:0"]
        return hiddenMarkers.contains(where: style.contains)
    }

    // MARK: - HTML helpers

    private static func attribute(_ name: String, in tag: String) -> String? {
        guard let regex = try? Regex(#"(?i)\s"# + name + #"\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#),
              let match = tag.firstMatch(of: regex) else { return nil }
        for index in 1...3 {
            if let value = match.output[index].substring { return String(value) }
        }
        return nil
    }

    private static func url(from raw: String) -> URL? {
        var value = raw
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#38;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("//") { value = "https:" + value }
        return URL(string: value) ?? value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init(string:))
    }
}
