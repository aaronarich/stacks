import Foundation

/// A dated thing an email asks of you: a bill to pay, an event to attend, or a deadline.
nonisolated struct ActionSuggestion: Codable, Hashable, Sendable {
    nonisolated enum Kind: String, Codable, Sendable, CaseIterable {
        case payment, event, deadline

        var symbol: String {
            switch self {
            case .payment: "dollarsign.circle"
            case .event: "calendar"
            case .deadline: "flag"
            }
        }

        /// Events go to Calendar; payments and deadlines become reminders.
        var goesToCalendar: Bool { self == .event }
    }

    var kind: Kind
    var title: String
    var start: Date
    var hasTime: Bool
    var end: Date?
    var amount: String?
    var location: String?
    /// "On-device model", "Claude", or "You".
    var source: String

    /// "Due Dec 3 · $142.17", "Sat, Dec 6, 7:00 PM", "Deadline Dec 1".
    var shortDescription: String {
        let date = hasTime
            ? start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
            : start.formatted(.dateTime.month(.abbreviated).day())
        switch kind {
        case .payment: return "Due \(date)" + (amount.map { " · \($0)" } ?? "")
        case .event: return date
        case .deadline: return "Deadline \(date)"
        }
    }

    var isPast: Bool {
        hasTime ? start < .now : start < Calendar.current.startOfDay(for: .now)
    }
}

/// What Stacks knows about one thread's action, saved on this device.
nonisolated struct ActionRecord: Codable, Hashable, Sendable {
    var suggestion: ActionSuggestion?
    /// Set once it's in Reminders or Calendar.
    var reminderID: String?
    var eventID: String?
    var addedAt: Date?
    var dismissed = false
    /// The thread's `receivedAt` when it was read; a newer message triggers a fresh read.
    var threadStamp: Date

    var isAdded: Bool { addedAt != nil }
    var isPending: Bool { suggestion != nil && !isAdded && !dismissed }
}

/// `stacks://thread/<inboxID>/<threadID>` opens that email in Stacks.
nonisolated enum DeepLink {
    static let scheme = "stacks"

    static func url(inboxID: String, threadID: String) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "thread"
        components.path = "/\(inboxID)/\(threadID)"
        return components.url!
    }

    static func parse(_ url: URL) -> (inboxID: String, threadID: String)? {
        guard url.scheme?.lowercased() == scheme, url.host()?.lowercased() == "thread" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        return (parts[0], parts[1])
    }
}
