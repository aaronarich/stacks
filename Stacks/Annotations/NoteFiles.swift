import Foundation
import os

/// Files attached to notes.
///
/// They're kept in the app's iCloud Drive container when the app has one (needs the iCloud
/// Documents entitlement, so a paid developer team), which is what carries them to your other
/// devices. Otherwise they stay in Application Support on this device, and move to iCloud the
/// first time a container is available.
nonisolated enum NoteFiles {
    static let maxFileBytes = 50_000_000

    private static let localRoot = AnnotationStore.root.appending(path: "files")
    private static let cloudRoot = OSAllocatedUnfairLock<URL?>(initialState: nil)
    /// Files of deleted notes, kept so Undo can bring them back. On this device only, and
    /// emptied at launch: the undo history doesn't outlive the app, so nothing can need them then.
    private static let stashRoot = AnnotationStore.root.appending(path: "files-deleted")

    static var isUsingCloud: Bool { cloudRoot.withLock { $0 != nil } }

    /// Looks for the iCloud container (off the main thread; the lookup can block) and moves any
    /// device-only files into it. Call once at launch.
    static func start() {
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: stashRoot)
            guard let container = FileManager.default.url(forUbiquityContainerIdentifier: nil) else {
                DiagnosticsLog.record(.info, category: "iCloud", "iCloud Drive container unavailable; keeping note files local")
                return
            }
            let root = container.appending(path: "Documents/NoteFiles")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            cloudRoot.withLock { $0 = root }
            DiagnosticsLog.record(.info, category: "iCloud", "iCloud Drive container ready for note attachments")

            let stranded = (try? FileManager.default.contentsOfDirectory(at: localRoot, includingPropertiesForKeys: nil)) ?? []
            for file in stranded {
                try? FileManager.default.setUbiquitous(true, itemAt: file, destinationURL: root.appending(path: file.lastPathComponent))
            }
            if !stranded.isEmpty {
                DiagnosticsLog.record(.info, category: "iCloud", "Migrated \(stranded.count) local note attachment(s) to iCloud Drive")
            }
        }
    }

    private static var root: URL { cloudRoot.withLock { $0 } ?? localRoot }

    /// Copies a file the user picked into storage. Throws if it can't be read or is too large.
    static func add(_ source: URL) throws -> NoteAttachment {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= maxFileBytes else { throw NoteFileError.tooLarge(source.lastPathComponent) }

        // Keep the name readable but safe to use as one path component.
        let name = source.lastPathComponent.replacing(#/[\/:\x00-\x1f]/#, with: "_")
        let attachment = NoteAttachment(id: UUID().uuidString, filename: String(name.suffix(120)), size: size)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: root.appending(path: attachment.storedName))
        return attachment
    }

    /// Where the attachment is, asking iCloud to download it if it's only in the cloud so far.
    static func url(for attachment: NoteAttachment) -> URL {
        let local = localRoot.appending(path: attachment.storedName)
        if FileManager.default.fileExists(atPath: local.path) { return local }
        let url = root.appending(path: attachment.storedName)
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        return url
    }

    /// Moves a deleted note's file aside (see `stashRoot`). Call off the main thread.
    static func stash(_ attachment: NoteAttachment) {
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: stashRoot, withIntermediateDirectories: true)
        let stashed = stashRoot.appending(path: attachment.storedName)
        let local = localRoot.appending(path: attachment.storedName)
        if fileManager.fileExists(atPath: local.path) {
            try? fileManager.moveItem(at: local, to: stashed)
        } else if let cloud = cloudRoot.withLock({ $0 }) {
            let url = cloud.appending(path: attachment.storedName)
            // A file that's only in iCloud so far can't be moved down; it's just deleted.
            if (try? fileManager.setUbiquitous(false, itemAt: url, destinationURL: stashed)) == nil {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    /// Puts a stashed file back where note files live. Call off the main thread.
    static func unstash(_ attachment: NoteAttachment) {
        let fileManager = FileManager.default
        let stashed = stashRoot.appending(path: attachment.storedName)
        guard fileManager.fileExists(atPath: stashed.path) else { return }
        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = root.appending(path: attachment.storedName)
        if cloudRoot.withLock({ $0 }) != nil {
            try? fileManager.setUbiquitous(true, itemAt: stashed, destinationURL: destination)
        } else {
            try? fileManager.moveItem(at: stashed, to: destination)
        }
    }
}

nonisolated enum NoteFileError: LocalizedError {
    case tooLarge(String)

    var errorDescription: String? {
        switch self {
        case .tooLarge(let name): "\(name) is larger than 50 MB, which is too big to attach to a note."
        }
    }
}
