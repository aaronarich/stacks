import Foundation

nonisolated enum ResendError: LocalizedError {
    case http(status: Int, message: String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .http(401, _), .http(403, _):
            "Resend rejected the API key. Make sure it's a Full access key."
        case .http(let status, let message):
            "Resend error \(status): \(message)"
        case .invalidResponse:
            "Resend returned an unexpected response."
        }
    }
}

/// A thin client for Resend's Inbox API. Requires a Full access API key.
nonisolated struct ResendClient: Sendable {
    static let baseURL = URL(string: "https://api.resend.com")!

    let apiKey: String
    var session: URLSession = .shared

    // MARK: Inboxes

    func listInboxes() async throws -> [Inbox] {
        try await paginate(["inboxes"])
    }

    // MARK: Labels

    func listLabels(inboxID: String) async throws -> [InboxLabel] {
        let page: ResendPage<InboxLabel> = try await send("GET", ["inboxes", inboxID, "labels"])
        return page.data
    }

    /// Returns the new label's ID.
    func createLabel(inboxID: String, name: String, color: String?) async throws -> String {
        let ref: ObjectRef = try await send("POST", ["inboxes", inboxID, "labels"], body: LabelBody(name: name, color: color))
        return ref.id
    }

    func updateLabel(inboxID: String, labelID: String, name: String?, color: String?) async throws {
        let _: ObjectRef = try await send("PATCH", ["inboxes", inboxID, "labels", labelID], body: LabelBody(name: name, color: color))
    }

    /// Deletes the label and removes it from every thread that carries it.
    func deleteLabel(inboxID: String, labelID: String) async throws {
        let _: ObjectRef = try await send("DELETE", ["inboxes", inboxID, "labels", labelID])
    }

    // MARK: Threads

    /// Most recently active threads first, up to `maxPages` × 100.
    func recentThreads(inboxID: String, folders: [Folder] = [.inbox], maxPages: Int = 3) async throws -> [ThreadSummary] {
        let folderList = folders.map(\.rawValue).joined(separator: ",")
        return try await paginate(
            ["inboxes", inboxID, "threads"],
            query: [URLQueryItem(name: "folders", value: folderList)],
            maxPages: maxPages
        )
    }

    /// Full-text search over subject, body, people, and attachment names. Every word in `text`
    /// must appear in one email. Results can lag the mailbox by up to a minute.
    func searchThreads(
        inboxID: String,
        text: String?,
        sender: String? = nil,
        startDate: String? = nil,
        endDate: String? = nil,
        folders: [Folder] = [.inbox, .archive, .spam],
        limit: Int = 25
    ) async throws -> [ThreadSummary] {
        var query = [
            URLQueryItem(name: "folders", value: folders.map(\.rawValue).joined(separator: ",")),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        if let text, !text.isEmpty { query.append(URLQueryItem(name: "query", value: String(text.prefix(256)))) }
        // Commas separate alternatives in `from`, so a stray one would change the meaning.
        if let sender, !sender.isEmpty { query.append(URLQueryItem(name: "from", value: sender.replacing(",", with: " "))) }
        if let startDate { query.append(URLQueryItem(name: "start_date", value: startDate)) }
        if let endDate { query.append(URLQueryItem(name: "end_date", value: endDate)) }
        let page: ResendPage<ThreadSummary> = try await send("GET", ["inboxes", inboxID, "threads", "search"], query: query)
        return page.data
    }

    func updateThread(inboxID: String, threadID: String, read: Bool? = nil, folder: Folder? = nil) async throws {
        let _: ObjectRef = try await send(
            "PATCH", ["inboxes", inboxID, "threads", threadID],
            body: ThreadUpdateBody(read: read, folder: folder)
        )
    }

    /// Replaces all labels on a thread atomically. Returns the thread's labels afterwards.
    func setThreadLabels(inboxID: String, threadID: String, labelIDs: [String]) async throws -> [ThreadLabel] {
        let page: ResendPage<ThreadLabel> = try await send(
            "PUT", ["inboxes", inboxID, "threads", threadID, "labels"],
            body: ThreadLabelsBody(labels: labelIDs)
        )
        return page.data
    }

    /// Every message in a thread, oldest first.
    func threadEmails(inboxID: String, threadID: String) async throws -> [ThreadEmail] {
        try await paginate(["inboxes", inboxID, "threads", threadID, "emails"], maxPages: 10)
    }

    /// An inbound email's raw headers, lower-cased names. The inbox API doesn't return headers,
    /// but the same email ID works on the received-email endpoint, which does (checked Nov 2026).
    func receivedHeaders(emailID: String) async throws -> [String: String] {
        let email: ReceivedEmail = try await send("GET", ["emails", "receiving", emailID])
        var headers: [String: String] = [:]
        for (name, value) in email.headers ?? [:] { headers[name.lowercased()] = value.text }
        return headers
    }

    private struct ReceivedEmail: Decodable, Sendable {
        let headers: [String: HeaderValue]?
    }

    /// A header is normally one string; a repeated header may come as a list.
    private enum HeaderValue: Decodable, Sendable {
        case one(String), many([String]), other

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let string = try? container.decode(String.self) {
                self = .one(string)
            } else if let list = try? container.decode([String].self) {
                self = .many(list)
            } else {
                self = .other
            }
        }

        var text: String {
            switch self {
            case .one(let string): string
            case .many(let list): list.joined(separator: ", ")
            case .other: ""
            }
        }
    }

    // MARK: - Plumbing

    private struct ObjectRef: Decodable, Sendable { let id: String }

    private struct LabelBody: Encodable, Sendable {
        let name: String?
        let color: String?
    }

    private struct ThreadUpdateBody: Encodable, Sendable {
        let read: Bool?
        let folder: Folder?
    }

    private struct ThreadLabelsBody: Encodable, Sendable {
        let labels: [String]
    }

    private struct ErrorBody: Decodable {
        let message: String?
    }

    private struct Identified: Decodable { let id: String }

    /// Follows `after` cursors (the last item's ID) until `has_more` is false or `maxPages` is hit.
    private func paginate<Item: Decodable & Sendable & Identifiable>(
        _ path: [String],
        query: [URLQueryItem] = [],
        maxPages: Int = 20
    ) async throws -> [Item] where Item.ID == String {
        var items: [Item] = []
        var cursor: String?
        for _ in 0..<maxPages {
            var pageQuery = query + [URLQueryItem(name: "limit", value: "100")]
            if let cursor { pageQuery.append(URLQueryItem(name: "after", value: cursor)) }
            let page: ResendPage<Item> = try await send("GET", path, query: pageQuery)
            items += page.data
            guard page.hasMore == true, let last = page.data.last else { break }
            cursor = last.id
        }
        return items
    }

    private func send<Response: Decodable>(
        _ method: String, _ path: [String], query: [URLQueryItem] = []
    ) async throws -> Response {
        try await perform(makeRequest(method, path, query: query))
    }

    private func send<Response: Decodable, Body: Encodable>(
        _ method: String, _ path: [String], query: [URLQueryItem] = [], body: Body
    ) async throws -> Response {
        var request = makeRequest(method, path, query: query)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return try await perform(request)
    }

    private func makeRequest(_ method: String, _ path: [String], query: [URLQueryItem]) -> URLRequest {
        var url = path.reduce(Self.baseURL) { $0.appending(component: $1) }
        if !query.isEmpty { url.append(queryItems: query) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Resend rejects requests without a User-Agent (403, error 1010).
        request.setValue("Stacks/0.1", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func perform<Response: Decodable>(_ request: URLRequest, attempt: Int = 0) async throws -> Response {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ResendError.invalidResponse }

        // Rate limit is 10 req/s per team; back off and retry a couple of times.
        if http.statusCode == 429, attempt < 2 {
            let wait = http.value(forHTTPHeaderField: "retry-after").flatMap(Double.init) ?? 1
            try await Task.sleep(for: .seconds(min(wait, 10)))
            return try await perform(request, attempt: attempt + 1)
        }

        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.message
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw ResendError.http(status: http.statusCode, message: message)
        }

        return try Self.makeDecoder().decode(Response.self, from: data)
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            guard let date = ResendDate.parse(string) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unrecognized date: \(string)")
            }
            return date
        }
        return decoder
    }
}
