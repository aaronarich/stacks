import Foundation

/// Your own Cloudflare Worker (see `Proxy/worker.js`) that fetches email images and unwraps
/// tracking links on your behalf, so senders see Cloudflare's network instead of your IP address.
/// Optional: without it Stacks talks to senders' servers directly.
nonisolated enum PrivacyProxy {
    static let urlKey = "privacyProxyURL"

    struct Config: Sendable {
        let baseURL: URL
        let token: String
    }

    /// `nil` unless both the Worker's address and its token are set in Settings.
    static var config: Config? {
        guard let baseURL = normalized(UserDefaults.standard.string(forKey: urlKey) ?? ""),
              let token = Keychain.read(.proxyToken), !token.isEmpty else { return nil }
        return Config(baseURL: baseURL, token: token)
    }

    /// Accepts what people paste: with or without `https://`, with or without a trailing slash.
    static func normalized(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), url.scheme == "https", url.host() != nil else { return nil }
        return url
    }

    static func request(_ endpoint: String, target: URL? = nil, config: Config) -> URLRequest {
        var url = config.baseURL.appending(path: endpoint)
        if let target { url.append(queryItems: [URLQueryItem(name: "url", value: target.absoluteString)]) }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        // The proxy's firewall rule lets through only requests that say they're Stacks (and
        // carry a token); this must win over the browser-like User-Agent the image loader's
        // session sends to senders. The Worker never forwards it.
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// "Stacks/1.0". The firewall rule matches on the "Stacks/" prefix.
    static let userAgent = "Stacks/" + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        return URLSession(configuration: config)
    }()

    /// Where a clicked link really goes. Tracking redirects are followed by the Worker, so the
    /// tracker never sees you; anything else comes back unchanged. Any failure returns the
    /// original link: a click must always open something.
    static func resolve(_ link: URL) async -> URL {
        struct Resolved: Decodable { let url: String }
        guard let config, let scheme = link.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return link }
        guard let (data, response) = try? await session.data(for: request("resolve", target: link, config: config)),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let resolved = try? JSONDecoder().decode(Resolved.self, from: data),
              let url = URL(string: resolved.url), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return link }
        return url
    }

    /// Checks the Worker's address and token. Returns a message for Settings.
    static func test(urlText: String, token: String) async -> String {
        guard let baseURL = normalized(urlText) else { return "That doesn't look like an https address." }
        let config = Config(baseURL: baseURL, token: token)
        do {
            let (_, response) = try await session.data(for: request("health", config: config))
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200: return "Connected."
            case 401: return "The proxy answered, but rejected the token."
            case let status?: return "The proxy answered with an error (\(status))."
            case nil: return "Unexpected response."
            }
        } catch {
            return "Couldn't reach the proxy. \(error.localizedDescription)"
        }
    }
}
