import Foundation

/// Threads you merged into one conversation. Resend has no merge, so this lives in Stacks:
/// the board shows one card for the group and the reader shows every member's emails together.
nonisolated struct MergeGroup: Codable, Hashable, Identifiable, Sendable {
    let id: String
    var threadIDs: [String]
}

nonisolated struct NoteAttachment: Codable, Hashable, Identifiable, Sendable {
    let id: String
    var filename: String
    var size: Int

    /// The name the file is stored under (see `NoteFiles`).
    var storedName: String { "\(id)-\(filename)" }
}

/// A note you wrote on a thread. Never sent anywhere; only you see it.
nonisolated struct ThreadNote: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let threadID: String
    var text: String
    var attachments: [NoteAttachment]
    let createdAt: Date
    var modifiedAt: Date
    /// Cached sender, subject, and owning inbox so a note stays tied to its email even after the
    /// thread is archived off the board or viewed across restarts in All Inboxes mode.
    var sender: String? = nil
    var subject: String? = nil
    var inboxID: String? = nil
}

/// Everything you've added on top of one inbox's mail: merges and notes. Saved on this device
/// and mirrored through iCloud (`CloudStore`); attachment files are stored separately (`NoteFiles`).
nonisolated struct Annotations: Codable, Hashable, Sendable {
    var merges: [MergeGroup] = []
    /// When merges last changed here. Between devices the newer list wins.
    var mergesModifiedAt: Date?
    var notes: [ThreadNote] = []
    /// Deleted note IDs and when, so a deletion on one device isn't undone by the other's copy.
    var deletedNotes: [String: Date] = [:]

    func group(containing threadID: String) -> MergeGroup? {
        merges.first { $0.threadIDs.contains(threadID) }
    }

    /// Combines this device's copy with iCloud's.
    func merged(with remote: Annotations) -> Annotations {
        var result = self
        if (remote.mergesModifiedAt ?? .distantPast) > (mergesModifiedAt ?? .distantPast) {
            result.merges = remote.merges
            result.mergesModifiedAt = remote.mergesModifiedAt
        }

        result.deletedNotes.merge(remote.deletedNotes) { max($0, $1) }
        // Tombstones only need to outlive the other device's next sync.
        let cutoff = Date.now.addingTimeInterval(-180 * 86_400)
        result.deletedNotes = result.deletedNotes.filter { $0.value > cutoff }

        var byID: [String: ThreadNote] = [:]
        for note in notes + remote.notes where result.deletedNotes[note.id] == nil {
            if let existing = byID[note.id], existing.modifiedAt >= note.modifiedAt { continue }
            byID[note.id] = note
        }
        result.notes = byID.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        return result
    }
}

/// Where annotations are kept on this device. Separate from `LocalStore` because disconnecting
/// clears the mail cache, and your notes shouldn't go with it.
nonisolated enum AnnotationStore {
    static let root = URL.applicationSupportDirectory.appending(path: "StacksUserData")

    private static func file(_ inboxID: String) -> URL {
        let safe = String(inboxID.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        return root.appending(path: "\(safe)/annotations.json")
    }

    static func load(inboxID: String) -> Annotations {
        guard let data = try? Data(contentsOf: file(inboxID)),
              let value = try? JSONDecoder().decode(Annotations.self, from: data) else { return Annotations() }
        return value
    }

    static func save(_ annotations: Annotations, inboxID: String) {
        guard let data = try? JSONEncoder().encode(annotations) else { return }
        let url = file(inboxID)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
