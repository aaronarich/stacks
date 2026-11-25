import Foundation
import Network
import os

/// Optional privacy proxy for email images and clicked links.
///
/// Stacks works out of the box with no proxy: remote images are downloaded by an ephemeral
/// session (no cookies, no cache, no referrer) with tracking-pixel filtering, and common tracking
/// query parameters are stripped from clicked links locally.
///
/// To hide your IP address from senders too, choose either:
/// - **Native proxy (`Mode.native`)**: any HTTP, HTTPS, or SOCKS5 proxy (a VPN's local SOCKS
///   endpoint, Tailscale exit node, Tor, Squid, etc.), routed natively via Apple's `Network`
///   framework (`ProxyConfiguration`) with failover disabled.
/// - **Cloudflare Access (`Mode.worker`)**: an optional self-hosted Worker (`Proxy/worker.js`)
///   protected by Cloudflare Access, authenticated via browser sign-in (`ASWebAuthenticationSession`).
nonisolated enum PrivacyProxy {
    static let modeKey = "privacyProxyMode"
    static let urlKey = "privacyProxyURL"
    static let nativeURLKey = "nativeProxyURL"
    static let nativeUsernameKey = "nativeProxyUsername"

    enum Mode: String, CaseIterable, Identifiable, Sendable {
        case off
        case native
        case worker

        var id: String { rawValue }

        var title: String {
            switch self {
            case .off: "Off"
            case .native: "HTTP / SOCKS Proxy"
            case .worker: "Cloudflare Access"
            }
        }
    }

    /// Parsed metadata from a stored Cloudflare Access JWT.
    struct AccessSession: Sendable, Hashable {
        let token: String
        let email: String?
        let expiresAt: Date?

        var isExpired: Bool {
            guard let expiresAt else { return false }
            return expiresAt <= Date()
        }

        static func parse(
            token: String,
            fallbackEmail: String? = nil,
            fallbackExp: TimeInterval? = nil
        ) -> AccessSession {
            struct Claims: Decodable {
                let email: String?
                let exp: TimeInterval?
            }
            let parts = token.split(separator: ".")
            var claims: Claims?
            if parts.count == 3, let payloadData = decodeBase64URL(String(parts[1])) {
                claims = try? JSONDecoder().decode(Claims.self, from: payloadData)
            }
            let email = claims?.email ?? fallbackEmail
            let exp = claims?.exp ?? fallbackExp
            return AccessSession(
                token: token,
                email: email?.isEmpty == true ? nil : email,
                expiresAt: exp.map(Date.init(timeIntervalSince1970:))
            )
        }

        private static func decodeBase64URL(_ input: String) -> Data? {
            var base64 = input
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            let remainder = base64.count % 4
            if remainder > 0 {
                base64 += String(repeating: "=", count: 4 - remainder)
            }
            return Data(base64Encoded: base64)
        }
    }

    /// Cloudflare Access proxy settings.
    struct Config: Sendable, Hashable {
        let baseURL: URL
        let session: AccessSession?

        var token: String? { session?.token }
        var isAuthorized: Bool {
            guard let session else { return false }
            return !session.token.isEmpty && !session.isExpired
        }
    }

    /// Native Apple `Network.ProxyConfiguration` settings (HTTP CONNECT, HTTPS CONNECT, or SOCKS5).
    struct NativeConfig: Sendable, Hashable {
        enum Scheme: String, Sendable, Hashable {
            case socks5
            case https
            case http
        }

        let scheme: Scheme
        let host: String
        let port: UInt16
        let username: String?
        let password: String?

        func makeProxyConfiguration() -> ProxyConfiguration? {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
            var config: ProxyConfiguration
            switch scheme {
            case .socks5:
                config = ProxyConfiguration(socksv5Proxy: endpoint)
            case .https:
                config = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: NWProtocolTLS.Options())
            case .http:
                config = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
            }
            // Never silently fall back to the user's real IP if the proxy is unreachable.
            config.allowFailover = false
            if let username, !username.isEmpty, let password, !password.isEmpty {
                config.applyCredential(username: username, password: password)
            }
            return config
        }
    }

    enum Active: Sendable, Hashable {
        case native(NativeConfig)
        case worker(Config)
    }

    /// The selected proxy mode. Defaults to `.worker` if a proxy URL was saved before
    /// native proxy support existed, so existing setups keep working unchanged.
    static var mode: Mode {
        if let raw = UserDefaults.standard.string(forKey: modeKey), let parsed = Mode(rawValue: raw) {
            return parsed
        }
        let existingWorker = (UserDefaults.standard.string(forKey: urlKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return existingWorker.isEmpty ? .off : .worker
    }

    /// Whatever privacy proxy is currently enabled and configured, or `nil` when off/incomplete.
    /// In `.worker` mode, returns `.worker` even if the Access session is missing or expired so
    /// image loads never silently bypass the proxy and expose the user's real IP.
    static var active: Active? {
        switch mode {
        case .off:
            return nil
        case .native:
            let raw = UserDefaults.standard.string(forKey: nativeURLKey) ?? ""
            let user = UserDefaults.standard.string(forKey: nativeUsernameKey)
            let pass = Keychain.read(.nativeProxyPassword)
            return parseNative(raw, username: user, password: pass).map(Active.native)
        case .worker:
            return config.map(Active.worker)
        }
    }

    static var currentAccessSession: AccessSession? {
        guard let token = Keychain.read(.proxyAccessToken), !token.isEmpty else { return nil }
        return AccessSession.parse(token: token)
    }

    static func signOutAccess() {
        Keychain.delete(.proxyAccessToken)
        Keychain.delete(.proxyToken)
    }

    /// Cloudflare Access proxy config: `nil` only when no valid https proxy URL is set.
    static var config: Config? {
        guard let baseURL = normalized(UserDefaults.standard.string(forKey: urlKey) ?? "") else { return nil }
        return Config(baseURL: baseURL, session: currentAccessSession)
    }

    /// Accepts what people paste for the proxy: with or without `https://`, with or without trailing slash.
    static func normalized(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), url.scheme == "https", url.host() != nil else { return nil }
        return url
    }

    /// Parses a native proxy address such as `socks5://127.0.0.1:1080`, `https://proxy.example.com:8443`,
    /// or `http://127.0.0.1:8080`. Credentials in the URL override the separate fields when present.
    static func parseNative(_ raw: String, username: String? = nil, password: String? = nil) -> NativeConfig? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let components = URLComponents(string: text),
              let rawScheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty else { return nil }

        let scheme: NativeConfig.Scheme
        let defaultPort: Int
        switch rawScheme {
        case "socks5", "socks5h", "socks":
            scheme = .socks5
            defaultPort = 1080
        case "https":
            scheme = .https
            defaultPort = 443
        case "http":
            scheme = .http
            defaultPort = 8080
        default:
            return nil
        }

        let portValue = components.port ?? defaultPort
        guard (1...65_535).contains(portValue), let port = UInt16(exactly: portValue) else { return nil }

        let resolvedUser = (components.user ?? username)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedPass = components.password ?? password
        return NativeConfig(
            scheme: scheme,
            host: host,
            port: port,
            username: resolvedUser?.isEmpty == true ? nil : resolvedUser,
            password: resolvedPass?.isEmpty == true ? nil : resolvedPass
        )
    }

    // MARK: - Native proxy URLSession

    private struct CachedSession {
        let config: NativeConfig
        let session: URLSession
    }

    private static let cachedNativeSession = OSAllocatedUnfairLock<CachedSession?>(initialState: nil)

    /// Returns a reused ephemeral `URLSession` configured with Apple's native `ProxyConfiguration`.
    static func imageSession(for native: NativeConfig, headers: [String: String]) -> URLSession? {
        guard let proxyConfig = native.makeProxyConfiguration() else { return nil }
        return cachedNativeSession.withLock { slot in
            if let existing = slot, existing.config == native { return existing.session }
            slot?.session.finishTasksAndInvalidate()
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieAcceptPolicy = .never
            config.httpShouldSetCookies = false
            config.urlCache = nil
            config.timeoutIntervalForRequest = 10
            config.httpAdditionalHeaders = headers
            config.proxyConfigurations = [proxyConfig]
            let session = URLSession(configuration: config)
            slot = CachedSession(config: native, session: session)
            return session
        }
    }

    // MARK: - Cloudflare Access proxy requests

    /// Stops `URLSession` from following Cloudflare Access's 302 redirect to the login page so
    /// callers can detect expired sessions cleanly instead of receiving login HTML as a 200.
    private final class NoAccessRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let redirectDelegate = NoAccessRedirectDelegate()

    /// Dedicated ephemeral session for Cloudflare Access proxy calls (both `/image` and `/resolve`).
    static let proxySession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config, delegate: redirectDelegate, delegateQueue: nil)
    }()

    static func request(_ endpoint: String, target: URL? = nil, config: Config) -> URLRequest {
        var url = config.baseURL.appending(path: endpoint)
        if let target { url.append(queryItems: [URLQueryItem(name: "url", value: target.absoluteString)]) }
        var request = URLRequest(url: url)
        if let token = config.token, !token.isEmpty {
            request.setValue("CF_Authorization=\(token)", forHTTPHeaderField: "Cookie")
            request.setValue(token, forHTTPHeaderField: "Cf-Access-Jwt-Assertion")
        }
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// True when Cloudflare Access rejected or redirected the request to its login flow.
    static func isAuthChallenge(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse else { return false }
        if http.statusCode == 401 || http.statusCode == 403 { return true }
        if (300..<400).contains(http.statusCode) {
            let location = (http.value(forHTTPHeaderField: "Location") ?? "").lowercased()
            if location.contains("cloudflareaccess.com") || location.contains("/cdn-cgi/access/") {
                return true
            }
        }
        let wwwAuth = (http.value(forHTTPHeaderField: "WWW-Authenticate") ?? "").lowercased()
        return wwwAuth.contains("cloudflare-access")
    }

    static let userAgent = "Stacks/" + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")

    // MARK: - Link cleanup & unwrapping

    private static let trackingParams: Set<String> = [
        "fbclid", "gclid", "dclid", "msclkid", "mc_cid", "mc_eid", "mkt_tok",
        "igshid", "yclid", "_hsenc", "_hsmi", "vero_id", "oly_enc_id", "oly_anon_id",
        "rb_clickid", "s_cid", "wickedid",
    ]

    /// Strips well-known tracking query parameters locally, with no network requests.
    static func stripTrackingParameters(from url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems, !items.isEmpty else { return url }
        let kept = items.filter { item in
            let name = item.name.lowercased()
            return !name.hasPrefix("utm_") && !trackingParams.contains(name)
        }
        guard kept.count != items.count else { return url }
        components.queryItems = kept.isEmpty ? nil : kept
        return components.url ?? url
    }

    /// Where a clicked link really goes. Common tracking parameters are always stripped locally.
    /// When the Cloudflare Access proxy is signed in, click-tracking redirects are unwrapped by it
    /// too. Any failure returns the cleaned link: a click must always open something.
    static func resolve(_ link: URL) async -> URL {
        struct Resolved: Decodable { let url: String }
        let cleaned = stripTrackingParameters(from: link)
        guard mode == .worker, let config, config.isAuthorized,
              let scheme = cleaned.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            return cleaned
        }
        guard let (data, response) = try? await proxySession.data(for: request("resolve", target: cleaned, config: config)),
              !isAuthChallenge(response),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let resolved = try? JSONDecoder().decode(Resolved.self, from: data),
              let url = URL(string: resolved.url), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            return cleaned
        }
        return stripTrackingParameters(from: url)
    }

    // MARK: - Connection tests

    /// Checks the Cloudflare Access proxy address and current session. Returns a message for Settings.
    static func test(urlText: String) async -> String {
        struct Health: Decodable {
            let ok: Bool
            let email: String?
            let exp: TimeInterval?
        }
        guard let baseURL = normalized(urlText) else { return "That doesn't look like an https address." }
        guard let session = currentAccessSession else {
            return "Not signed in yet. Tap Sign in with Cloudflare."
        }
        if session.isExpired {
            return "Your Cloudflare Access session expired. Sign in again."
        }
        let config = Config(baseURL: baseURL, session: session)
        do {
            let (data, response) = try await proxySession.data(for: request("health", config: config))
            if isAuthChallenge(response) {
                return "Cloudflare Access rejected this session. Sign in again."
            }
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200:
                let health = try? JSONDecoder().decode(Health.self, from: data)
                if let email = health?.email ?? session.email {
                    return "Connected as \(email)."
                }
                return "Connected."
            case let status?:
                return "The proxy answered with an error (\(status))."
            case nil:
                return "Unexpected response."
            }
        } catch {
            return "Couldn't reach the proxy. \(error.localizedDescription)"
        }
    }

    /// Checks a native HTTP / HTTPS / SOCKS5 proxy using Apple's `Network.ProxyConfiguration`.
    static func testNative(urlText: String, username: String?, password: String?) async -> String {
        guard let native = parseNative(urlText, username: username, password: password),
              let proxyConfig = native.makeProxyConfiguration() else {
            return "Enter a socks5://, https://, or http:// proxy address with a host."
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 8
        config.proxyConfigurations = [proxyConfig]
        let testSession = URLSession(configuration: config)
        defer { testSession.finishTasksAndInvalidate() }

        var request = URLRequest(url: URL(string: "https://captive.apple.com/hotspot-detect.html")!)
        request.httpMethod = "HEAD"
        do {
            let (_, response) = try await testSession.data(for: request)
            if let http = response as? HTTPURLResponse, (200..<400).contains(http.statusCode) {
                return "Connected through \(native.scheme.rawValue.uppercased()) proxy."
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return "Proxy responded with status \(status)."
        } catch {
            return "Couldn't connect through proxy. \(error.localizedDescription)"
        }
    }
}
