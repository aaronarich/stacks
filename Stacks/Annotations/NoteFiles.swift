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

    /// Looks for the iCloud container (off the main thread; the lookup can block) and moves any
    /// device-only files into it. Call once at launch.
    static func start() {
        Task.detached(priority: .utility) {
            guard let container = FileManager.default.url(forUbiquityContainerIdentifier: nil) else { return }
            let root = container.appending(path: "Documents/NoteFiles")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            cloudRoot.withLock { $0 = root }

            let stranded = (try? FileManager.default.contentsOfDirectory(at: localRoot, includingPropertiesForKeys: nil)) ?? []
            for file in stranded {
                try? FileManager.default.setUbiquitous(true, itemAt: file, destinationURL: root.appending(path: file.lastPathComponent))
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

    static func delete(_ attachment: NoteAttachment) {
        try? FileManager.default.removeItem(at: localRoot.appending(path: attachment.storedName))
        if let cloud = cloudRoot.withLock({ $0 }) {
            try? FileManager.default.removeItem(at: cloud.appending(path: attachment.storedName))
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
