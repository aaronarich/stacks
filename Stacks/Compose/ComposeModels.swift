import Foundation

/// Whether an in-thread composer is replying to the sender, replying to everyone, or forwarding.
enum ReplyKind: String, CaseIterable, Identifiable, Hashable, Sendable {
    case reply
    case replyAll
    case forward

    var id: String { rawValue }

    var title: String {
        switch self {
        case .reply: "Reply"
        case .replyAll: "Reply All"
        case .forward: "Forward"
        }
    }

    var systemImage: String {
        switch self {
        case .reply: "arrowshape.turn.up.left"
        case .replyAll: "arrowshape.turn.up.left.2"
        case .forward: "arrowshape.turn.up.right"
        }
    }
}

/// Request sent through `AppModel` to open the inline reply composer on a specific thread.
struct ReplyRequest: Hashable {
    let id = UUID()
    let threadID: String
    let kind: ReplyKind
}

/// What populates the floating `ComposeSheet`: a brand-new message, a resumed Resend draft,
/// or a reply/forward (popped out from the Mac inline card, or opened directly on iOS).
struct ComposeSeed: Identifiable, Hashable {
    let id: UUID
    let mode: Mode

    enum Mode: Hashable {
        case new(inboxID: String?)
        case draft(InboxDraft, inboxID: String)
        case threadReply(ThreadReply)
    }

    struct ThreadReply: Hashable {
        let inboxID: String
        let threadID: String
        let email: ThreadEmail
        let kind: ReplyKind
        var to: String
        var cc: String
        var bcc: String
        var subject: String
        var body: String
        var attachments: [OutgoingAttachment]
        var draftID: String?
    }

    static func new(inboxID: String?) -> ComposeSeed {
        ComposeSeed(id: UUID(), mode: .new(inboxID: inboxID))
    }

    static func draft(_ draft: InboxDraft, inboxID: String) -> ComposeSeed {
        ComposeSeed(id: UUID(), mode: .draft(draft, inboxID: inboxID))
    }

    static func threadReply(_ reply: ThreadReply) -> ComposeSeed {
        ComposeSeed(id: UUID(), mode: .threadReply(reply))
    }
}

/// Helpers for composing email addresses, subjects, and clean HTML from plain text.
nonisolated enum ComposeFormat {
    /// Splits a comma/semicolon/newline-separated recipient string into trimmed non-empty addresses.
    static func parseAddresses(_ raw: String) -> [String] {
        raw.split { $0 == "," || $0 == ";" || $0.isNewline }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Lightweight check that every recipient looks like an email address (supports `Name <a@b.c>`).
    static func invalidAddresses(in addresses: [String]) -> [String] {
        addresses.filter { raw in
            let addr = EmailAddress(parsing: raw).address
            let parts = addr.split(separator: "@", omittingEmptySubsequences: false)
            return parts.count != 2 || parts[0].isEmpty || !parts[1].contains(".") || addr.contains(" ")
        }
    }

    /// Prefixes a subject with `Re:` or `Fwd:` unless it already starts with that prefix.
    static func prefixedSubject(_ subject: String?, kind: ReplyKind) -> String {
        let trimmed = (subject ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        switch kind {
        case .reply, .replyAll:
            if trimmed.lowercased().hasPrefix("re:") { return trimmed }
            return "Re: \(trimmed)"
        case .forward:
            if trimmed.lowercased().hasPrefix("fwd:") || trimmed.lowercased().hasPrefix("fw:") { return trimmed }
            return "Fwd: \(trimmed)"
        }
    }

    /// All non-self recipients on an email for Reply All preview (`To` + `Cc`, excluding our inbox address).
    static func replyAllRecipients(for email: ThreadEmail, myAddress: String?) -> (primary: String, cc: [String]) {
        let me = myAddress?.lowercased()
        let replyTarget = email.replyTo.first ?? email.from
        let primaryAddr = EmailAddress(parsing: replyTarget).address.lowercased()
        var seen: Set<String> = [primaryAddr]
        if let me { seen.insert(me) }

        var extra: [String] = []
        for raw in email.to + email.cc {
            let parsed = EmailAddress(parsing: raw)
            let key = parsed.address.lowercased()
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            extra.append(parsed.address)
        }
        return (replyTarget, extra)
    }

    /// Converts plain text into minimal, standards-friendly HTML paragraphs for Resend.
    static func html(fromPlainText text: String) -> String {
        let normalized = text.replacing("\r\n", with: "\n").replacing("\r", with: "\n")
        let escaped = normalized
            .replacing("&", with: "&amp;")
            .replacing("<", with: "&lt;")
            .replacing(">", with: "&gt;")
            .replacing("\"", with: "&quot;")
        let paragraphs = escaped
            .components(separatedBy: "\n\n")
            .map { block in
                let lines = block.replacing("\n", with: "<br>")
                return "<p style=\"margin:0 0 12px 0;line-height:1.5;\">\(lines)</p>"
            }
            .joined()
        return "<div style=\"font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;font-size:14px;\">\(paragraphs)</div>"
    }
}
