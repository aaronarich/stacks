import CryptoKit
import Foundation
import ImageIO
import os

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
        var proxyAuthRequired = false

        enum CodingKeys: String, CodingKey {
            case html, loaded, trackersSkipped, failed, viaProxy, proxyAuthRequired
        }

        init(html: String, loaded: Int = 0, trackersSkipped: Int = 0, failed: Int = 0, viaProxy: Bool = false, proxyAuthRequired: Bool = false) {
            self.html = html
            self.loaded = loaded
            self.trackersSkipped = trackersSkipped
            self.failed = failed
            self.viaProxy = viaProxy
            self.proxyAuthRequired = proxyAuthRequired
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            html = try c.decode(String.self, forKey: .html)
            loaded = try c.decodeIfPresent(Int.self, forKey: .loaded) ?? 0
            trackersSkipped = try c.decodeIfPresent(Int.self, forKey: .trackersSkipped) ?? 0
            failed = try c.decodeIfPresent(Int.self, forKey: .failed) ?? 0
            viaProxy = try c.decodeIfPresent(Bool.self, forKey: .viaProxy) ?? false
            proxyAuthRequired = try c.decodeIfPresent(Bool.self, forKey: .proxyAuthRequired) ?? false
        }
    }

    /// Finished loads, so going back to an email doesn't download its images again.
    private final class CachedOutcome: Sendable {
        let outcome: Outcome
        init(_ outcome: Outcome) { self.outcome = outcome }
    }

    nonisolated(unsafe) private static let cache: NSCache<NSString, CachedOutcome> = {
        let cache = NSCache<NSString, CachedOutcome>()
        cache.countLimit = 120
        return cache
    }()

    /// Keep cached images on disk for 48 hours from last use, capped at 150 MB total.
    private static let maxCacheAge: TimeInterval = 48 * 60 * 60
    private static let maxTotalCacheBytes: Int = 150_000_000
    private static let targetPrunedBytes: Int = 120_000_000
    private static let lastPrunedAt = OSAllocatedUnfairLock<Date?>(initialState: nil)

    /// An email whose images were loaded earlier in this run (or warmed from disk), ready on frame 0.
    static func remembered(key: String) -> Outcome? {
        cache.object(forKey: key as NSString)?.outcome
    }

    /// Loads an existing, non-expired disk cache entry into memory without making any network calls
    /// or touching its modification date, so clicking recently viewed emails renders images on
    /// frame 0 without defeating the 48-hour expiration budget.
    @concurrent
    static func warmFromDisk(key: String) async {
        guard cache.object(forKey: key as NSString) == nil else { return }
        guard let saved = readFreshDiskOutcome(for: key, touch: false) else { return }
        cache.setObject(CachedOutcome(saved), forKey: key as NSString)
    }

    /// `key` identifies the email. Finished loads are kept in memory and on disk (in Caches) for
    /// 48 hours from last view, so flipping back and forth between emails is instant while disk
    /// usage stays lean via automatic expiration and LRU pruning.
    @concurrent
    static func load(_ html: String, key: String) async -> Outcome {
        if let cached = cache.object(forKey: key as NSString) { return cached.outcome }
        if let saved = readFreshDiskOutcome(for: key, touch: true) {
            cache.setObject(CachedOutcome(saved), forKey: key as NSString)
            return saved
        }

        let outcome = await load(html)
        guard !Task.isCancelled else { return outcome }
        // Don't cache an outcome blocked on an expired proxy session, so signing back in loads
        // the email's images immediately on the next open.
        guard !outcome.proxyAuthRequired else { return outcome }
        cache.setObject(CachedOutcome(outcome), forKey: key as NSString)
        // Cache whenever images loaded (even if one unrelated URL in a newsletter 404'd) or the
        // whole load succeeded cleanly, so revisiting the email stays instant.
        if (outcome.loaded > 0 || outcome.failed == 0), outcome.html.utf8.count < maxSavedBytes {
            let file = diskFile(for: key)
            Task.detached(priority: .utility) {
                guard let data = try? JSONEncoder().encode(outcome) else { return }
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: file, options: .atomic)
                pruneCacheIfNeeded()
            }
        }
        return outcome
    }

    private static let maxSavedBytes = 25_000_000

    /// Bumped when loader heuristics change so previously cached partial/false-tracker outcomes
    /// re-fetch cleanly on both macOS and iOS.
    private static var imagesDirectory: URL {
        URL.cachesDirectory.appending(path: "Stacks/images-v2")
    }

    private static var legacyImagesDirectory: URL {
        URL.cachesDirectory.appending(path: "Stacks/images")
    }

    private static var blobsDirectory: URL {
        URL.cachesDirectory.appending(path: "Stacks/image-blobs")
    }

    private static func diskFile(for key: String) -> URL {
        let safe = String(key.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        return imagesDirectory.appending(path: "\(safe).json")
    }

    private static func blobFile(for urlString: String) -> URL {
        let digest = SHA256.hash(data: Data(urlString.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return blobsDirectory.appending(path: "\(hex).uri")
    }

    private static func readFreshDiskOutcome(for key: String, touch: Bool) -> Outcome? {
        let file = diskFile(for: key)
        guard isFresh(file),
              let data = try? Data(contentsOf: file),
              let outcome = try? JSONDecoder().decode(Outcome.self, from: data) else {
            return nil
        }
        // Only touch modification date on real opens so speculative warming doesn't churn flash
        // or keep unopened emails pinned in the cache forever.
        if touch {
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: file.path)
        }
        return outcome
    }

    private static func readFreshBlob(for urlString: String) -> String? {
        let file = blobFile(for: urlString)
        guard isFresh(file),
              let data = try? Data(contentsOf: file),
              let uri = String(data: data, encoding: .utf8),
              uri.hasPrefix("data:image/") else {
            return nil
        }
        try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: file.path)
        return uri
    }

    private static func isFresh(_ file: URL) -> Bool {
        guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey]),
              let modified = values.contentModificationDate else { return false }
        if Date.now.timeIntervalSince(modified) > maxCacheAge {
            try? FileManager.default.removeItem(at: file)
            return false
        }
        return true
    }

    /// Removes cached images older than 48 hours and trims oldest entries if total size exceeds
    /// 150 MB. Throttled to run at most once every 30 minutes.
    static func pruneCacheIfNeeded(force: Bool = false) {
        let shouldRun = lastPrunedAt.withLock { slot -> Bool in
            if !force, let last = slot, Date.now.timeIntervalSince(last) < 30 * 60 { return false }
            slot = .now
            return true
        }
        guard shouldRun else { return }

        let fm = FileManager.default
        try? fm.removeItem(at: legacyImagesDirectory)
        let cutoff = Date.now.addingTimeInterval(-maxCacheAge)
        var surviving: [(url: URL, date: Date, size: Int)] = []
        var totalSize = 0

        for dir in [imagesDirectory, blobsDirectory] {
            guard let files = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for file in files {
                guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                      values.isRegularFile == true else { continue }
                let modified = values.contentModificationDate ?? .distantPast
                if modified < cutoff {
                    try? fm.removeItem(at: file)
                } else {
                    let size = values.fileSize ?? 0
                    surviving.append((file, modified, size))
                    totalSize += size
                }
            }
        }

        guard totalSize > maxTotalCacheBytes else { return }
        // Evict least-recently-used entries until comfortably under the disk budget.
        for entry in surviving.sorted(by: { $0.date < $1.date }) {
            guard totalSize > targetPrunedBytes else { break }
            try? fm.removeItem(at: entry.url)
            totalSize -= entry.size
        }
    }

    private static let maxImages = 100
    private static let maxBytes = 15_000_000
    private static let concurrency = 10

    private static let imageHeaders = [
        "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
        "Accept": "image/avif,image/webp,image/png,image/jpeg,image/gif,image/*;q=0.8,*/*;q=0.5",
    ]

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.httpAdditionalHeaders = imageHeaders
        return URLSession(configuration: config)
    }()

    @concurrent
    static func load(_ html: String) async -> Outcome {
        let rawProxy = PrivacyProxy.active
        #if os(iOS)
        // On mobile, if the Cloudflare proxy isn't signed in or set up, load images directly
        // as normal instead of blocking the email view with a proxy warning.
        let proxy: PrivacyProxy.Active?
        if case .worker(let config) = rawProxy, !config.isAuthorized {
            proxy = nil
        } else {
            proxy = rawProxy
        }
        #else
        let proxy = rawProxy
        #endif
        var outcome = Outcome(html: html, viaProxy: proxy != nil)
        var toFetch: [String] = []
        var queued = Set<String>()
        var skipped = Set<String>()

        func consider(_ raw: String, tag: String?) {
            guard isRemote(raw), !queued.contains(raw), !skipped.contains(raw) else { return }
            if looksLikeTracker(url: raw, tag: tag) || isFont(raw) {
                skipped.insert(raw)
            } else if toFetch.count < maxImages {
                queued.insert(raw)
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

        // When Cloudflare Access proxy mode is enabled without a valid session, refuse to fall
        // back to direct fetches so the user's real IP is never leaked to senders.
        if case .worker(let config) = proxy, !config.isAuthorized {
            outcome.proxyAuthRequired = true
            return outcome
        }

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
                case .authRequired: outcome.proxyAuthRequired = true; outcome.failed += 1
                case .failed: outcome.failed += 1
                }
                if !outcome.proxyAuthRequired, let raw = waiting.next() {
                    group.addTask { (raw, await fetch(raw, proxy: proxy)) }
                }
            }
        }

        var rewritten = html
        // Replace longest URLs first so a shorter URL can never corrupt a longer URL that shares its prefix.
        for (raw, dataURI) in inlined.sorted(by: { $0.key.count > $1.key.count }) {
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
        case authRequired
        case failed
    }

    @concurrent
    private static func fetch(_ raw: String, proxy: PrivacyProxy.Active?) async -> FetchResult {
        guard let url = url(from: raw) else { return .failed }
        let cacheKey = url.absoluteString
        if let cachedURI = readFreshBlob(for: cacheKey) {
            return .image(cachedURI)
        }
        do {
            let data: Data
            let response: URLResponse
            switch proxy {
            case .worker(let config):
                #if os(iOS)
                if config.isAuthorized {
                    let (workerData, workerResponse) = try await PrivacyProxy.proxySession.data(
                        for: PrivacyProxy.request("image", target: url, config: config)
                    )
                    if PrivacyProxy.isAuthChallenge(workerResponse) {
                        (data, response) = try await session.data(for: URLRequest(url: url))
                    } else {
                        (data, response) = (workerData, workerResponse)
                    }
                } else {
                    (data, response) = try await session.data(for: URLRequest(url: url))
                }
                #else
                guard config.isAuthorized else { return .authRequired }
                (data, response) = try await PrivacyProxy.proxySession.data(
                    for: PrivacyProxy.request("image", target: url, config: config)
                )
                if PrivacyProxy.isAuthChallenge(response) { return .authRequired }
                #endif
            case .native(let native):
                guard let proxySession = PrivacyProxy.imageSession(for: native, headers: imageHeaders) else { return .failed }
                (data, response) = try await proxySession.data(for: URLRequest(url: url))
            case nil:
                (data, response) = try await session.data(for: URLRequest(url: url))
            }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  !data.isEmpty, data.count <= maxBytes else { return .failed }
            let headerMime = (http.mimeType ?? "").lowercased()
            guard let mime = resolvedImageMIME(headerMime: headerMime, data: data) else { return .failed }
            if let size = pixelSize(of: data), size.width <= 2, size.height <= 2 { return .tracker }
            let uri = "data:\(mime);base64,\(data.base64EncodedString())"
            let file = blobFile(for: cacheKey)
            Task.detached(priority: .utility) {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(uri.utf8).write(to: file, options: .atomic)
            }
            return .image(uri)
        } catch {
            return .failed
        }
    }

    /// Accepts `image/*` headers directly, and falls back to sniffing the actual image bytes when
    /// a CDN serves PNG/JPEG/GIF/WebP assets as `application/octet-stream` or without a MIME type.
    private static func resolvedImageMIME(headerMime: String, data: Data) -> String? {
        if headerMime.hasPrefix("image/") { return headerMime }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if data.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if data.count >= 12,
           data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46,
           data[8] == 0x57, data[9] == 0x45, data[10] == 0x42, data[11] == 0x50 {
            return "image/webp"
        }
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let typeID = CGImageSourceGetType(source) as String? {
            let lower = typeID.lowercased()
            if lower.contains("png") { return "image/png" }
            if lower.contains("jpeg") || lower.contains("jpg") { return "image/jpeg" }
            if lower.contains("gif") { return "image/gif" }
            if lower.contains("webp") { return "image/webp" }
            if lower.contains("heic") || lower.contains("heif") { return "image/heic" }
            if lower.contains("avif") { return "image/avif" }
            if lower.contains("bmp") { return "image/bmp" }
            if lower.contains("tiff") { return "image/tiff" }
        }
        return nil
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
        "open.aspx", "open.php", "/wf/open", "/e2t/to", "/trk/", "track/open", "emltrk", "mailtrack",
        "/o.gif", "/t.gif", "spacer.gif", "blank.gif",
    ]

    /// Tiny or hidden images, or URLs that look like open-tracking endpoints.
    private static func looksLikeTracker(url raw: String, tag: String?) -> Bool {
        let lower = raw.lowercased()
        if trackerPatterns.contains(where: lower.contains) { return true }
        // Only treat generic tracker words (`/open`, `pixel`, `beacon`, `tracking`) as trackers
        // when the URL doesn't point at an obvious photo/artwork asset.
        let looksLikePhoto = lower.firstMatch(of: #/\.(jpe?g|png|webp|avif)(\?|$)/#) != nil
        if !looksLikePhoto {
            let loosePatterns = ["/open", "tracking", "pixel", "beacon", "impression"]
            if loosePatterns.contains(where: lower.contains) { return true }
        }
        guard let tag else { return false }

        let width = attribute("width", in: tag).flatMap { Int($0.filter(\.isNumber)) }
        let height = attribute("height", in: tag).flatMap { Int($0.filter(\.isNumber)) }
        if let width, let height, width <= 3, height <= 3 { return true }
        if width == 0 || height == 0 || width == 1 || height == 1 { return true }

        // Parse CSS declarations properly so `border-width: 0` or `line-height: 0` never
        // false-positives as `width: 0` / `height: 0`!
        let style = (attribute("style", in: tag) ?? "").lowercased()
        for declaration in style.split(separator: ";") {
            let parts = declaration.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let prop = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let val = parts[1]
                .replacingOccurrences(of: "!important", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            switch prop {
            case "display":
                if val == "none" { return true }
            case "visibility":
                if val == "hidden" { return true }
            case "opacity":
                if val == "0" || val == "0.0" { return true }
            case "width", "height", "max-height", "max-width":
                if val == "0" || val == "0px" || val == "1px" { return true }
            default:
                break
            }
        }
        return false
    }

    // MARK: - HTML helpers

    private static let attributeRegexes: [String: NSRegularExpression] = {
        var map: [String: NSRegularExpression] = [:]
        for name in ["src", "width", "height", "style"] {
            map[name] = try! NSRegularExpression(
                pattern: #"\s"# + name + #"\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#,
                options: .caseInsensitive
            )
        }
        return map
    }()

    private static func attribute(_ name: String, in tag: String) -> String? {
        let regex: NSRegularExpression
        if let cached = attributeRegexes[name] {
            regex = cached
        } else if let built = try? NSRegularExpression(
            pattern: #"\s"# + NSRegularExpression.escapedPattern(for: name) + #"\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#,
            options: .caseInsensitive
        ) {
            regex = built
        } else {
            return nil
        }
        let fullRange = NSRange(tag.startIndex..., in: tag)
        guard let match = regex.firstMatch(in: tag, range: fullRange) else { return nil }
        for index in 1...3 {
            let capture = match.range(at: index)
            if capture.location != NSNotFound, let range = Range(capture, in: tag) {
                return String(tag[range])
            }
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
