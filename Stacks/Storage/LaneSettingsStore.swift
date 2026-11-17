import Foundation

/// Lane details that Resend labels can't hold: the description the AI sorts by, and column order.
/// Keyed by label ID. Saved on this device and mirrored through iCloud (`CloudStore`).
nonisolated struct LaneSettings: Codable, Hashable, Sendable {
    var descriptions: [String: String] = [:]
    var order: [String] = []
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
        if result != remote || remote.modifiedAt == nil { result.modifiedAt = .now }
        return result
    }
}

enum LaneSettingsStore {
    private static func key(_ inboxID: String) -> String { "laneSettings.\(inboxID)" }

    static func load(inboxID: String) -> LaneSettings {
        guard let data = UserDefaults.standard.data(forKey: key(inboxID)),
              let settings = try? JSONDecoder().decode(LaneSettings.self, from: data) else { return LaneSettings() }
        return settings
    }

    static func save(_ settings: LaneSettings, inboxID: String) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: key(inboxID))
    }
}
