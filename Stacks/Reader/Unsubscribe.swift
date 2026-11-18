import Foundation

/// How a mailing list says it can be left, from an email's `List-Unsubscribe` headers.
///
/// This is the sender's own, standard mechanism (RFC 2369 and RFC 8058), the one Mail and Gmail
/// use for their Unsubscribe buttons. It is more trustworthy than hunting for a link in the
/// email's body, which can be anything.
nonisolated struct UnsubscribeOption: Sendable, Hashable {
    enum Method: Sendable, Hashable {
        /// The sender accepts a background request: no web page, nothing more to do.
        case oneClick(URL)
        /// A web page where you confirm or pick preferences.
        case web(URL)
        /// An address that unsubscribes whoever writes to it.
        case mail(URL)
    }

    let method: Method

    /// Header names are matched in lower case, as Resend returns them.
    init?(headers: [String: String]) {
        guard let listed = headers["list-unsubscribe"] else { return nil }
        // The header is a comma-separated list of <url> entries.
        let urls = listed.matches(of: #/<\s*([^>\s]+)\s*>/#).compactMap { URL(string: String($0.output.1)) }
        let web = urls.first { $0.scheme?.lowercased() == "https" } ?? urls.first { $0.scheme?.lowercased() == "http" }
        let mail = urls.first { $0.scheme?.lowercased() == "mailto" }
        let oneClick = headers["list-unsubscribe-post"]?.lowercased().contains("one-click") == true

        if oneClick, let web, web.scheme?.lowercased() == "https" {
            method = .oneClick(web)
        } else if let web {
            method = .web(web)
        } else if let mail {
            method = .mail(mail)
        } else {
            return nil
        }
    }

    enum Outcome: Sendable {
        /// The sender confirmed. Nothing else to do.
        case done
        /// Finish in the browser or mail app at this address.
        case open(URL)
    }

    /// Carries out the unsubscribe. One-click requests are sent from this device with no cookies;
    /// the sender sees your IP address, as they would from any mail app's Unsubscribe button.
    func perform() async throws -> Outcome {
        switch method {
        case .web(let url), .mail(let url):
            return .open(url)
        case .oneClick(let url):
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("List-Unsubscribe=One-Click".utf8)
            request.timeoutInterval = 20
            let (_, response) = try await Self.session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<400).contains(http.statusCode) else {
                // Some senders advertise one-click but only really support the page.
                return .open(url)
            }
            return .done
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config)
    }()
}
