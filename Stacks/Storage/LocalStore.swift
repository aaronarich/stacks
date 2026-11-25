import Foundation

/// What the board looked like after the last successful refresh, so it can be shown instantly
/// at launch (and offline) while a fresh copy loads.
nonisolated struct BoardSnapshot: Codable, Sendable {
    var labels: [InboxLabel]
    var threads: [ThreadSummary]
    var savedAt: Date
}

/// A thread's messages, kept until the thread changes (a new message bumps its count and date).
nonisolated struct CachedThreadEmails: Codable, Sendable {
    var emailCount: Int
    var receivedAt: Date
    var emails: [ThreadEmail]

    func matches(_ thread: ThreadSummary) -> Bool {
        emailCount == thread.emailCount && receivedAt == thread.receivedAt
    }
}

/// JSON files on this device. Mail copies live in Caches (the system may clear them; they
/// reload from Resend). Triage memory lives in Application Support because it can't be rebuilt.
nonisolated enum LocalStore {
    // MARK: Mail cache

    static func loadInboxes() -> [Inbox] {
        read([Inbox].self, from: cacheRoot.appending(path: "inboxes.json")) ?? []
    }

    static func saveInboxes(_ inboxes: [Inbox]) {
        writer.async { write(inboxes, to: cacheRoot.appending(path: "inboxes.json")) }
    }

    static func loadBoard(inboxID: String) -> BoardSnapshot? {
        read(BoardSnapshot.self, from: cacheRoot.appending(path: "\(safe(inboxID))/board.json"))
    }

    /// Written off the main thread, in order, so acting on a card never waits on the disk.
    static func saveBoard(_ snapshot: BoardSnapshot, inboxID: String) {
        writer.async { write(snapshot, to: cacheRoot.appending(path: "\(safe(inboxID))/board.json")) }
    }

    static func loadSenderNames(inboxID: String) -> [String: String] {
        read([String: String].self, from: cacheRoot.appending(path: "\(safe(inboxID))/senders.json")) ?? [:]
    }

    static func saveSenderNames(_ names: [String: String], inboxID: String) {
        writer.async { write(names, to: cacheRoot.appending(path: "\(safe(inboxID))/senders.json")) }
    }

    private static let writer = DispatchQueue(label: "stacks.localstore.writer", qos: .utility)

    static func loadThreadEmails(inboxID: String, threadID: String) -> CachedThreadEmails? {
        read(CachedThreadEmails.self, from: threadFile(inboxID: inboxID, threadID: threadID))
    }

    static func saveThreadEmails(_ cached: CachedThreadEmails, inboxID: String, threadID: String) {
        write(cached, to: threadFile(inboxID: inboxID, threadID: threadID))
    }

    /// Deletes cached messages for threads that are no longer on the board.
    static func pruneThreadEmails(inboxID: String, keeping threadIDs: Set<String>) {
        let folder = cacheRoot.appending(path: "\(safe(inboxID))/threads")
        let keep = Set(threadIDs.map { safe($0) + ".json" })
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where !keep.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: Triage memory

    static func loadTriageMemory(inboxID: String) -> TriageMemory {
        read(TriageMemory.self, from: supportRoot.appending(path: "\(safe(inboxID))/triage.json")) ?? TriageMemory()
    }

    static func saveTriageMemory(_ memory: TriageMemory, inboxID: String) {
        writer.async { write(memory, to: supportRoot.appending(path: "\(safe(inboxID))/triage.json")) }
    }

    // MARK: Analytics

    static func loadStats(inboxID: String) -> MailStats? {
        read(MailStats.self, from: supportRoot.appending(path: "\(safe(inboxID))/stats.json"))
    }

    static func saveStats(_ stats: MailStats, inboxID: String) {
        writer.async { write(stats, to: supportRoot.appending(path: "\(safe(inboxID))/stats.json")) }
    }

    /// Removes everything Stacks stored on this device (used when disconnecting).
    static func removeAll() {
        writer.sync {
            try? FileManager.default.removeItem(at: cacheRoot)
            try? FileManager.default.removeItem(at: supportRoot)
        }
    }

    // MARK: - Plumbing

    private static let cacheRoot = URL.cachesDirectory.appending(path: "Stacks")
    private static let supportRoot = URL.applicationSupportDirectory.appending(path: "Stacks")

    private static func threadFile(inboxID: String, threadID: String) -> URL {
        cacheRoot.appending(path: "\(safe(inboxID))/threads/\(safe(threadID)).json")
    }

    /// IDs come from the server; keep only characters that can't escape the folder.
    private static func safe(_ id: String) -> String {
        String(id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
    }

    private static func read<Value: Decodable>(_ type: Value.Type, from url: URL) -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func write(_ value: some Encodable, to url: URL) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
