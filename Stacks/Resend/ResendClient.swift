import Foundation

nonisolated enum ResendRequestPriority: Sendable {
    /// Interactive user actions (opening mail, archiving, replying, sending, searching, refresh).
    case user
    /// Speculative or automated work (prefetching, auto-sort, header lookups, auto-expire).
    case background
}

/// Shared adaptive rate limiter for all Resend API requests across the app.
///
/// Resend enforces a strict per-second team limit (typically 10 req/s, shared across Mac and iPhone)
/// with no burst allowance. This actor paces outgoing requests smoothly, prioritizes interactive
/// user actions ahead of background work, proactively pauses when `ratelimit-remaining` runs low,
/// and coordinates global backoff on `429` responses to eliminate thundering-herd retries.
actor ResendRateLimiter {
    static let shared = ResendRateLimiter()

    private struct Waiter {
        let id: UUID
        let priority: ResendRequestPriority
        let continuation: CheckedContinuation<Void, any Error>
    }

    private var nextAllowedAt: ContinuousClock.Instant = .now
    private var cooldownUntil: ContinuousClock.Instant = .now
    private var observedLimit: Double = 10
    private var waiters: [Waiter] = []
    private var cancelledIDs: Set<UUID> = []
    private var isDraining = false

    func acquire(priority: ResendRequestPriority) async throws {
        try Task.checkCancellation()
        let id = UUID()
        defer { cancelledIDs.remove(id) }

        try await withTaskCancellationHandler {
            try await waitForSlot(id: id, priority: priority)
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func waitForSlot(id: UUID, priority: ResendRequestPriority) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            if cancelledIDs.remove(id) != nil || Task.isCancelled {
                continuation.resume(throwing: CancellationError())
                return
            }
            waiters.append(Waiter(id: id, priority: priority, continuation: continuation))
            if !isDraining {
                isDraining = true
                Task { await self.drain() }
            }
        }
    }

    /// Updates pacing state from Resend's `ratelimit-*` / `retry-after` response headers.
    /// Returns a recommended retry delay (seconds) when `statusCode == 429`.
    func recordResponse(_ http: HTTPURLResponse, attempt: Int) -> Double? {
        if let limitHeader = http.value(forHTTPHeaderField: "ratelimit-limit"),
           let parsed = Double(limitHeader), parsed >= 1 {
            observedLimit = min(parsed, 100)
        }

        let resetSeconds = http.value(forHTTPHeaderField: "ratelimit-reset")
            .flatMap(Double.init)
            .map { max(0.1, min($0, 30)) }

        if http.statusCode == 429 {
            let retryHeader = http.value(forHTTPHeaderField: "retry-after").flatMap(Double.init)
            let baseWait = retryHeader ?? resetSeconds ?? min(pow(2.0, Double(attempt)), 8.0)
            // Add jitter so Mac and iPhone sharing one team quota don't retry in lockstep.
            let wait = max(0.5, min(baseWait, 15.0)) + Double.random(in: 0.15...0.45)
            let target = ContinuousClock.now + .milliseconds(Int(wait * 1000))
            if target > cooldownUntil { cooldownUntil = target }
            DiagnosticsLog.record(
                .warning,
                category: "Resend",
                "429 rate limited (attempt \(attempt + 1), limit=\(Int(observedLimit)), waiting \(String(format: "%.2f", wait))s)"
            )
            return wait
        }

        // Proactively pause before hitting 0 remaining so we stay inside the current 1s window.
        if let remainingHeader = http.value(forHTTPHeaderField: "ratelimit-remaining"),
           let remaining = Int(remainingHeader),
           remaining <= (observedLimit >= 4 ? 1 : 0) {
            let pause = (resetSeconds ?? 0.6) + 0.1
            let target = ContinuousClock.now + .milliseconds(Int(pause * 1000))
            if target > cooldownUntil { cooldownUntil = target }
        }

        return nil
    }

    private func cancelWaiter(_ id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
        } else {
            cancelledIDs.insert(id)
        }
    }

    private func drain() async {
        defer { isDraining = false }
        while !waiters.isEmpty {
            let now = ContinuousClock.now
            let gate = max(nextAllowedAt, cooldownUntil)
            if gate > now {
                try? await Task.sleep(until: gate, tolerance: .milliseconds(20), clock: .continuous)
                continue
            }

            guard !waiters.isEmpty else { break }
            // Always dispatch interactive user requests ahead of queued background work.
            let chosenIndex = waiters.firstIndex { $0.priority == .user } ?? 0
            let waiter = waiters.remove(at: chosenIndex)

            // Leave headroom for a second device (Mac + iPhone) sharing the team's per-second quota.
            let rate = waiter.priority == .user
                ? max(1.0, min(observedLimit * 0.6, 6.0))
                : max(1.0, min(observedLimit * 0.35, 3.5))
            nextAllowedAt = ContinuousClock.now + .milliseconds(Int((1000.0 / rate).rounded()))
            waiter.continuation.resume()
        }
    }
}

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

    func updateThread(inboxID: String, threadID: String, read: Bool? = nil, folder: Folder? = nil, priority: ResendRequestPriority = .user) async throws {
        let _: ObjectRef = try await send(
            "PATCH", ["inboxes", inboxID, "threads", threadID],
            body: ThreadUpdateBody(read: read, folder: folder),
            priority: priority
        )
    }

    /// Replaces all labels on a thread atomically. Returns the thread's labels afterwards.
    func setThreadLabels(inboxID: String, threadID: String, labelIDs: [String], priority: ResendRequestPriority = .user) async throws -> [ThreadLabel] {
        let page: ResendPage<ThreadLabel> = try await send(
            "PUT", ["inboxes", inboxID, "threads", threadID, "labels"],
            body: ThreadLabelsBody(labels: labelIDs),
            priority: priority
        )
        return page.data
    }

    /// Every message in a thread, oldest first.
    func threadEmails(inboxID: String, threadID: String, priority: ResendRequestPriority = .user) async throws -> [ThreadEmail] {
        try await paginate(["inboxes", inboxID, "threads", threadID, "emails"], maxPages: 10, priority: priority)
    }

    /// Current metadata (folder, labels, subject, read state) for a single thread, even if it has
    /// already been moved to Archive, Spam, or Trash.
    func getThread(inboxID: String, threadID: String, priority: ResendRequestPriority = .user) async throws -> ThreadDetail {
        try await send("GET", ["inboxes", inboxID, "threads", threadID], priority: priority)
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

    func listDrafts(inboxID: String, priority: ResendRequestPriority = .user) async throws -> [InboxDraft] {
        try await paginate(["inboxes", inboxID, "drafts"], maxPages: 5, priority: priority)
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
    func receivedHeaders(emailID: String, priority: ResendRequestPriority = .background) async throws -> [String: String] {
        let email: ReceivedEmail = try await send("GET", ["emails", "receiving", emailID], priority: priority)
        var headers: [String: String] = [:]
        for (name, value) in email.headers ?? [:] { headers[name.lowercased()] = value.text }
        return headers
    }

    /// Fetches the original headers, authentication results, and raw `.eml` file for an email.
    /// Inbound messages come from `GET /emails/receiving/{id}` plus the signed `raw.download_url`;
    /// outbound messages fall back to `GET /emails/{id}` since Resend only stores raw `.eml` files for received mail.
    func originalEmail(for email: ThreadEmail, priority: ResendRequestPriority = .user) async throws -> OriginalEmailData {
        if email.direction == "inbound" {
            let detail: ReceivedEmailDetail = try await send("GET", ["emails", "receiving", email.id], priority: priority)

            var rawData: Data?
            var rawText: String?
            var rawHeadersBlock: String?
            var parsedHeaders: [OriginalEmailData.HeaderEntry]?
            var rawUnavailableReason: String?

            if let rawURLString = detail.raw?.downloadUrl, !rawURLString.isEmpty {
                if let downloadURL = Self.parseDownloadURL(rawURLString) {
                    do {
                        let (data, response) = try await session.data(for: URLRequest(url: downloadURL))
                        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                            throw ResendError.http(status: status, message: "Raw email download returned status \(status).")
                        }
                        let parsed = await RawEmailParser.parse(data)
                        rawData = data
                        rawText = parsed.rawText
                        rawHeadersBlock = parsed.rawHeadersBlock
                        if !parsed.headers.isEmpty {
                            parsedHeaders = parsed.headers
                        }
                    } catch let error as URLError where error.code == .badURL {
                        let host = downloadURL.host() ?? "the raw email host"
                        rawUnavailableReason = "Couldn't reach \(host) — check if your DNS or ad blocker is blocking \(host)."
                    } catch {
                        rawUnavailableReason = "Couldn't download raw .eml file: \(error.localizedDescription)"
                    }
                } else {
                    rawUnavailableReason = "Resend returned an unusable raw download URL."
                }
            } else {
                rawUnavailableReason = "Resend didn't include a raw .eml download for this message."
            }

            let headers: [OriginalEmailData.HeaderEntry]
            if let parsedHeaders {
                headers = parsedHeaders
            } else {
                headers = Self.headerEntries(from: detail.headers)
            }

            let headerBlock = rawHeadersBlock ?? headers.map { "\($0.name): \($0.value)" }.joined(separator: "\n")
            let apiAuth = detail.authentication.flatMap { payload -> OriginalEmailData.Authentication? in
                let auth = OriginalEmailData.Authentication(spf: payload.spf, dkim: payload.dkim, dmarc: payload.dmarc)
                return auth.isEmpty ? nil : auth
            }
            let auth = apiAuth ?? RawEmailParser.parseAuthentication(from: headers)

            return OriginalEmailData(
                emailID: detail.id ?? email.id,
                direction: email.direction,
                messageID: detail.messageId ?? email.messageId,
                subject: detail.subject ?? email.subject,
                from: detail.from ?? email.from,
                to: detail.to ?? email.to,
                cc: detail.cc ?? email.cc,
                replyTo: detail.replyTo ?? email.replyTo,
                createdAt: detail.createdAt ?? email.receivedAt,
                authentication: auth,
                headers: headers,
                rawHeadersBlock: headerBlock,
                rawData: rawData,
                rawText: rawText,
                rawUnavailableReason: rawUnavailableReason,
                lastEvent: nil
            )
        } else {
            let sent: SentEmailDetail? = try? await send("GET", ["emails", email.id], priority: priority)
            let from = sent?.from ?? email.from
            let to = sent?.to ?? email.to
            let cc = sent?.cc ?? email.cc
            let replyTo = sent?.replyTo ?? email.replyTo
            let subject = sent?.subject ?? email.subject
            let createdAt = sent?.createdAt ?? email.receivedAt

            var pairs: [(String, String)] = []
            if !from.isEmpty { pairs.append(("From", from)) }
            if !to.isEmpty { pairs.append(("To", to.joined(separator: ", "))) }
            if !cc.isEmpty { pairs.append(("Cc", cc.joined(separator: ", "))) }
            if !replyTo.isEmpty { pairs.append(("Reply-To", replyTo.joined(separator: ", "))) }
            if let subject, !subject.isEmpty { pairs.append(("Subject", subject)) }
            pairs.append(("Date", createdAt.formatted(.iso8601)))
            if let messageId = email.messageId, !messageId.isEmpty { pairs.append(("Message-ID", messageId)) }
            pairs.append(("X-Resend-Email-ID", email.id))
            if let lastEvent = sent?.lastEvent, !lastEvent.isEmpty {
                pairs.append(("X-Resend-Last-Event", lastEvent))
            }

            let headers = pairs.enumerated().map { OriginalEmailData.HeaderEntry(id: $0.offset, name: $0.element.0, value: $0.element.1) }
            let headerBlock = headers.map { "\($0.name): \($0.value)" }.joined(separator: "\n")

            return OriginalEmailData(
                emailID: sent?.id ?? email.id,
                direction: email.direction,
                messageID: email.messageId,
                subject: subject,
                from: from,
                to: to,
                cc: cc,
                replyTo: replyTo,
                createdAt: createdAt,
                authentication: nil,
                headers: headers,
                rawHeadersBlock: headerBlock,
                rawData: nil,
                rawText: nil,
                rawUnavailableReason: "Resend only stores raw .eml files for received (inbound) emails.",
                lastEvent: sent?.lastEvent
            )
        }
    }

    private static func headerEntries(from raw: [String: HeaderValue]?) -> [OriginalEmailData.HeaderEntry] {
        guard let raw, !raw.isEmpty else { return [] }
        return raw
            .sorted { $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending }
            .flatMap { name, value in
                let formatted = canonicalHeaderName(name)
                return value.values.map { (formatted, $0) }
            }
            .enumerated()
            .map { OriginalEmailData.HeaderEntry(id: $0.offset, name: $0.element.0, value: $0.element.1) }
    }

    private static func canonicalHeaderName(_ name: String) -> String {
        let acronyms: Set<String> = ["id", "dkim", "spf", "dmarc", "arc", "mime", "otp", "tls", "ip", "ses", "aws"]
        return name.split(separator: "-", omittingEmptySubsequences: false).map { part in
            let lower = part.lowercased()
            if acronyms.contains(lower) { return lower.uppercased() }
            return lower.prefix(1).uppercased() + lower.dropFirst()
        }.joined(separator: "-")
    }

    // MARK: Webhooks

    struct CreatedWebhook: Decodable, Sendable {
        let id: String
        let signingSecret: String
    }

    struct WebhookSummary: Decodable, Sendable {
        let id: String
        let endpoint: String
        let events: [String]?
        let status: String?
    }

    private struct CreateWebhookBody: Encodable {
        let endpoint: String
        let events: [String]
    }

    private struct WebhookListResponse: Decodable, Sendable {
        let data: [WebhookSummary]
    }

    /// Creates a Resend webhook directly from this device so the push relay never needs the user's API key.
    func createWebhook(endpoint: String, events: [String]) async throws -> CreatedWebhook {
        try await send("POST", ["webhooks"], body: CreateWebhookBody(endpoint: endpoint, events: events))
    }

    /// Lists webhooks on the user's Resend account.
    func listWebhooks() async throws -> [WebhookSummary] {
        let page: WebhookListResponse = try await send("GET", ["webhooks"])
        return page.data
    }

    /// Removes a previously created Resend webhook.
    func deleteWebhook(id: String) async throws {
        let _: ObjectRef = try await send("DELETE", ["webhooks", id])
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
            let host = downloadURL.host() ?? "the attachment host"
            throw ResendError.http(status: 0, message: "Couldn't reach \(host) — check if your DNS or ad blocker is blocking \(host).")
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

    private struct ReceivedEmailDetail: Decodable, Sendable {
        struct RawFile: Decodable, Sendable {
            let downloadUrl: String?
            let expiresAt: String?
        }

        struct AuthenticationPayload: Decodable, Sendable {
            let spf: String?
            let dkim: String?
            let dmarc: String?

            private enum CodingKeys: String, CodingKey { case spf, dkim, dmarc }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                spf = Self.decodeStatus(from: c, forKey: .spf)
                dkim = Self.decodeStatus(from: c, forKey: .dkim)
                dmarc = Self.decodeStatus(from: c, forKey: .dmarc)
            }

            private static func decodeStatus(from c: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> String? {
                if let text = try? c.decodeIfPresent(String.self, forKey: key) { return text }
                struct Nested: Decodable { let status: String?; let result: String? }
                if let nested = try? c.decodeIfPresent(Nested.self, forKey: key) {
                    return nested.status ?? nested.result
                }
                return nil
            }
        }

        let id: String?
        let messageId: String?
        let subject: String?
        let from: String?
        let to: [String]?
        let cc: [String]?
        let replyTo: [String]?
        let createdAt: Date?
        let headers: [String: HeaderValue]?
        let authentication: AuthenticationPayload?
        let raw: RawFile?
    }

    private struct SentEmailDetail: Decodable, Sendable {
        let id: String?
        let from: String?
        let to: [String]?
        let cc: [String]?
        let replyTo: [String]?
        let subject: String?
        let createdAt: Date?
        let lastEvent: String?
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

        var values: [String] {
            switch self {
            case .one(let string): [string]
            case .many(let list): list
            case .other: []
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
        maxPages: Int = 20,
        priority: ResendRequestPriority = .user
    ) async throws -> [Item] where Item.ID == String {
        var items: [Item] = []
        var cursor: String?
        for _ in 0..<maxPages {
            var pageQuery = query + [URLQueryItem(name: "limit", value: "100")]
            if let cursor { pageQuery.append(URLQueryItem(name: "after", value: cursor)) }
            let page: ResendPage<Item> = try await send("GET", path, query: pageQuery, priority: priority)
            items += page.data
            guard page.hasMore == true, let last = page.data.last else { break }
            cursor = last.id
        }
        return items
    }

    private func send<Response: Decodable>(
        _ method: String,
        _ path: [String],
        query: [URLQueryItem] = [],
        idempotencyKey: String? = nil,
        priority: ResendRequestPriority = .user
    ) async throws -> Response {
        try await perform(makeRequest(method, path, query: query, idempotencyKey: idempotencyKey), priority: priority)
    }

    private func send<Response: Decodable, Body: Encodable>(
        _ method: String,
        _ path: [String],
        query: [URLQueryItem] = [],
        body: Body,
        idempotencyKey: String? = nil,
        priority: ResendRequestPriority = .user
    ) async throws -> Response {
        var request = makeRequest(method, path, query: query, idempotencyKey: idempotencyKey)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return try await perform(request, priority: priority)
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

    private func perform<Response: Decodable>(
        _ request: URLRequest,
        priority: ResendRequestPriority = .user,
        attempt: Int = 0
    ) async throws -> Response {
        try await ResendRateLimiter.shared.acquire(priority: priority)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ResendError.invalidResponse }

        if let retryWait = await ResendRateLimiter.shared.recordResponse(http, attempt: attempt), attempt < 4 {
            try await Task.sleep(for: .milliseconds(Int(retryWait * 1000)))
            return try await perform(request, priority: priority, attempt: attempt + 1)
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
