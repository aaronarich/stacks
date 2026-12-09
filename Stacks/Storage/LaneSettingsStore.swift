import Foundation

/// Lane details that Resend labels can't hold: the description the AI sorts by, and column order.
/// Keyed by label ID. Saved on this device and mirrored through iCloud (`CloudStore`).
/// A lane's clean-up rule: mail that has sat there longer than `days` is moved to Trash.
nonisolated struct LaneExpiry: Codable, Hashable, Sendable {
    static let choices = [3, 7, 14, 30, 60, 90]

    var days: Int
    /// Only clear out mail that was never opened; anything you've read stays.
    var unreadOnly = false
}

nonisolated struct LaneSettings: Codable, Hashable, Sendable {
    var descriptions: [String: String] = [:]
    var order: [String] = []
    /// Lanes that clean themselves up. Optional so settings saved before this existed still load.
    var expiry: [String: LaneExpiry]?
    /// Lane IDs whose incoming mail should trigger a local notification. Optional for backwards
    /// compatibility; defaults to empty (no stack notifies until explicitly enabled).
    var notifyLanes: Set<String>?
    /// Whether mail that stays in Inbox after triage should trigger a notification. Defaults to off.
    var notifyInbox: Bool?
    /// Exact email addresses (`alice@example.com`) or domains (`@example.com`) that always notify,
    /// regardless of which stack the message lands in.
    var vipSenders: [String]?
    /// Exact email addresses or domains that never fire regular mail notifications, even in a
    /// notification-enabled stack.
    var mutedSenders: [String]?
    /// When you last changed these. The newer copy wins between devices. `nil` for settings
    /// saved before syncing existed.
    var modifiedAt: Date?

    /// Combines this device's settings with iCloud's.
    func merged(with remote: LaneSettings) -> LaneSettings {
        if let modifiedAt, let theirs = remote.modifiedAt {
            return theirs > modifiedAt ? remote : self
        }
        if modifiedAt != nil { return self }
        // First sync on this device: take iCloud's, but keep anything written here that iCloud lacks.
        var result = remote
        for (id, text) in descriptions where !text.isEmpty && (result.descriptions[id] ?? "").isEmpty {
            result.descriptions[id] = text
        }
        result.order += order.filter { !result.order.contains($0) }
        result.expiry = (expiry ?? [:]).merging(result.expiry ?? [:]) { _, theirs in theirs }
        if result.notifyLanes == nil, let localNotify = notifyLanes {
            result.notifyLanes = localNotify
        }
        if result.notifyInbox == nil, let localInboxNotify = notifyInbox {
            result.notifyInbox = localInboxNotify
        }
        if result.vipSenders == nil, let localVIP = vipSenders {
            result.vipSenders = localVIP
        }
        if result.mutedSenders == nil, let localMuted = mutedSenders {
            result.mutedSenders = localMuted
        }
        if result != remote || remote.modifiedAt == nil { result.modifiedAt = .now }
        return result
    }

    /// Normalizes a user-entered sender rule (`alice@example.com`, `@example.com`, or `example.com`).
    /// Returns `nil` when the text isn't a plausible email address or domain.
    static func normalizeSenderRule(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        if trimmed.hasPrefix("@") {
            let domain = String(trimmed.dropFirst())
            guard domain.contains("."), !domain.hasPrefix("."), !domain.hasSuffix(".") else { return nil }
            return "@\(domain)"
        }
        if trimmed.contains("@") {
            let parts = trimmed.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
                  !parts[1].hasPrefix("."), !parts[1].hasSuffix(".") else { return nil }
            return trimmed
        }
        // Bare domain like `example.com` -> `@example.com`.
        guard trimmed.contains("."), !trimmed.hasPrefix("."), !trimmed.hasSuffix(".") else { return nil }
        return "@\(trimmed)"
    }

    /// True if `address` matches any exact email or `@domain` rule (including subdomains).
    static func senderMatches(_ address: String, rules: [String]) -> Bool {
        let normalized = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        let atIndex = normalized.lastIndex(of: "@")
        let domain = atIndex.map { String(normalized[normalized.index(after: $0)...]) } ?? ""
        for rule in rules {
            let r = rule.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !r.isEmpty else { continue }
            if r.hasPrefix("@") {
                let targetDomain = String(r.dropFirst())
                if domain == targetDomain || domain.hasSuffix(".\(targetDomain)") {
                    return true
                }
            } else if normalized == r {
                return true
            }
        }
        return false
    }
}

enum LaneSettingsStore {
    private static var cache: [String: LaneSettings] = [:]
    private static func key(_ inboxID: String) -> String { "laneSettings.\(inboxID)" }

    static func load(inboxID: String) -> LaneSettings {
        if let cached = cache[inboxID] { return cached }
        let loaded: LaneSettings
        if let data = UserDefaults.standard.data(forKey: key(inboxID)),
           let settings = try? JSONDecoder().decode(LaneSettings.self, from: data) {
            loaded = settings
        } else {
            loaded = LaneSettings()
        }
        cache[inboxID] = loaded
        return loaded
    }

    static func save(_ settings: LaneSettings, inboxID: String) {
        cache[inboxID] = settings
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: key(inboxID))
    }
}
