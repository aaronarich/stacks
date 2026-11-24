import Foundation
import Observation

/// The iCloud Mail archive: old mail copied onto this device (`ArchiveStore`), searchable from
/// ⌘K and readable in the normal reader. Read-only; it's a place to look things up.
@Observable
final class ArchiveModel {
    static let appleIDKey = "archiveAppleID"
    static let includeAttachmentsKey = "archiveIncludeAttachments"
    private static let checkpointsKey = "archiveCheckpoints"

    enum ImportState: Equatable {
        case idle
        case running(ImportProgress)
        case finished(String)
        case failed(String)
    }

    private(set) var importState: ImportState = .idle
    /// Messages in the archive, once known.
    private(set) var messageCount: Int?
    private(set) var sizeOnDisk: Int64 = 0
    @ObservationIgnored private var importTask: Task<Void, Never>?

    var isImporting: Bool {
        if case .running = importState { return true }
        return false
    }

    func refreshCount() async {
        guard FeatureFlags.icloudArchive else { return }
        messageCount = try? await ArchiveStore.shared.count()
        sizeOnDisk = await ArchiveStore.shared.sizeOnDisk()
    }

    /// Deletes the archive from this device and forgets import progress.
    func deleteArchive() async {
        stopImport()
        await ArchiveStore.shared.deleteEverything()
        resetCheckpoints()
        importState = .idle
        await refreshCount()
    }

    /// Archive messages matching the words typed. Quietly empty if the archive is empty or
    /// unreadable: search over live mail shouldn't fail because of it. It always asks the
    /// store (not the cached count), so mail is findable while an import is still running.
    func search(_ text: String, sender: String? = nil, startDate: String? = nil, endDate: String? = nil) async -> [ArchiveHit] {
        guard FeatureFlags.icloudArchive else { return [] }
        return (try? await ArchiveStore.shared.search(text, sender: sender, startDate: startDate, endDate: endDate)) ?? []
    }

    // MARK: Import

    func startImport() {
        guard FeatureFlags.icloudArchive, !isImporting else { return }
        let appleID = UserDefaults.standard.string(forKey: Self.appleIDKey)?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !appleID.isEmpty, let password = Keychain.read(.icloudAppPassword), !password.isEmpty else {
            importState = .failed("Enter your iCloud Mail address and an app-specific password first.")
            return
        }
        let includeAttachments = UserDefaults.standard.object(forKey: Self.includeAttachmentsKey) as? Bool ?? true
        let checkpoints = loadCheckpoints(appleID: appleID)

        importState = .running(ImportProgress())
        importTask = Task {
            do {
                let result = try await ArchiveImporter.run(
                    appleID: appleID,
                    password: password,
                    includeAttachments: includeAttachments,
                    archive: ArchiveStore.shared,
                    checkpoints: checkpoints,
                    progress: { [weak self] progress in
                        await self?.report(progress)
                    },
                    saveCheckpoint: { [weak self] mailbox, checkpoint in
                        await self?.save(checkpoint, mailbox: mailbox, appleID: appleID)
                    }
                )
                var summary = result.total == 0 ? "Nothing new to import." : "Imported \(result.done - result.skipped) messages."
                if result.skipped > 0 { summary += " \(result.skipped) had gone by the time they were fetched." }
                if result.attachmentsSkipped > 0 { summary += " \(result.attachmentsSkipped) attachments were too large or couldn't be stored." }
                if !result.folders.isEmpty { summary += "\n" + result.folders.prefix(12).joined(separator: "\n") }
                importState = .finished(summary)
            } catch is CancellationError {
                importState = .finished("Stopped. Import again to carry on where it left off.")
            } catch {
                // Cancelling closes the connection, which surfaces as a connection error.
                importState = Task.isCancelled
                    ? .finished("Stopped. Import again to carry on where it left off.")
                    : .failed("\(error.localizedDescription) Import again to carry on where it left off.")
            }
            await refreshCount()
        }
    }

    func stopImport() {
        importTask?.cancel()
    }

    private func report(_ progress: ImportProgress) {
        if isImporting { importState = .running(progress) }
    }

    private func loadCheckpoints(appleID: String) -> [String: ImportCheckpoint] {
        guard let data = UserDefaults.standard.data(forKey: Self.checkpointsKey + "." + appleID.lowercased()) else { return [:] }
        return (try? JSONDecoder().decode([String: ImportCheckpoint].self, from: data)) ?? [:]
    }

    private func save(_ checkpoint: ImportCheckpoint, mailbox: String, appleID: String) {
        var all = loadCheckpoints(appleID: appleID)
        all[mailbox] = checkpoint
        if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: Self.checkpointsKey + "." + appleID.lowercased())
        }
        // A batch was just stored: keep the count in Settings moving during a long import.
        Task { messageCount = try? await ArchiveStore.shared.count() }
    }

    /// Forgets how far each folder got, so the next import walks the whole mailbox again.
    /// Messages already in the archive are recognised and not stored twice.
    func resetCheckpoints() {
        let appleID = UserDefaults.standard.string(forKey: Self.appleIDKey) ?? ""
        UserDefaults.standard.removeObject(forKey: Self.checkpointsKey + "." + appleID.lowercased())
    }
}
