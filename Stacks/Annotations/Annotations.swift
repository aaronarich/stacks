import Foundation

/// Threads you merged into one conversation. Resend has no merge, so this lives in Stacks:
/// the board shows one card for the group and the reader shows every member's emails together.
nonisolated struct MergeGroup: Codable, Hashable, Identifiable, Sendable {
    let id: String
    var threadIDs: [String]
    /// When this group was created or last modified; optional for backwards compatibility with
    /// older iCloud records.
    var modifiedAt: Date? = nil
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
    /// When merges last changed here. Kept for backwards compatibility with older app versions.
    var mergesModifiedAt: Date?
    /// Deleted/unmerged group IDs and when, so unmerging on one device isn't undone by another
    /// device's cached copy and concurrent merges on two devices combine without clobbering.
    var deletedMerges: [String: Date] = [:]
    var notes: [ThreadNote] = []
    /// Deleted note IDs and when, so a deletion on one device isn't undone by the other's copy.
    var deletedNotes: [String: Date] = [:]

    private enum CodingKeys: String, CodingKey {
        case merges, mergesModifiedAt, deletedMerges, notes, deletedNotes
    }

    init(
        merges: [MergeGroup] = [],
        mergesModifiedAt: Date? = nil,
        deletedMerges: [String: Date] = [:],
        notes: [ThreadNote] = [],
        deletedNotes: [String: Date] = [:]
    ) {
        self.merges = merges
        self.mergesModifiedAt = mergesModifiedAt
        self.deletedMerges = deletedMerges
        self.notes = notes
        self.deletedNotes = deletedNotes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        merges = try c.decodeIfPresent([MergeGroup].self, forKey: .merges) ?? []
        mergesModifiedAt = try c.decodeIfPresent(Date.self, forKey: .mergesModifiedAt)
        deletedMerges = try c.decodeIfPresent([String: Date].self, forKey: .deletedMerges) ?? [:]
        notes = try c.decodeIfPresent([ThreadNote].self, forKey: .notes) ?? []
        deletedNotes = try c.decodeIfPresent([String: Date].self, forKey: .deletedNotes) ?? [:]
    }

    func group(containing threadID: String) -> MergeGroup? {
        merges.first { $0.threadIDs.contains(threadID) }
    }

    /// Combines this device's copy with another copy (from iCloud or another inbox).
    func merged(with remote: Annotations) -> Annotations {
        var result = self
        let cutoff = Date.now.addingTimeInterval(-180 * 86_400)

        result.deletedMerges.merge(remote.deletedMerges) { max($0, $1) }
        result.deletedMerges = result.deletedMerges.filter { $0.value > cutoff }

        let usesPerGroupTracking = !result.deletedMerges.isEmpty
            || merges.contains { $0.modifiedAt != nil }
            || remote.merges.contains { $0.modifiedAt != nil }

        if usesPerGroupTracking {
            let localFallbackDate = mergesModifiedAt ?? .distantPast
            let remoteFallbackDate = remote.mergesModifiedAt ?? .distantPast
            var byID: [String: (group: MergeGroup, date: Date)] = [:]

            for group in merges {
                let date = group.modifiedAt ?? localFallbackDate
                if let deletedAt = result.deletedMerges[group.id], deletedAt >= date { continue }
                byID[group.id] = (group, date)
            }
            for group in remote.merges {
                let date = group.modifiedAt ?? remoteFallbackDate
                if let deletedAt = result.deletedMerges[group.id], deletedAt >= date { continue }
                if let existing = byID[group.id], existing.date >= date { continue }
                byID[group.id] = (group, date)
            }

            // If two different groups claim the same thread, keep the newer group so no thread
            // ever belongs to two merge groups at once.
            var claimedThreads = Set<String>()
            var resolved: [MergeGroup] = []
            for entry in byID.values.sorted(by: { ($0.date, $0.group.id) > ($1.date, $1.group.id) }) {
                guard !entry.group.threadIDs.contains(where: { claimedThreads.contains($0) }) else { continue }
                claimedThreads.formUnion(entry.group.threadIDs)
                resolved.append(entry.group)
            }
            result.merges = resolved.sorted { ($0.modifiedAt ?? .distantPast, $0.id) < ($1.modifiedAt ?? .distantPast, $1.id) }
            if let remoteDate = remote.mergesModifiedAt {
                result.mergesModifiedAt = max(mergesModifiedAt ?? .distantPast, remoteDate)
            }
        } else if (remote.mergesModifiedAt ?? .distantPast) > (mergesModifiedAt ?? .distantPast) {
            result.merges = remote.merges
            result.mergesModifiedAt = remote.mergesModifiedAt
        }

        result.deletedNotes.merge(remote.deletedNotes) { max($0, $1) }
        // Tombstones only need to outlive the other device's next sync.
        result.deletedNotes = result.deletedNotes.filter { $0.value > cutoff }

        var byID: [String: ThreadNote] = [:]
        for note in notes + remote.notes where result.deletedNotes[note.id] == nil {
            if let existing = byID[note.id], existing.modifiedAt >= note.modifiedAt { continue }
            byID[note.id] = note
        }
        result.notes = byID.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        return result
    }

    /// Combines annotations from multiple distinct buckets (each inbox plus the unified bucket)
    /// into a single view without replacing one inbox's legacy merges with another's.
    static func combining(_ collections: [Annotations]) -> Annotations {
        let cutoff = Date.now.addingTimeInterval(-180 * 86_400)
        var deletedMerges: [String: Date] = [:]
        var deletedNotes: [String: Date] = [:]
        var latestMergesModifiedAt: Date?

        for collection in collections {
            deletedMerges.merge(collection.deletedMerges) { max($0, $1) }
            deletedNotes.merge(collection.deletedNotes) { max($0, $1) }
            if let modifiedAt = collection.mergesModifiedAt {
                latestMergesModifiedAt = max(latestMergesModifiedAt ?? .distantPast, modifiedAt)
            }
        }
        deletedMerges = deletedMerges.filter { $0.value > cutoff }
        deletedNotes = deletedNotes.filter { $0.value > cutoff }

        var groupsByID: [String: (group: MergeGroup, date: Date)] = [:]
        for collection in collections {
            let fallbackDate = collection.mergesModifiedAt ?? .distantPast
            for group in collection.merges {
                let date = group.modifiedAt ?? fallbackDate
                if let deletedAt = deletedMerges[group.id], deletedAt >= date { continue }
                if let existing = groupsByID[group.id], existing.date >= date { continue }
                groupsByID[group.id] = (group, date)
            }
        }

        var claimedThreads = Set<String>()
        var resolvedMerges: [MergeGroup] = []
        for entry in groupsByID.values.sorted(by: { ($0.date, $0.group.id) > ($1.date, $1.group.id) }) {
            guard !entry.group.threadIDs.contains(where: { claimedThreads.contains($0) }) else { continue }
            claimedThreads.formUnion(entry.group.threadIDs)
            resolvedMerges.append(entry.group)
        }
        resolvedMerges.sort { ($0.modifiedAt ?? .distantPast, $0.id) < ($1.modifiedAt ?? .distantPast, $1.id) }

        var notesByID: [String: ThreadNote] = [:]
        for collection in collections {
            for note in collection.notes where deletedNotes[note.id] == nil {
                if let existing = notesByID[note.id], existing.modifiedAt >= note.modifiedAt { continue }
                notesByID[note.id] = note
            }
        }
        let resolvedNotes = notesByID.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }

        return Annotations(
            merges: resolvedMerges,
            mergesModifiedAt: latestMergesModifiedAt,
            deletedMerges: deletedMerges,
            notes: resolvedNotes,
            deletedNotes: deletedNotes
        )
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
