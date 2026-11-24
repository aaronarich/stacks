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

    // MARK: Sending, Replies & Drafts

    /// Replies to a specific email inside a thread. Resend handles `In-Reply-To` and `References`
    /// headers automatically. Returns the new sent email's ID.
    func replyToEmail(
        inboxID: String,
        threadID: String,
        emailID: String,
        text: String,
        html: String?,
        subject: String? = nil,
        replyAll: Bool = false,
        cc: [String] = [],
        bcc: [String] = [],
        attachments: [OutgoingAttachment] = [],
        idempotencyKey: String = UUID().uuidString
    ) async throws -> String {
        let body = ReplyBody(
            text: text,
            html: html,
            subject: subject?.isEmpty == false ? subject : nil,
            replyAll: replyAll ? true : nil,
            cc: cc.isEmpty ? nil : cc,
            bcc: bcc.isEmpty ? nil : bcc,
            attachments: attachments.isEmpty ? nil : attachments.map(AttachmentBody.init)
        )
        let ref: ObjectRef = try await send(
            "POST",
            ["inboxes", inboxID, "threads", threadID, "emails", emailID, "reply"],
            body: body,
            idempotencyKey: idempotencyKey
        )
        return ref.id
    }

    /// Forwards a thread email to new recipients, keeping original attachments automatically.
    func forwardEmail(
        inboxID: String,
        threadID: String,
        emailID: String,
        to: [String],
        cc: [String] = [],
        bcc: [String] = [],
        text: String?,
        html: String?,
        attachments: [OutgoingAttachment] = [],
        idempotencyKey: String = UUID().uuidString
    ) async throws -> String {
        let body = ForwardBody(
            to: to,
            cc: cc.isEmpty ? nil : cc,
            bcc: bcc.isEmpty ? nil : bcc,
            text: text?.isEmpty == false ? text : nil,
            html: html?.isEmpty == false ? html : nil,
            attachments: attachments.isEmpty ? nil : attachments.map(AttachmentBody.init)
        )
        let ref: ObjectRef = try await send(
            "POST",
            ["inboxes", inboxID, "threads", threadID, "emails", emailID, "forward"],
            body: body,
            idempotencyKey: idempotencyKey
        )
        return ref.id
    }

    func listDrafts(inboxID: String) async throws -> [InboxDraft] {
        try await paginate(["inboxes", inboxID, "drafts"], maxPages: 5)
    }

    func getDraft(inboxID: String, draftID: String) async throws -> InboxDraft {
        try await send("GET", ["inboxes", inboxID, "drafts", draftID])
    }

    /// Creates a draft and returns its new (or existing reply) draft ID.
    func createDraft(
        inboxID: String,
        to: [String] = [],
        cc: [String] = [],
        bcc: [String] = [],
        subject: String? = nil,
        text: String? = nil,
        html: String? = nil,
        threadID: String? = nil,
        replyToEmailID: String? = nil,
        attachments: [OutgoingAttachment] = []
    ) async throws -> String {
        let body = CreateDraftBody(
            to: to.isEmpty ? nil : to,
            cc: cc.isEmpty ? nil : cc,
            bcc: bcc.isEmpty ? nil : bcc,
            subject: subject,
            text: text,
            html: html,
            threadId: threadID,
            replyToEmailId: replyToEmailID,
            attachments: attachments.isEmpty ? nil : attachments.map(AttachmentBody.init)
        )
        let ref: ObjectRef = try await send("POST", ["inboxes", inboxID, "drafts"], body: body)
        return ref.id
    }

    /// Updates an existing unsent draft and returns its draft ID.
    func updateDraft(
        inboxID: String,
        draftID: String,
        to: [String]? = nil,
        cc: [String]? = nil,
        bcc: [String]? = nil,
        subject: String? = nil,
        text: String? = nil,
        html: String? = nil,
        attachments: [OutgoingAttachment]? = nil
    ) async throws -> String {
        let body = UpdateDraftBody(
            to: to,
            cc: cc,
            bcc: bcc,
            subject: subject,
            text: text,
            html: html,
            attachments: attachments?.map(AttachmentBody.init)
        )
        let ref: ObjectRef = try await send("PATCH", ["inboxes", inboxID, "drafts", draftID], body: body)
        return ref.id
    }

    func deleteDraft(inboxID: String, draftID: String) async throws {
        let _: ObjectRef = try await send("DELETE", ["inboxes", inboxID, "drafts", draftID])
    }

    func sendDraft(
        inboxID: String,
        draftID: String,
        idempotencyKey: String = UUID().uuidString
    ) async throws -> String {
        let ref: ObjectRef = try await send(
            "POST",
            ["inboxes", inboxID, "drafts", draftID, "send"],
            body: EmptyBody(),
            idempotencyKey: idempotencyKey
        )
        return ref.id
    }

    /// An inbound email's raw headers, lower-cased names. The inbox API doesn't return headers,
    /// but the same email ID works on the received-email endpoint, which does (checked Nov 2026).
    func receivedHeaders(emailID: String) async throws -> [String: String] {
        let email: ReceivedEmail = try await send("GET", ["emails", "receiving", emailID])
        var headers: [String: String] = [:]
        for (name, value) in email.headers ?? [:] { headers[name.lowercased()] = value.text }
        return headers
    }

    /// Fetches a signed download URL and file bytes for an email attachment (inbound or outbound).
    func downloadAttachment(emailID: String, attachmentID: String, filename: String? = nil, inbound: Bool) async throws -> (data: Data, filename: String?) {
        struct AttachmentDetail: Decodable, Sendable {
            let id: String?
            let filename: String?
            let downloadUrl: String?
            let url: String?
            let content: String?
        }

        let primaryPaths: [[String]] = inbound
            ? [["emails", "receiving", emailID, "attachments", attachmentID], ["emails", emailID, "attachments", attachmentID]]
            : [["emails", emailID, "attachments", attachmentID], ["emails", "receiving", emailID, "attachments", attachmentID]]

        var detail: AttachmentDetail?
        var lastError: Error?
        for path in primaryPaths where !emailID.isEmpty && !attachmentID.isEmpty {
            do {
                let fetched: AttachmentDetail = try await send("GET", path)
                if fetched.downloadUrl != nil || fetched.url != nil || fetched.content != nil {
                    detail = fetched
                    break
                }
            } catch {
                lastError = error
            }
        }

        // Fall back to listing the email's attachments if direct lookup didn't yield a download URL.
        if detail == nil, !emailID.isEmpty {
            let listPaths: [[String]] = inbound
                ? [["emails", "receiving", emailID, "attachments"], ["emails", emailID, "attachments"]]
                : [["emails", emailID, "attachments"], ["emails", "receiving", emailID, "attachments"]]
            for path in listPaths {
                if let page: ResendPage<AttachmentDetail> = try? await send("GET", path) {
                    if let match = page.data.first(where: { $0.id == attachmentID })
                        ?? filename.flatMap({ name in page.data.first { $0.filename == name } })
                        ?? (page.data.count == 1 ? page.data.first : nil) {
                        detail = match
                        break
                    }
                }
            }
        }

        guard let detail else {
            throw lastError ?? ResendError.invalidResponse
        }

        // If Resend returned inline base64 content directly, decode without a second network hop.
        if let base64 = detail.content, let decoded = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) {
            return (decoded, detail.filename ?? filename)
        }

        guard let rawURL = detail.downloadUrl ?? detail.url else {
            throw ResendError.invalidResponse
        }
        guard let downloadURL = Self.parseDownloadURL(rawURL) else {
            let preview = rawURL.trimmingCharacters(in: .whitespacesAndNewlines).prefix(24)
            throw ResendError.http(status: 0, message: "Unusable attachment download URL (\(preview)…)")
        }

        do {
            let (data, response) = try await session.data(for: URLRequest(url: downloadURL))
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                throw ResendError.http(status: status, message: "Attachment download returned status \(status).")
            }
            return (data, detail.filename ?? filename)
        } catch let error as URLError where error.code == .badURL {
            let scheme = downloadURL.scheme ?? "none"
            let host = downloadURL.host() ?? "none"
            throw ResendError.http(status: 0, message: "Invalid attachment URL (scheme: \(scheme), host: \(host))")
        }
    }

    /// Normalizes a presigned attachment download URL from Resend without corrupting its signature.
    private static func parseDownloadURL(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("\""), text.hasSuffix("\""), text.count >= 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("//") {
            text = "https:" + text
        } else if text.hasPrefix("/") {
            return URL(string: text, relativeTo: Self.baseURL)?.absoluteURL
        } else if !text.contains("://") {
            text = "https://" + text
        }
        let parsed = URL(string: text, encodingInvalidCharacters: false)
            ?? URL(string: text, encodingInvalidCharacters: true)
        guard let parsed,
              let scheme = parsed.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = parsed.host(), !host.isEmpty else {
            return nil
        }
        return parsed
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

    private struct EmptyBody: Encodable, Sendable {}

    private struct AttachmentBody: Encodable, Sendable {
        let filename: String
        let content: String
        let contentType: String

        private enum CodingKeys: String, CodingKey {
            case filename, content
            case contentType = "content_type"
        }

        init(_ attachment: OutgoingAttachment) {
            filename = attachment.filename
            content = attachment.data.base64EncodedString()
            contentType = attachment.contentType
        }
    }

    private struct ReplyBody: Encodable, Sendable {
        let text: String
        let html: String?
        let subject: String?
        let replyAll: Bool?
        let cc: [String]?
        let bcc: [String]?
        let attachments: [AttachmentBody]?

        private enum CodingKeys: String, CodingKey {
            case text, html, subject, cc, bcc, attachments
            case replyAll = "reply_all"
        }
    }

    private struct ForwardBody: Encodable, Sendable {
        let to: [String]
        let cc: [String]?
        let bcc: [String]?
        let text: String?
        let html: String?
        let attachments: [AttachmentBody]?
    }

    private struct CreateDraftBody: Encodable, Sendable {
        let to: [String]?
        let cc: [String]?
        let bcc: [String]?
        let subject: String?
        let text: String?
        let html: String?
        let threadId: String?
        let replyToEmailId: String?
        let attachments: [AttachmentBody]?

        private enum CodingKeys: String, CodingKey {
            case to, cc, bcc, subject, text, html, attachments
            case threadId = "thread_id"
            case replyToEmailId = "reply_to_email_id"
        }
    }

    private struct UpdateDraftBody: Encodable, Sendable {
        let to: [String]?
        let cc: [String]?
        let bcc: [String]?
        let subject: String?
        let text: String?
        let html: String?
        let attachments: [AttachmentBody]?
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
        _ method: String, _ path: [String], query: [URLQueryItem] = [], idempotencyKey: String? = nil
    ) async throws -> Response {
        try await perform(makeRequest(method, path, query: query, idempotencyKey: idempotencyKey))
    }

    private func send<Response: Decodable, Body: Encodable>(
        _ method: String, _ path: [String], query: [URLQueryItem] = [], body: Body, idempotencyKey: String? = nil
    ) async throws -> Response {
        var request = makeRequest(method, path, query: query, idempotencyKey: idempotencyKey)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return try await perform(request)
    }

    private func makeRequest(_ method: String, _ path: [String], query: [URLQueryItem], idempotencyKey: String? = nil) -> URLRequest {
        var url = path.reduce(Self.baseURL) { $0.appending(component: $1) }
        if !query.isEmpty { url.append(queryItems: query) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Resend rejects requests without a User-Agent (403, error 1010).
        request.setValue("Stacks/0.1", forHTTPHeaderField: "User-Agent")
        if let idempotencyKey { request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key") }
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
