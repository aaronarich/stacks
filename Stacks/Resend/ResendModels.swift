import Foundation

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
