import Foundation
import UniformTypeIdentifiers

// Shapes from Resend's Inbox API reference (https://resend.com/docs/api-reference/inboxes).
// Keys arrive in snake_case; the decoder converts them.

nonisolated struct ResendPage<Item: Decodable & Sendable>: Decodable, Sendable {
    let data: [Item]
    let hasMore: Bool?
}

nonisolated struct Inbox: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String?
    let emailAddress: String
    let unread: Int
    let lastReceived: Date?

    var displayName: String {
        if let name, !name.isEmpty { return name }
        return emailAddress
    }
}

nonisolated enum Folder: String, Codable, Hashable, Sendable, CaseIterable {
    case inbox, archive, spam, trash, sent

    var title: String {
        switch self {
        case .inbox: "Inbox"
        case .archive: "Archive"
        case .spam: "Spam"
        case .trash: "Trash"
        case .sent: "Sent"
        }
    }

    var systemImage: String {
        switch self {
        case .inbox: "tray"
        case .archive: "archivebox"
        case .spam: "xmark.bin"
        case .trash: "trash"
        case .sent: "paperplane"
        }
    }
}

/// A label as it appears on a thread (no timestamp).
nonisolated struct ThreadLabel: Codable, Hashable, Sendable {
    let id: String
    let name: String
    let color: String
}

/// A label as listed for an inbox.
nonisolated struct InboxLabel: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let color: String
    let createdAt: Date

    var asThreadLabel: ThreadLabel { ThreadLabel(id: id, name: name, color: color) }
}

/// One row from List threads / Search threads. Encodable so the board can be cached on disk.
nonisolated struct ThreadSummary: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let subject: String?
    let from: String?
    let to: [String]
    var labels: [ThreadLabel]
    let emailCount: Int
    let hasAttachment: Bool
    var read: Bool
    let receivedAt: Date
    var folder: Folder

    var sender: EmailAddress? { from.map(EmailAddress.init(parsing:)) }

    private enum CodingKeys: String, CodingKey {
        case id, subject, from, to, labels, emailCount, hasAttachment, read, receivedAt, folder
    }

    init(
        id: String,
        subject: String?,
        from: String?,
        to: [String],
        labels: [ThreadLabel],
        emailCount: Int,
        hasAttachment: Bool,
        read: Bool,
        receivedAt: Date,
        folder: Folder
    ) {
        self.id = id
        self.subject = subject
        self.from = from
        self.to = to
        self.labels = labels
        self.emailCount = emailCount
        self.hasAttachment = hasAttachment
        self.read = read
        self.receivedAt = receivedAt
        self.folder = folder
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        subject = try c.decodeIfPresent(String.self, forKey: .subject)
        from = try c.decodeIfPresent(String.self, forKey: .from)
        to = try c.decodeIfPresent([String].self, forKey: .to) ?? []
        labels = try c.decodeIfPresent([ThreadLabel].self, forKey: .labels) ?? []
        emailCount = try c.decodeIfPresent(Int.self, forKey: .emailCount) ?? 1
        hasAttachment = try c.decodeIfPresent(Bool.self, forKey: .hasAttachment) ?? false
        read = try c.decodeIfPresent(Bool.self, forKey: .read) ?? true
        receivedAt = try c.decode(Date.self, forKey: .receivedAt)
        folder = try c.decodeIfPresent(Folder.self, forKey: .folder) ?? .inbox
    }
}

/// Response from `GET /inboxes/{id}/threads/{thread_id}` — gives a thread's current folder,
/// labels, subject, and read state even after it has been moved off the Inbox board.
nonisolated struct ThreadDetail: Decodable, Sendable {
    let id: String
    let subject: String?
    let labels: [ThreadLabel]
    let read: Bool
    let folder: Folder

    private enum CodingKeys: String, CodingKey {
        case id, subject, labels, read, folder
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        subject = try c.decodeIfPresent(String.self, forKey: .subject)
        labels = try c.decodeIfPresent([ThreadLabel].self, forKey: .labels) ?? []
        read = try c.decodeIfPresent(Bool.self, forKey: .read) ?? true
        folder = try c.decodeIfPresent(Folder.self, forKey: .folder) ?? .inbox
    }
}

/// A single message from List thread emails / Get thread email.
nonisolated struct ThreadEmail: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let direction: String
    let from: String
    let to: [String]
    let cc: [String]
    let replyTo: [String]
    let subject: String?
    let messageId: String?
    let html: String?
    let text: String?
    let attachments: [Attachment]
    let read: Bool
    let receivedAt: Date

    private enum CodingKeys: String, CodingKey {
        case id, direction, from, to, cc, replyTo, subject, messageId, html, text, attachments, read, receivedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        direction = try c.decodeIfPresent(String.self, forKey: .direction) ?? "inbound"
        from = try c.decodeIfPresent(String.self, forKey: .from) ?? ""
        to = try c.decodeIfPresent([String].self, forKey: .to) ?? []
        cc = try c.decodeIfPresent([String].self, forKey: .cc) ?? []
        replyTo = try c.decodeIfPresent([String].self, forKey: .replyTo) ?? []
        subject = try c.decodeIfPresent(String.self, forKey: .subject)
        messageId = try c.decodeIfPresent(String.self, forKey: .messageId)
        html = try c.decodeIfPresent(String.self, forKey: .html)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        attachments = try c.decodeIfPresent([Attachment].self, forKey: .attachments) ?? []
        read = try c.decodeIfPresent(Bool.self, forKey: .read) ?? true
        receivedAt = try c.decode(Date.self, forKey: .receivedAt)
    }

    nonisolated struct Attachment: Codable, Hashable, Sendable {
        let id: String
        let filename: String?
        let size: Int?
    }

    var sender: EmailAddress { EmailAddress(parsing: from) }

    var snippet: String {
        let source = text ?? html.map(Self.stripTags) ?? ""
        let collapsed = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(collapsed.prefix(160))
    }

    private static func stripTags(_ html: String) -> String {
        html.replacing(#/<[^>]+>/#, with: " ")
    }
}

/// Parses `Name <address@example.com>` or a bare address.
nonisolated struct EmailAddress: Hashable, Sendable {
    let name: String?
    let address: String

    init(parsing raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if let open = trimmed.lastIndex(of: "<"), let close = trimmed.lastIndex(of: ">"), open < close {
            address = String(trimmed[trimmed.index(after: open)..<close])
            let rawName = trimmed[..<open]
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            name = rawName.isEmpty ? nil : rawName
        } else {
            address = trimmed
            name = nil
        }
    }

    var displayName: String { name ?? address }
}

/// An unsent draft stored in a Resend Inbox (`/inboxes/{id}/drafts`).
nonisolated struct InboxDraft: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let type: String
    let to: [String]
    let cc: [String]
    let bcc: [String]
    let subject: String?
    let serverSnippet: String?
    let html: String?
    let text: String?
    let threadId: String?
    let replyToEmailId: String?
    let createdAt: Date?
    let updatedAt: Date?
    let attachments: [Attachment]

    nonisolated struct Attachment: Codable, Hashable, Sendable {
        let id: String?
        let filename: String?
        let contentType: String?
        let size: Int?

        init(id: String? = nil, filename: String? = nil, contentType: String? = nil, size: Int? = nil) {
            self.id = id
            self.filename = filename
            self.contentType = contentType
            self.size = size
        }

        private enum CodingKeys: String, CodingKey {
            case id, filename, contentType, size
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try? c.decodeIfPresent(String.self, forKey: .id)
            filename = try? c.decodeIfPresent(String.self, forKey: .filename)
            contentType = try? c.decodeIfPresent(String.self, forKey: .contentType)
            size = try? c.decodeIfPresent(Int.self, forKey: .size)
        }
    }

    init(
        id: String,
        type: String = "standalone",
        to: [String] = [],
        cc: [String] = [],
        bcc: [String] = [],
        subject: String? = nil,
        serverSnippet: String? = nil,
        html: String? = nil,
        text: String? = nil,
        threadId: String? = nil,
        replyToEmailId: String? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil,
        attachments: [Attachment] = []
    ) {
        self.id = id
        self.type = type
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.serverSnippet = serverSnippet
        self.html = html
        self.text = text
        self.threadId = threadId
        self.replyToEmailId = replyToEmailId
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.attachments = attachments
    }

    private enum CodingKeys: String, CodingKey {
        case id, type, to, cc, bcc, subject, html, text, threadId, replyToEmailId, createdAt, updatedAt, attachments
        case serverSnippet = "snippet"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? "standalone"
        to = Self.decodeAddresses(from: c, forKey: .to)
        cc = Self.decodeAddresses(from: c, forKey: .cc)
        bcc = Self.decodeAddresses(from: c, forKey: .bcc)
        subject = try? c.decodeIfPresent(String.self, forKey: .subject)
        serverSnippet = try? c.decodeIfPresent(String.self, forKey: .serverSnippet)
        html = try? c.decodeIfPresent(String.self, forKey: .html)
        text = try? c.decodeIfPresent(String.self, forKey: .text)
        threadId = try? c.decodeIfPresent(String.self, forKey: .threadId)
        replyToEmailId = try? c.decodeIfPresent(String.self, forKey: .replyToEmailId)
        createdAt = try? c.decodeIfPresent(Date.self, forKey: .createdAt)
        updatedAt = try? c.decodeIfPresent(Date.self, forKey: .updatedAt)
        attachments = (try? c.decodeIfPresent([Attachment].self, forKey: .attachments)) ?? []
    }

    private static func decodeAddresses(from container: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> [String] {
        if let list = try? container.decodeIfPresent([String].self, forKey: key) { return list }
        if let single = try? container.decodeIfPresent(String.self, forKey: key), !single.isEmpty { return [single] }
        return []
    }

    var isReply: Bool { type == "reply" || threadId != nil }

    var snippet: String {
        if let serverSnippet, !serverSnippet.isEmpty { return serverSnippet }
        let source = text ?? html?.replacing(#/<[^>]+>/#, with: " ") ?? ""
        let collapsed = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(collapsed.prefix(160))
    }

    /// Plain-text body for editing. Falls back to readable text from `html` for drafts authored
    /// in Resend's web dashboard (which may store HTML without a separate plain-text copy).
    var editableBody: String {
        if let text, !text.isEmpty { return text }
        guard let html, !html.isEmpty else { return "" }
        return html
            .replacing(#/(?i)<br\s*/?>/#, with: "\n")
            .replacing(#/(?i)</p>\s*<p[^>]*>/#, with: "\n\n")
            .replacing(#/(?i)</div>\s*<div[^>]*>/#, with: "\n")
            .replacing(#/<[^>]+>/#, with: "")
            .replacing("&nbsp;", with: " ")
            .replacing("&amp;", with: "&")
            .replacing("&lt;", with: "<")
            .replacing("&gt;", with: ">")
            .replacing("&quot;", with: "\"")
            .replacing("&#39;", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A local file attached to an outgoing message or draft, encoded as base64 for Resend.
nonisolated struct OutgoingAttachment: Identifiable, Hashable, Sendable {
    static let maxTotalBytes = 25 * 1024 * 1024

    let id: UUID
    let filename: String
    let contentType: String
    let data: Data

    init(id: UUID = UUID(), filename: String, contentType: String, data: Data) {
        self.id = id
        self.filename = filename
        self.contentType = contentType
        self.data = data
    }

    var size: Int { data.count }

    static func load(from url: URL) throws -> OutgoingAttachment {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let filename = url.lastPathComponent.isEmpty ? "attachment" : url.lastPathComponent
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return OutgoingAttachment(filename: filename, contentType: mime, data: data)
    }
}

/// Full original email inspection data: Resend metadata, authentication verdicts, parsed headers,
/// and the raw RFC 5322 `.eml` file when available.
nonisolated struct OriginalEmailData: Sendable {
    struct HeaderEntry: Identifiable, Hashable, Sendable {
        let id: Int
        let name: String
        let value: String
    }

    struct Authentication: Hashable, Sendable {
        let spf: String?
        let dkim: String?
        let dmarc: String?

        var isEmpty: Bool { spf == nil && dkim == nil && dmarc == nil }
    }

    let emailID: String
    let direction: String
    let messageID: String?
    let subject: String?
    let from: String?
    let to: [String]
    let cc: [String]
    let replyTo: [String]
    let createdAt: Date?
    let authentication: Authentication?
    /// Parsed header entries in wire order when a raw `.eml` file was fetched, or sorted from Resend's header map.
    let headers: [HeaderEntry]
    /// Verbatim RFC 5322 header block (or formatted `Name: Value` lines when no raw `.eml` exists).
    let rawHeadersBlock: String
    /// Raw RFC 5322 `.eml` file bytes when Resend provides `raw.download_url`.
    let rawData: Data?
    /// Decoded raw `.eml` file text.
    let rawText: String?
    /// Plain explanation when the raw `.eml` file is unavailable (e.g., outbound email or fetch failure).
    let rawUnavailableReason: String?
    /// Last delivery event for outbound emails from `GET /emails/{id}`.
    let lastEvent: String?
}

/// Splits a raw RFC 5322 `.eml` file into unfolded headers (keeping wire order and original casing)
/// and full text off the main thread so large attachments never stall scrolling or UI updates.
nonisolated enum RawEmailParser {
    struct Parsed: Sendable {
        let rawText: String
        let rawHeadersBlock: String
        let headers: [OriginalEmailData.HeaderEntry]
    }

    @concurrent
    static func parse(_ data: Data) async -> Parsed {
        let crlf = data.range(of: Data("\r\n\r\n".utf8))
        let lf = data.range(of: Data("\n\n".utf8))
        let separator: Range<Data.Index>? = switch (crlf, lf) {
        case let (a?, b?): a.lowerBound <= b.lowerBound ? a : b
        case let (a?, nil): a
        case let (nil, b?): b
        default: nil
        }

        let headerData = separator.map { Data(data[data.startIndex..<$0.lowerBound]) } ?? data
        let rawHeadersBlock = decodeText(headerData)
        let rawText = decodeText(data)

        var entries: [(name: String, value: String)] = []
        for rawLine in rawHeadersBlock.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if line.isEmpty { continue }
            if (line.first == " " || line.first == "\t"), !entries.isEmpty {
                let continuation = line.trimmingCharacters(in: .whitespaces)
                if !continuation.isEmpty {
                    entries[entries.count - 1].value += " " + continuation
                }
            } else if let colon = line.firstIndex(of: ":") {
                let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                if !name.isEmpty {
                    entries.append((name, value))
                }
            }
        }

        let headers = entries.enumerated().map { index, pair in
            OriginalEmailData.HeaderEntry(id: index, name: pair.name, value: pair.value)
        }
        return Parsed(rawText: rawText, rawHeadersBlock: rawHeadersBlock, headers: headers)
    }

    /// Extracts SPF/DKIM/DMARC verdicts from `Authentication-Results` headers when Resend doesn't
    /// populate a structured `authentication` block.
    static func parseAuthentication(from headers: [OriginalEmailData.HeaderEntry]) -> OriginalEmailData.Authentication? {
        let authValues = headers
            .filter { $0.name.caseInsensitiveCompare("Authentication-Results") == .orderedSame }
            .map(\.value)
        guard !authValues.isEmpty else { return nil }
        let combined = authValues.joined(separator: "; ")

        func extract(_ mechanism: String) -> String? {
            guard let regex = try? Regex("(?i)\\b\(mechanism)=([a-z0-9_-]+)"),
                  let match = combined.firstMatch(of: regex),
                  match.output.count > 1,
                  let range = match.output[1].range else { return nil }
            return String(combined[range]).lowercased()
        }

        let auth = OriginalEmailData.Authentication(
            spf: extract("spf"),
            dkim: extract("dkim"),
            dmarc: extract("dmarc")
        )
        return auth.isEmpty ? nil : auth
    }

    private static func decodeText(_ data: Data) -> String {
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        if let latin1 = String(data: data, encoding: .isoLatin1) { return latin1 }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Decoding helpers

nonisolated enum ResendDate {
    /// Resend documents ISO 8601 with fractional seconds and a `Z` suffix. Be lenient about
    /// microsecond precision, `+00:00` offsets, and a space instead of `T`.
    static func parse(_ string: String) -> Date? {
        var value = string
        if value.count > 10, value[value.index(value.startIndex, offsetBy: 10)] == " " {
            value.replaceSubrange(value.index(value.startIndex, offsetBy: 10)...value.index(value.startIndex, offsetBy: 10), with: "T")
        }
        value = value.replacing(#/\.(\d{3})\d+/#) { ".\($0.output.1)" }
        if value.wholeMatch(of: #/.*[+-]\d{2}/#) != nil { value += ":00" }

        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value) { return date }
        return try? Date.ISO8601FormatStyle().parse(value)
    }
}
