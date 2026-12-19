import Foundation

/// Small per-inbox settings mirrored through iCloud key-value storage so the Mac and iPhone agree:
/// lane descriptions and order, and what you've filed where. Mail itself syncs through Resend.
/// If iCloud is signed out or unavailable, reads return `nil`, writes go nowhere, and each device
/// carries on with its own local copy.
enum CloudStore {
    private static var store: NSUbiquitousKeyValueStore { .default }
    static let didChange = NSUbiquitousKeyValueStore.didChangeExternallyNotification

    /// True when the device is signed into iCloud and can use key-value storage.
    static var isAvailable: Bool {
        FileManager.default.ubiquityIdentityToken != nil
    }

    /// Asks iCloud for anything newer. Call once at launch and when the user requests a sync.
    @discardableResult
    static func start() -> Bool {
        let ok = store.synchronize()
        DiagnosticsLog.record(
            .info,
            category: "iCloud",
            "Key-value store sync started (available: \(isAvailable), ok: \(ok))"
        )
        return ok
    }

    static func handleExternalChange(_ notification: Notification) {
        let reason = notification.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
        switch reason {
        case NSUbiquitousKeyValueStoreQuotaViolationChange:
            DiagnosticsLog.record(.error, category: "iCloud", "Key-value store quota exceeded")
        case NSUbiquitousKeyValueStoreAccountChange:
            DiagnosticsLog.record(.info, category: "iCloud", "iCloud account changed")
        case NSUbiquitousKeyValueStoreInitialSyncChange:
            DiagnosticsLog.record(.info, category: "iCloud", "Initial iCloud sync completed")
        default:
            DiagnosticsLog.record(.info, category: "iCloud", "Received iCloud key-value update")
        }
    }

    static func laneSettings(inboxID: String) -> LaneSettings? {
        read(LaneSettings.self, key: "lanes.\(inboxID)")
    }

    static func setLaneSettings(_ settings: LaneSettings, inboxID: String) {
        write(settings, key: "lanes.\(inboxID)")
    }

    static func triageMemory(inboxID: String) -> TriageMemory? {
        read(TriageMemory.self, key: "triage.\(inboxID)")
    }

    static func setTriageMemory(_ memory: TriageMemory, inboxID: String) {
        write(memory, key: "triage.\(inboxID)")
    }

    static func annotations(inboxID: String) -> Annotations? {
        read(Annotations.self, key: "annotations.\(inboxID)")
    }

    static func setAnnotations(_ annotations: Annotations, inboxID: String) {
        write(annotations, key: "annotations.\(inboxID)")
    }

    static func actionRecords() -> [String: ActionRecord]? {
        read([String: ActionRecord].self, key: "actions")
    }

    static func setActionRecords(_ records: [String: ActionRecord]) {
        write(records, key: "actions")
    }

    private static func read<Value: Decodable>(_ type: Value.Type, key: String) -> Value? {
        store.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private static func write(_ value: some Encodable, key: String) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(value), data != store.data(forKey: key) else { return }
        if data.count > 60_000 {
            DiagnosticsLog.record(.warning, category: "iCloud", "Key \(key) is large (\(data.count) bytes); approaching iCloud KV store limits")
        }
        store.set(data, forKey: key)
        let ok = store.synchronize()
        DiagnosticsLog.record(.info, category: "iCloud", "Wrote \(key) (\(data.count) bytes, sync: \(ok))")
    }
}
