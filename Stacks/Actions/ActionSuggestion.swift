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
    /// Completed reminders and past events automatically drop out of the Completed stack after 30 days.
    static let completedRetention: TimeInterval = 30 * 86_400

    var suggestion: ActionSuggestion?
    /// Set once it's in Reminders or Calendar.
    var reminderID: String?
    var eventID: String?
    var addedAt: Date?
    var dismissed = false
    /// The thread's `receivedAt` when it was read; a newer message triggers a fresh read.
    var threadStamp: Date
    /// When its reminder was ticked off, here or in the Reminders app. `nil` while it's open.
    var completedAt: Date?
    /// Set when the user explicitly clears a completed item from the Completed stack.
    var clearedAt: Date?
    /// Its reminder can't be found in Reminders any more (deleted there). Kept rather than
    /// erased, so a reminder that reappears (a slow iCloud sync) comes back by itself.
    var reminderGone: Bool?
    /// Its event can't be found in Calendar any more (deleted there).
    var eventGone: Bool?
    /// Whose mail this is and what it was, so the To-Dos tab can show it after the email has
    /// left the board. Absent on records made before the tab existed.
    var inboxID: String?
    var subject: String?
    var sender: String?
    /// When this record was last changed by the user or by a Reminders/Calendar sync. Used to
    /// pick the newer copy when merging with iCloud (`CloudStore`). Optional for older records.
    var updatedAt: Date? = nil

    var isAdded: Bool { addedAt != nil }
    var isPending: Bool { suggestion != nil && !isAdded && !dismissed }

    /// Timestamp representing the latest known mutation on this record for conflict resolution.
    var syncTimestamp: Date {
        updatedAt ?? clearedAt ?? completedAt ?? addedAt ?? threadStamp
    }

    /// Whether this record belongs in iCloud key-value sync. Empty "nothing found" scan caches
    /// stay local so we don't spend iCloud KV quota on emails with no to-do.
    var isWorthSyncing: Bool {
        let now = Date.now
        if isAdded {
            if let clearedAt, now.timeIntervalSince(clearedAt) >= Self.completedRetention {
                return false
            }
            if let completedAt, clearedAt == nil, now.timeIntervalSince(completedAt) >= Self.completedRetention {
                return false
            }
            return true
        }
        if dismissed {
            return now.timeIntervalSince(syncTimestamp) < 90 * 86_400
        }
        guard let suggestion else { return false }
        return !suggestion.isPast
    }

    /// Combines this device's record with a copy from iCloud, keeping the newer state for
    /// completion, dismissal, and clearing while preserving added Reminder/Calendar links.
    func merged(with remote: ActionRecord) -> ActionRecord {
        let localWins = self.syncTimestamp >= remote.syncTimestamp
        var winner = localWins ? self : remote
        let loser = localWins ? remote : self

        // Never let a stale unadded scan wipe out a reminder or calendar event added on the other device.
        if loser.isAdded && !winner.isAdded {
            winner.reminderID = loser.reminderID
            winner.eventID = loser.eventID
            winner.addedAt = loser.addedAt
            winner.completedAt = loser.completedAt
            winner.clearedAt = loser.clearedAt
            winner.reminderGone = loser.reminderGone
            winner.eventGone = loser.eventGone
            winner.dismissed = loser.dismissed
            if loser.suggestion != nil { winner.suggestion = loser.suggestion }
        }

        if winner.suggestion == nil { winner.suggestion = loser.suggestion }
        if winner.inboxID == nil { winner.inboxID = loser.inboxID }
        if winner.subject == nil { winner.subject = loser.subject }
        if winner.sender == nil { winner.sender = loser.sender }
        if winner.threadStamp < loser.threadStamp { winner.threadStamp = loser.threadStamp }

        if let a = updatedAt, let b = remote.updatedAt {
            winner.updatedAt = max(a, b)
        } else {
            winner.updatedAt = updatedAt ?? remote.updatedAt
        }
        return winner
    }

    /// Where this sits in the To-Dos tab, or `nil` if it doesn't belong there.
    var stage: ActionStage? {
        guard let suggestion, !dismissed else { return nil }
        if reminderID != nil {
            if reminderGone == true { return nil }
            if let completedAt {
                guard clearedAt == nil, Date.now.timeIntervalSince(completedAt) < Self.completedRetention else { return nil }
                return .completed
            }
            return .todo
        }
        if eventID != nil {
            if eventGone == true { return nil }
            if suggestion.isPast {
                let finished = suggestion.end ?? suggestion.start
                guard clearedAt == nil, Date.now.timeIntervalSince(finished) < Self.completedRetention else { return nil }
                return .completed
            }
            return .event
        }
        // A suggestion nobody added before its date passed is stale, not a to-do.
        return isPending && !suggestion.isPast ? .suggested : nil
    }
}

/// The life of something to do: found in an email, added, done.
nonisolated enum ActionStage: Hashable, Sendable, CaseIterable {
    case suggested, todo, event, completed
}

/// One card in the To-Dos tab. `id` is the thread's.
nonisolated struct ActionItem: Identifiable, Hashable, Sendable {
    let id: String
    let record: ActionRecord
    let suggestion: ActionSuggestion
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
