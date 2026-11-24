import Foundation

/// The counts behind the Analytics tab: mail that came in, and what the sorter did with it.
///
/// Kept per thread rather than as running totals, so sorting a thread again (or undoing a
/// sort) replaces its record instead of counting it twice. Saved on this device only; each
/// device counts what it saw from the day it started counting.
nonisolated struct MailStats: Codable, Hashable, Sendable {
    /// Who made a sorting call. Stored by its own names, not `TriageDecision.Source`'s
    /// display text, so rewording the UI can't break saved counts.
    enum Sorter: String, Codable, Sendable, CaseIterable {
        /// No model: this sender's mail already had a home (your filing, or where their mail sits).
        case knownSender
        case onDevice
        case claude

        init(_ source: TriageDecision.Source) {
            switch source {
            case .history: self = .knownSender
            case .onDevice: self = .onDevice
            case .claude: self = .claude
            }
        }

        var title: String {
            switch self {
            case .knownSender: "Known sender"
            case .onDevice: "On-device AI"
            case .claude: "Claude"
            }
        }
    }

    enum Outcome: String, Codable, Sendable {
        /// Filed into a lane.
        case lane
        /// Sent to Spam.
        case spam
        /// Read, but not sure enough to move: left in Inbox.
        case stayed
    }

    struct SortRecord: Codable, Hashable, Sendable {
        let date: Date
        let sorter: Sorter
        let outcome: Outcome
        /// The lane it was filed into, so the New tab can tell the sorter's filing from a move
        /// you made afterwards. Missing on records saved before this was kept.
        var laneID: String? = nil

        var moved: Bool { outcome != .stayed }
    }

    private static let keptFor: TimeInterval = 400 * 86_400

    /// When this device started counting. Mail that arrived before it isn't new mail.
    var since: Date
    /// Threads that came in, and when.
    var arrivals: [String: Date] = [:]
    /// The sorter's latest call on each thread it read.
    var sorts: [String: SortRecord] = [:]

    init(since: Date = .now) {
        self.since = since
    }

    /// Counts threads that arrived since counting began and haven't been counted. A reply to a
    /// conversation that was already counted doesn't count again. Returns whether anything changed.
    mutating func noteArrivals(_ threads: [ThreadSummary]) -> Bool {
        var changed = false
        for thread in threads where thread.receivedAt >= since && arrivals[thread.id] == nil {
            arrivals[thread.id] = thread.receivedAt
            changed = true
        }
        let cutoff = Date.now.addingTimeInterval(-Self.keptFor)
        if arrivals.values.contains(where: { $0 < cutoff }) || sorts.values.contains(where: { $0.date < cutoff }) {
            arrivals = arrivals.filter { $0.value >= cutoff }
            sorts = sorts.filter { $0.value.date >= cutoff }
            changed = true
        }
        return changed
    }
}
