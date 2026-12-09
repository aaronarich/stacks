import Foundation
import Observation
import Security
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// A board column: the default Inbox (threads with no lane label) or a lane backed by a Resend label.
enum Column: Hashable, Identifiable {
    case inbox
    case lane(String)

    var id: String {
        switch self {
        case .inbox: "inbox"
        case .lane(let labelID): labelID
        }
    }
}

struct Lane: Identifiable, Hashable {
    let id: String
    var name: String
    var colorHex: String
    var description: String
}

/// Identifies a thread for a pop-out window. Carries the inbox so the window keeps working
/// after the board switches to another inbox.
struct ThreadRef: Codable, Hashable {
    let inboxID: String
    let threadID: String
}

/// Identifies an email (or thread's latest email) for the macOS Original Headers pop-up window.
struct OriginalEmailRef: Codable, Hashable {
    let inboxID: String
    let threadID: String
    /// Specific Resend email ID when invoked from a message card, or nil to inspect the thread's latest email.
    let emailID: String?
    /// Subject hint for the window title while the message loads.
    let subject: String?
}

enum RefreshInterval: Int, CaseIterable, Identifiable {
    case off = 0
    case fiveMinutes = 5
    case fifteenMinutes = 15
    case thirtyMinutes = 30

    var id: Int { rawValue }
    var title: String { self == .off ? "Only when opened" : "Every \(rawValue) minutes" }
    var duration: Duration? { self == .off ? nil : .seconds(rawValue * 60) }
}

/// Tracks reachability to Resend across transient wake/network drops without modal alert pop-ups.
enum ConnectivityStatus: Equatable {
    case online
    /// Quietly retrying with exponential backoff during the initial ~2 minute grace window.
    case reconnecting(since: Date, attempts: Int)
    /// Still unable to reach Resend after ~2 minutes of awake retries (or a manual retry while offline).
    case offline(since: Date, lastError: String?)

    var showsIndicator: Bool {
        if case .offline = self { return true }
        return false
    }

    var offlineSince: Date? {
        switch self {
        case .online: nil
        case .reconnecting(let since, _), .offline(let since, _): since
        }
    }
}

@Observable
final class AppModel {
    /// Labels whose names start with this are Stacks bookkeeping (e.g. "stacks/triaged"), not lanes.
    static let reservedLabelPrefix = "stacks/"
    /// Sentinel inbox ID representing the unified "All Inboxes" view across every connected mailbox.
    static let allInboxesID = "__all_inboxes__"
    private static let selectedInboxKey = "selectedInboxID"
    private static let defaultInboxKey = "defaultInboxID"
    static let autoSortKey = "autoSortNewMail"
    static let alwaysOpenToNewKey = "alwaysOpenToNew"
    static let backgroundAITriageKey = "backgroundAITriageEnabled"

    /// On unless turned off in Settings.
    private var autoSortEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.autoSortKey) as? Bool ?? true
    }

    /// On unless turned off in Settings; automatically paused in Low Power Mode / thermal pressure.
    private var backgroundAITriageEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.backgroundAITriageKey) as? Bool ?? true
    }

    /// The inbox Stacks opens to at launch. `nil` means whichever inbox was open last.
    var defaultInboxID: String? {
        didSet { UserDefaults.standard.set(defaultInboxID, forKey: Self.defaultInboxKey) }
    }

    private(set) var hasResendKey: Bool
    private(set) var inboxes: [Inbox] = [] {
        didSet { invalidateLaneCache() }
    }
    private(set) var selectedInboxID: String? {
        didSet { invalidateLaneCache() }
    }
    private(set) var labels: [InboxLabel] = [] {
        didSet { invalidateLaneCache() }
    }
    private(set) var threads: [ThreadSummary] = [] {
        didSet { invalidateThreadCache() }
    }
    private(set) var isRefreshing = false
    private(set) var lastRefreshed: Date?
    private(set) var connectivityStatus: ConnectivityStatus = .online
    var errorMessage: String? {
        didSet {
            if let errorMessage, !errorMessage.isEmpty {
                DiagnosticsLog.record(.error, category: "AppModel", errorMessage)
            }
        }
    }

    /// Set while "Sort Inbox" runs.
    private(set) var sortProgress: (done: Int, total: Int)?
    /// What the AI decided for each thread this session (shown on cards).
    private(set) var decisions: [String: TriageDecision] = [:]
    /// Result of the last sort, shown once.
    var sortSummary: String?
    /// Transient confirmation pill shown briefly on desktop (e.g. "Copied email ID").
    private(set) var statusToast: String?
    @ObservationIgnored private var statusToastTask: Task<Void, Never>?
    /// Archive, Spam and Trash as last loaded, for browsing them. Not saved; loaded on demand.
    private(set) var folderThreads: [Folder: [ThreadSummary]] = [:]
    private(set) var loadingFolders: Set<Folder> = []
    /// How to unsubscribe from the list that sent an email, by email ID, once looked up.
    private(set) var unsubscribeOptions: [String: UnsubscribeOption] = [:]
    @ObservationIgnored private var unsubscribeChecked: Set<String> = []
    /// Verification codes extracted from `OTP-Token` headers or email text, by email ID.
    private(set) var otpCodes: [String: OTPCode] = [:]
    /// Latest verification code per thread ID, for quick lookup on board cards and New rows.
    private(set) var threadOTPCodes: [String: OTPCode] = [:]
    /// Threads already seen on a previous refresh so only genuinely new arrivals notify.
    @ObservationIgnored private var seenThreadIDsForOTP: Set<String>?
    /// Senders you unsubscribed from this run, so the button can say so.
    private(set) var unsubscribedSenders: Set<String> = []
    /// Threads the sorter filed a moment ago; their rows catch the light as they land.
    private(set) var justSorted: Set<String> = []

    /// Set to a thread ID to make its reader open the note composer (from ⌘K).
    var noteRequest: String?
    /// A thread whose reader should open its reminder editor (the phone's floating action bar asks).
    var reminderRequest: String?
    /// Triggers the inline reply/forward card inside the open thread reader (from R / ⇧R / F / ⌘K).
    var replyRequest: ReplyRequest?
    /// Opens the floating Compose sheet (new email, resumed Resend draft, or popped-out reply).
    var composeRequest: ComposeSeed?
    /// Unsent drafts stored in Resend for the selected inbox.
    private(set) var drafts: [InboxDraft] = []
    private(set) var loadingDrafts = false
    private(set) var draftsError: String?
    @ObservationIgnored private var draftsRefreshRequested = false
    /// Incremented after sending a reply/forward so any open reader reloads live messages.
    private(set) var threadReloadToken: [String: Int] = [:]
    /// On-demand email summaries cached in memory per thread until new replies arrive or dismissed.
    private(set) var threadSummaries: [String: ThreadSummaryResult] = [:]
    private(set) var summarizingThreads: Set<String> = []
    private(set) var summaryErrors: [String: String] = [:]

    /// New mail and what the sorter did with it, for the Analytics tab. This device only.
    private(set) var stats = MailStats()

    /// Your merges and notes for the open inbox.
    private(set) var annotations = Annotations() {
        didSet { invalidateMergeDependentCaches() }
    }

    /// Threads opened from search that aren't on the board, so the reader can show and act on them.
    private(set) var offBoard: [String: ThreadSummary] = [:]

    /// What ⌘Z and ⇧⌘Z take back and put back: the actions you take, not the sorter's.
    let history = UndoHistory()
    /// Moves of note files (aside on delete, back on undo), in the order they were asked for.
    @ObservationIgnored private var noteFileWork: Task<Void, Never>?

    private var laneSettings = LaneSettings() {
        didSet { invalidateLaneCache() }
    }
    @ObservationIgnored private var triageMemory = TriageMemory()
    @ObservationIgnored private var client: ResendClient?
    /// Senders' names by address ("vsco@customer.vsco.co" → "VSCO"). Resend's thread list only
    /// has the address; the name is on each email, so it's learned as emails load and kept.
    private(set) var senderNames: [String: String] = [:]
    /// Messages already read from disk or Resend this run, keyed by inbox and thread, so opening
    /// an email is instant. Filled ahead of time by `prefetchEmails`.
    @ObservationIgnored private var emailMemory: [String: CachedThreadEmails] = [:]
    @ObservationIgnored private var inFlightEmails: [String: Task<[ThreadEmail], Error>] = [:]
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    @ObservationIgnored private var autoSortTask: Task<Void, Never>?
    @ObservationIgnored private var senderNamesSaveTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSenderNamesSave: (inboxID: String, names: [String: String])?

    // Derived board caches (cleared via `didSet` whenever underlying inputs mutate).
    @ObservationIgnored private var cachedLanes: [Lane]?
    @ObservationIgnored private var cachedLanesByID: [String: Lane]?
    @ObservationIgnored private var cachedLabelToLaneID: [String: String]?
    @ObservationIgnored private var cachedThreadsByColumn: [Column: [ThreadSummary]]?
    @ObservationIgnored private var cachedUnreadCards: [ThreadSummary]?
    @ObservationIgnored private var cachedThreadsByID: [String: ThreadSummary]?

    private func invalidateLaneCache() {
        cachedLanes = nil
        cachedLanesByID = nil
        cachedLabelToLaneID = nil
        cachedThreadsByColumn = nil
        cachedUnreadCards = nil
    }

    private func invalidateThreadCache() {
        cachedThreadsByColumn = nil
        cachedUnreadCards = nil
        cachedThreadsByID = nil
    }

    private func invalidateMergeDependentCaches() {
        cachedThreadsByColumn = nil
        cachedUnreadCards = nil
    }

    // MARK: Unified ("All Inboxes") ownership maps

    /// Which Resend inbox owns each loaded thread (board, folder, search). Used in unified mode.
    private(set) var threadInboxID: [String: String] = [:]
    /// Which Resend inbox owns each loaded draft. Used in unified mode.
    private(set) var draftInboxID: [String: String] = [:]
    /// Each inbox's raw Resend labels in unified mode, so moves map merged lane names back to the
    /// thread's own inbox label ID.
    private(set) var labelsByInbox: [String: [InboxLabel]] = [:] {
        didSet { invalidateLaneCache() }
    }
    /// Per-inbox annotations when in unified mode, so notes still save under the right inbox.
    private var annotationsByInbox: [String: Annotations] = [:]
    /// Cross-inbox annotations (e.g. threads merged across two different inboxes) stored under `allInboxesID`.
    private var unifiedAnnotations = Annotations()
    @ObservationIgnored private var processingPushEmailIDs: Set<String> = []

    init() {
        let key = Keychain.read(.resendAPIKey)
        client = key.map { ResendClient(apiKey: $0) }
        hasResendKey = key != nil
        defaultInboxID = UserDefaults.standard.string(forKey: Self.defaultInboxKey)
        selectedInboxID = defaultInboxID ?? UserDefaults.standard.string(forKey: Self.selectedInboxKey)
        if let selectedInboxID { laneSettings = LaneSettingsStore.load(inboxID: selectedInboxID) }
        CloudStore.start()
        NoteFiles.start()
        // Show the last known board straight away; `refresh()` replaces it with live data.
        if hasResendKey {
            inboxes = LocalStore.loadInboxes()
            restoreLocal(inboxID: selectedInboxID)
        }
        PushManager.shared.onMailPush = { [weak self] push in
            await self?.handleIncomingMailPush(push) ?? false
        }
    }

    private func restoreLocal(inboxID: String?) {
        folderThreads = [:]
        drafts = []
        draftsError = nil
        decisions = [:]
        offBoard = [:]
        threadInboxID = [:]
        draftInboxID = [:]
        labelsByInbox = [:]
        annotationsByInbox = [:]
        unifiedAnnotations = Annotations()

        if inboxID == Self.allInboxesID, inboxes.count > 1 {
            var allLabels: [InboxLabel] = []
            var allThreads: [ThreadSummary] = []
            var mergedNames: [String: String] = [:]
            unifiedAnnotations = AnnotationStore.load(inboxID: Self.allInboxesID)
            var annotationBuckets: [Annotations] = [unifiedAnnotations]
            for inbox in inboxes {
                if let snapshot = LocalStore.loadBoard(inboxID: inbox.id) {
                    labelsByInbox[inbox.id] = snapshot.labels
                    allLabels += snapshot.labels
                    for thread in snapshot.threads {
                        threadInboxID[thread.id] = inbox.id
                        allThreads.append(thread)
                    }
                }
                for (address, name) in LocalStore.loadSenderNames(inboxID: inbox.id) {
                    mergedNames[address] = name
                }
                let inboxNotes = AnnotationStore.load(inboxID: inbox.id)
                annotationsByInbox[inbox.id] = inboxNotes
                for note in inboxNotes.notes {
                    if threadInboxID[note.threadID] == nil {
                        threadInboxID[note.threadID] = note.inboxID ?? inbox.id
                    }
                }
                annotationBuckets.append(inboxNotes)
            }
            labels = allLabels
            threads = allThreads.sorted { $0.receivedAt > $1.receivedAt }
            senderNames = mergedNames
            annotations = Annotations.combining(annotationBuckets)
            triageMemory = LocalStore.loadTriageMemory(inboxID: Self.allInboxesID)
            stats = LocalStore.loadStats(inboxID: Self.allInboxesID) ?? MailStats()
            mergeFromCloud()
            prefetchEmails(inboxID: Self.allInboxesID)
            return
        }

        let snapshot = inboxID.flatMap(LocalStore.loadBoard(inboxID:))
        labels = snapshot?.labels ?? []
        threads = snapshot?.threads ?? []
        if let inboxID {
            labelsByInbox[inboxID] = labels
            for thread in threads { threadInboxID[thread.id] = inboxID }
        }
        triageMemory = inboxID.map(LocalStore.loadTriageMemory(inboxID:)) ?? TriageMemory()
        senderNames = inboxID.map(LocalStore.loadSenderNames(inboxID:)) ?? [:]
        annotations = inboxID.map(AnnotationStore.load(inboxID:)) ?? Annotations()
        if let inboxID, let saved = LocalStore.loadStats(inboxID: inboxID) {
            stats = saved
        } else {
            // The first look at an inbox starts the count, so mail already sitting there isn't
            // counted as new.
            stats = MailStats()
            if let inboxID { LocalStore.saveStats(stats, inboxID: inboxID) }
        }
        mergeFromCloud()
        // Warm the saved board's messages straight away; the refresh that follows tops it up.
        if let inboxID { prefetchEmails(inboxID: inboxID) }
    }

    /// Prompts iCloud KVS to pull the latest changes from other devices and merges them in.
    func syncFromCloud() {
        guard hasResendKey else { return }
        CloudStore.start()
        mergeFromCloud()
    }

    /// Folds in what the other device saved to iCloud. Runs when an inbox loads, on refresh,
    /// when returning to the foreground, and whenever iCloud delivers a change.
    func mergeFromCloud() {
        guard hasResendKey else { return }

        if isUnified {
            // Sync the unified board's own lane order and settings (keyed by `allInboxesID`).
            if let remote = CloudStore.laneSettings(inboxID: Self.allInboxesID) {
                let merged = laneSettings.merged(with: remote)
                if merged != laneSettings {
                    laneSettings = merged
                    LaneSettingsStore.save(merged, inboxID: Self.allInboxesID)
                }
                if merged != remote { CloudStore.setLaneSettings(merged, inboxID: Self.allInboxesID) }
            } else if laneSettings != LaneSettings() {
                if laneSettings.modifiedAt == nil { laneSettings.modifiedAt = .now }
                LaneSettingsStore.save(laneSettings, inboxID: Self.allInboxesID)
                CloudStore.setLaneSettings(laneSettings, inboxID: Self.allInboxesID)
            }

            // Sync the unified board's triage memory (keyed by `allInboxesID`).
            if let remote = CloudStore.triageMemory(inboxID: Self.allInboxesID) {
                let merged = triageMemory.merged(with: remote)
                if merged != triageMemory {
                    triageMemory = merged
                    LocalStore.saveTriageMemory(merged, inboxID: Self.allInboxesID)
                }
                if merged != remote { CloudStore.setTriageMemory(merged, inboxID: Self.allInboxesID) }
            } else if triageMemory != TriageMemory() {
                CloudStore.setTriageMemory(triageMemory, inboxID: Self.allInboxesID)
            }

            // Sync cross-inbox annotations (keyed by `allInboxesID`).
            if let remote = CloudStore.annotations(inboxID: Self.allInboxesID) {
                let merged = unifiedAnnotations.merged(with: remote)
                if merged != unifiedAnnotations {
                    unifiedAnnotations = merged
                    AnnotationStore.save(merged, inboxID: Self.allInboxesID)
                }
                if merged != remote { CloudStore.setAnnotations(merged, inboxID: Self.allInboxesID) }
            } else if unifiedAnnotations != Annotations() {
                CloudStore.setAnnotations(unifiedAnnotations, inboxID: Self.allInboxesID)
            }

            var annotationBuckets: [Annotations] = [unifiedAnnotations]
            for inbox in inboxes {
                let localSettings = LaneSettingsStore.load(inboxID: inbox.id)
                if let remote = CloudStore.laneSettings(inboxID: inbox.id) {
                    let merged = localSettings.merged(with: remote)
                    if merged != localSettings { LaneSettingsStore.save(merged, inboxID: inbox.id) }
                    if merged != remote { CloudStore.setLaneSettings(merged, inboxID: inbox.id) }
                } else if localSettings != LaneSettings() {
                    var seeded = localSettings
                    if seeded.modifiedAt == nil { seeded.modifiedAt = .now }
                    LaneSettingsStore.save(seeded, inboxID: inbox.id)
                    CloudStore.setLaneSettings(seeded, inboxID: inbox.id)
                }

                let localMemory = LocalStore.loadTriageMemory(inboxID: inbox.id)
                if let remote = CloudStore.triageMemory(inboxID: inbox.id) {
                    let merged = localMemory.merged(with: remote)
                    if merged != localMemory { LocalStore.saveTriageMemory(merged, inboxID: inbox.id) }
                    if merged != remote { CloudStore.setTriageMemory(merged, inboxID: inbox.id) }
                } else if localMemory != TriageMemory() {
                    CloudStore.setTriageMemory(localMemory, inboxID: inbox.id)
                }

                var localAnnotations = annotationsByInbox[inbox.id] ?? AnnotationStore.load(inboxID: inbox.id)
                if let remote = CloudStore.annotations(inboxID: inbox.id) {
                    let merged = localAnnotations.merged(with: remote)
                    if merged != localAnnotations {
                        localAnnotations = merged
                        AnnotationStore.save(merged, inboxID: inbox.id)
                    }
                    if merged != remote { CloudStore.setAnnotations(merged, inboxID: inbox.id) }
                } else if localAnnotations != Annotations() {
                    CloudStore.setAnnotations(localAnnotations, inboxID: inbox.id)
                }
                annotationsByInbox[inbox.id] = localAnnotations
                annotationBuckets.append(localAnnotations)
            }
            let combinedAnnotations = Annotations.combining(annotationBuckets)
            if combinedAnnotations != annotations {
                annotations = combinedAnnotations
            }
            return
        }

        guard let inboxID = selectedInboxID else { return }

        if let remote = CloudStore.laneSettings(inboxID: inboxID) {
            let merged = laneSettings.merged(with: remote)
            if merged != laneSettings {
                laneSettings = merged
                LaneSettingsStore.save(merged, inboxID: inboxID)
            }
            if merged != remote { CloudStore.setLaneSettings(merged, inboxID: inboxID) }
        } else if laneSettings != LaneSettings() {
            // iCloud has nothing yet: this device's settings become the shared copy.
            if laneSettings.modifiedAt == nil { laneSettings.modifiedAt = .now }
            LaneSettingsStore.save(laneSettings, inboxID: inboxID)
            CloudStore.setLaneSettings(laneSettings, inboxID: inboxID)
        }

        if let remote = CloudStore.triageMemory(inboxID: inboxID) {
            let merged = triageMemory.merged(with: remote)
            if merged != triageMemory {
                triageMemory = merged
                LocalStore.saveTriageMemory(merged, inboxID: inboxID)
            }
            if merged != remote { CloudStore.setTriageMemory(merged, inboxID: inboxID) }
        } else if triageMemory != TriageMemory() {
            CloudStore.setTriageMemory(triageMemory, inboxID: inboxID)
        }

        if let remote = CloudStore.annotations(inboxID: inboxID) {
            let merged = annotations.merged(with: remote)
            if merged != annotations {
                annotations = merged
                AnnotationStore.save(merged, inboxID: inboxID)
            }
            if merged != remote { CloudStore.setAnnotations(merged, inboxID: inboxID) }
        } else if annotations != Annotations() {
            CloudStore.setAnnotations(annotations, inboxID: inboxID)
        }
    }

    /// Resolves which single inbox owns a merge group in unified mode, or `nil` when the group
    /// spans multiple inboxes (so it should be stored under `allInboxesID`).
    private func ownerInboxID(for group: MergeGroup) -> String? {
        if unifiedAnnotations.merges.contains(where: { $0.id == group.id }) {
            return nil
        }
        for (inboxID, perInbox) in annotationsByInbox {
            if perInbox.merges.contains(where: { $0.id == group.id }) {
                return inboxID
            }
        }
        let owners = Set(group.threadIDs.compactMap { inboxID(for: $0) })
        if owners.count == 1, let only = owners.first {
            return only
        }
        return nil
    }

    private func saveAnnotations(for threadID: String? = nil) {
        if isUnified {
            if let threadID {
                if let owner = inboxID(for: threadID) {
                    var perInbox = annotationsByInbox[owner] ?? AnnotationStore.load(inboxID: owner)
                    perInbox.notes = annotations.notes.filter { self.inboxID(for: $0.threadID) == owner }
                    perInbox.deletedNotes = annotations.deletedNotes
                    annotationsByInbox[owner] = perInbox
                    AnnotationStore.save(perInbox, inboxID: owner)
                    CloudStore.setAnnotations(perInbox, inboxID: owner)
                } else {
                    unifiedAnnotations.notes = annotations.notes.filter { self.inboxID(for: $0.threadID) == nil }
                    unifiedAnnotations.deletedNotes = annotations.deletedNotes
                    AnnotationStore.save(unifiedAnnotations, inboxID: Self.allInboxesID)
                    CloudStore.setAnnotations(unifiedAnnotations, inboxID: Self.allInboxesID)
                }
                return
            }

            // Partition merges: single-inbox groups live under their owning inbox so they stay
            // visible when another device views that inbox alone; cross-inbox groups live under
            // `allInboxesID`.
            var mergesByInbox: [String: [MergeGroup]] = [:]
            var crossInboxMerges: [MergeGroup] = []
            for group in annotations.merges {
                if let owner = ownerInboxID(for: group) {
                    mergesByInbox[owner, default: []].append(group)
                } else {
                    crossInboxMerges.append(group)
                }
            }

            for inbox in inboxes {
                var perInbox = annotationsByInbox[inbox.id] ?? AnnotationStore.load(inboxID: inbox.id)
                let targetMerges = mergesByInbox[inbox.id] ?? []
                let affectedByTombstone = perInbox.merges.contains { annotations.deletedMerges[$0.id] != nil }
                    || perInbox.deletedMerges.keys.contains { annotations.deletedMerges[$0] == nil }
                if perInbox.merges != targetMerges || affectedByTombstone {
                    perInbox.merges = targetMerges
                    perInbox.mergesModifiedAt = annotations.mergesModifiedAt
                    perInbox.deletedMerges = annotations.deletedMerges
                    annotationsByInbox[inbox.id] = perInbox
                    AnnotationStore.save(perInbox, inboxID: inbox.id)
                    CloudStore.setAnnotations(perInbox, inboxID: inbox.id)
                }
            }

            let unifiedAffected = unifiedAnnotations.merges != crossInboxMerges
                || unifiedAnnotations.merges.contains { annotations.deletedMerges[$0.id] != nil }
                || unifiedAnnotations.deletedMerges.keys.contains { annotations.deletedMerges[$0] == nil }
            if unifiedAffected {
                unifiedAnnotations.merges = crossInboxMerges
                unifiedAnnotations.mergesModifiedAt = annotations.mergesModifiedAt
                unifiedAnnotations.deletedMerges = annotations.deletedMerges
                AnnotationStore.save(unifiedAnnotations, inboxID: Self.allInboxesID)
                CloudStore.setAnnotations(unifiedAnnotations, inboxID: Self.allInboxesID)
            }
            return
        }
        guard let selectedInboxID else { return }
        AnnotationStore.save(annotations, inboxID: selectedInboxID)
        CloudStore.setAnnotations(annotations, inboxID: selectedInboxID)
    }

    private func saveBoard() {
        if isUnified {
            for inbox in inboxes {
                let inboxThreads = threads.filter { threadInboxID[$0.id] == inbox.id }
                let inboxLabels = labelsByInbox[inbox.id] ?? []
                LocalStore.saveBoard(BoardSnapshot(labels: inboxLabels, threads: inboxThreads, savedAt: .now), inboxID: inbox.id)
            }
            return
        }
        guard let selectedInboxID else { return }
        LocalStore.saveBoard(BoardSnapshot(labels: labels, threads: threads, savedAt: .now), inboxID: selectedInboxID)
    }

    private func saveStats() {
        guard let selectedInboxID else { return }
        LocalStore.saveStats(stats, inboxID: selectedInboxID)
    }

    private func saveTriageMemory() {
        guard let selectedInboxID else { return }
        LocalStore.saveTriageMemory(triageMemory, inboxID: selectedInboxID)
        CloudStore.setTriageMemory(triageMemory, inboxID: selectedInboxID)
    }

    // MARK: Derived state

    /// True when viewing all connected mailboxes merged together on one board.
    var isUnified: Bool { selectedInboxID == Self.allInboxesID && inboxes.count > 1 }

    var selectedInbox: Inbox? { isUnified ? nil : inboxes.first { $0.id == selectedInboxID } }

    /// A concrete inbox ID suitable for starting a brand-new message (defaults to the first inbox in unified mode).
    var composeDefaultInboxID: String? { isUnified ? inboxes.first?.id : selectedInboxID }

    /// The Resend inbox that owns a given thread (resolves per-thread in unified mode, including
    /// archived emails referenced by notes).
    func inboxID(for threadID: String) -> String? {
        if isUnified {
            if let mapped = threadInboxID[threadID] { return mapped }
            if let noteInbox = annotations.notes.first(where: { $0.threadID == threadID })?.inboxID {
                return noteInbox
            }
            for (ownerID, perInbox) in annotationsByInbox {
                if perInbox.notes.contains(where: { $0.threadID == threadID }) { return ownerID }
            }
            return nil
        }
        return selectedInboxID
    }

    /// The `Inbox` object that owns a given thread.
    func inbox(for threadID: String) -> Inbox? {
        guard let id = inboxID(for: threadID) else { return nil }
        return inboxes.first { $0.id == id }
    }

    /// The Resend inbox that owns a given draft.
    func inboxID(forDraft draftID: String) -> String? {
        if isUnified { return draftInboxID[draftID] }
        return selectedInboxID
    }

    /// The `Inbox` object that owns a given draft.
    func inbox(forDraft draftID: String) -> Inbox? {
        guard let id = inboxID(forDraft: draftID) else { return nil }
        return inboxes.first { $0.id == id }
    }

    /// Short label & palette index for subtle mailbox pills in unified mode. `nil` in single-inbox mode.
    func inboxBadge(for inboxID: String?) -> (label: String, colorHex: String)? {
        guard isUnified, let inboxID,
              let index = inboxes.firstIndex(where: { $0.id == inboxID }) else { return nil }
        let inbox = inboxes[index]
        let short: String
        if let name = inbox.name, !name.isEmpty {
            short = name
        } else if let local = inbox.emailAddress.split(separator: "@").first, !local.isEmpty {
            short = String(local)
        } else {
            short = inbox.emailAddress
        }
        let palette = ["#38A3FF", "#A855F7", "#22C55E", "#F97316", "#EC4899", "#14B8A6"]
        return (short, palette[index % palette.count])
    }

    private static let unifiedLanePrefix = "unified:"

    private static func unifiedLaneID(forName name: String) -> String {
        unifiedLanePrefix + name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Maps every raw Resend label ID to its lane ID (identity in single-inbox mode; canonical
    /// name-based ID in unified mode so matching lanes across mailboxes share one column).
    private var labelToLaneID: [String: String] {
        // Touch tracked inputs so @Observable still records the dependency on cache hits.
        _ = (selectedInboxID, inboxes.isEmpty, labels.isEmpty)
        if let cached = cachedLabelToLaneID { return cached }
        var map: [String: String] = [:]
        if isUnified {
            for label in labels where !label.name.lowercased().hasPrefix(Self.reservedLabelPrefix) {
                map[label.id] = Self.unifiedLaneID(forName: label.name)
            }
        } else {
            for label in labels where !label.name.lowercased().hasPrefix(Self.reservedLabelPrefix) {
                map[label.id] = label.id
            }
        }
        cachedLabelToLaneID = map
        return map
    }

    var lanes: [Lane] {
        _ = (selectedInboxID, inboxes.isEmpty, labels.isEmpty, labelsByInbox.isEmpty, laneSettings.order.isEmpty)
        if let cached = cachedLanes { return cached }

        let computed: [Lane]
        if isUnified {
            var seen = Set<String>()
            var grouped: [Lane] = []
            // Preserve each inbox's saved lane order while merging lanes with matching names.
            for inbox in inboxes {
                let settings = LaneSettingsStore.load(inboxID: inbox.id)
                let inboxLabels = (labelsByInbox[inbox.id] ?? [])
                    .filter { !$0.name.lowercased().hasPrefix(Self.reservedLabelPrefix) }
                    .sorted { a, b in
                        let ia = settings.order.firstIndex(of: a.id) ?? .max
                        let ib = settings.order.firstIndex(of: b.id) ?? .max
                        return ia != ib ? ia < ib : a.createdAt < b.createdAt
                    }
                for label in inboxLabels {
                    let id = Self.unifiedLaneID(forName: label.name)
                    if seen.insert(id).inserted {
                        let desc = laneSettings.descriptions[id] ?? settings.descriptions[label.id] ?? ""
                        grouped.append(Lane(id: id, name: label.name, colorHex: label.color, description: desc))
                    }
                }
            }
            let unifiedOrder = laneSettings.order
            if unifiedOrder.isEmpty {
                computed = grouped
            } else {
                computed = grouped.sorted { a, b in
                    let ia = unifiedOrder.firstIndex(of: a.id) ?? .max
                    let ib = unifiedOrder.firstIndex(of: b.id) ?? .max
                    return ia != ib ? ia < ib : false
                }
            }
        } else {
            let order = laneSettings.order
            computed = labels
                .filter { !$0.name.lowercased().hasPrefix(Self.reservedLabelPrefix) }
                .sorted { a, b in
                    let ia = order.firstIndex(of: a.id) ?? .max
                    let ib = order.firstIndex(of: b.id) ?? .max
                    return ia != ib ? ia < ib : a.createdAt < b.createdAt
                }
                .map { Lane(id: $0.id, name: $0.name, colorHex: $0.color, description: laneSettings.descriptions[$0.id] ?? "") }
        }
        cachedLanes = computed
        cachedLanesByID = Dictionary(computed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return computed
    }

    var columns: [Column] { [.inbox] + lanes.map { .lane($0.id) } }

    /// The stacks shown on the board. Inbox only appears while it has unsorted mail, so an
    /// empty Inbox doesn't take up space. Menus and ⌘K still use `columns` so mail can always
    /// be moved back to Inbox.
    var boardColumns: [Column] {
        let laneColumns = lanes.map { Column.lane($0.id) }
        return hasUnsortedMail ? [.inbox] + laneColumns : laneColumns
    }

    var hasUnsortedMail: Bool {
        !threads(in: .inbox).isEmpty
    }

    func lane(_ id: String) -> Lane? {
        _ = lanes
        return cachedLanesByID?[id]
    }

    /// Ensures a thread referenced by a push/local notification or deep link can open cleanly even
    /// if it was already archived, trashed, marked spam, or lives in another mailbox.
    func prepareThreadForViewing(inboxID: String, threadID: String) async {
        threadInboxID[threadID] = inboxID
        if !isUnified, inboxID != selectedInboxID {
            await switchInbox(to: inboxID)
            await Task.yield()
        } else if thread(threadID) == nil {
            await refresh()
        }
        await ensureThreadSummaryLoaded(inboxID: inboxID, threadID: threadID)
    }

    /// Loads a thread's live folder/labels and messages into `offBoard` when it isn't on the
    /// current board (e.g. a deep link or macOS pop-out window pointing at an archived thread).
    func ensureThreadSummaryLoaded(inboxID: String, threadID: String) async {
        threadInboxID[threadID] = inboxID
        guard thread(threadID) == nil, let client else { return }

        async let detail = try? client.getThread(inboxID: inboxID, threadID: threadID, priority: .user)
        async let loadedEmails = try? emails(in: threadID, inboxID: inboxID, forceRefresh: true, requestPriority: .user)
        let (fetchedDetail, fetchedEmails) = await (detail, loadedEmails)
        let messages = fetchedEmails ?? []
        guard fetchedDetail != nil || !messages.isEmpty else { return }

        let latest = messages.last(where: { $0.direction == "inbound" }) ?? messages.last
        let summary = ThreadSummary(
            id: fetchedDetail?.id ?? threadID,
            subject: fetchedDetail?.subject ?? latest?.subject,
            from: latest?.from,
            to: latest?.to ?? [],
            labels: fetchedDetail?.labels ?? [],
            emailCount: max(messages.count, 1),
            hasAttachment: messages.contains { !$0.attachments.isEmpty },
            read: fetchedDetail?.read ?? latest?.read ?? true,
            receivedAt: latest?.receivedAt ?? .now,
            folder: fetchedDetail?.folder ?? .archive
        )
        offBoard[threadID] = summary
        threadInboxID[threadID] = inboxID
    }

    /// A thread on the board, or one opened from search that isn't on it (archived mail).
    func thread(_ id: String) -> ThreadSummary? {
        _ = threads.isEmpty
        if cachedThreadsByID == nil {
            cachedThreadsByID = Dictionary(threads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        if let onBoard = cachedThreadsByID?[id] { return onBoard }
        if let opened = offBoard[id] { return opened }
        for list in folderThreads.values {
            if let found = list.first(where: { $0.id == id }) { return found }
        }
        return nil
    }

    /// Partitions every board thread into its column(s) in a single pass, resolving merged groups
    /// once so SwiftUI redraws don't rescan `threads` for every column and card.
    private func threadsByColumnMap() -> [Column: [ThreadSummary]] {
        let map = labelToLaneID
        _ = (threads.isEmpty, annotations.merges.isEmpty)
        if let cached = cachedThreadsByColumn { return cached }

        var buckets: [Column: [ThreadSummary]] = [:]
        let hasMerges = !annotations.merges.isEmpty
        var cardFor: [String: String] = [:]
        var unreadGroups = Set<String>()
        if hasMerges {
            // `threads` is newest first, so the first member seen is the group's card.
            for thread in threads {
                guard let group = annotations.group(containing: thread.id) else { continue }
                if cardFor[group.id] == nil { cardFor[group.id] = thread.id }
                if !thread.read { unreadGroups.insert(group.id) }
            }
        }

        for thread in threads {
            var card = thread
            if hasMerges, let group = annotations.group(containing: thread.id) {
                guard cardFor[group.id] == thread.id else { continue }
                card.read = !unreadGroups.contains(group.id)
            }
            var placed = false
            var seenLanes = Set<String>()
            for label in thread.labels {
                if let laneID = map[label.id], seenLanes.insert(laneID).inserted {
                    buckets[.lane(laneID), default: []].append(card)
                    placed = true
                }
            }
            if !placed {
                buckets[.inbox, default: []].append(card)
            }
        }

        cachedThreadsByColumn = buckets
        return buckets
    }

    /// The cards in a column. A merged group shows as one card: its most recently active thread,
    /// unread if any thread in the group is.
    func threads(in column: Column) -> [ThreadSummary] {
        threadsByColumnMap()[column] ?? []
    }

    /// The cards on the board that hold unread mail, across every lane.
    var unreadCards: [ThreadSummary] {
        let buckets = threadsByColumnMap()
        let cols = columns
        if let cached = cachedUnreadCards { return cached }
        let unread = cols.flatMap { buckets[$0] ?? [] }.filter { !$0.read }
        cachedUnreadCards = unread
        return unread
    }

    /// Who put this thread where it is, for the New tab: the sorter that filed it, or "Left for
    /// you" when the sorter read it and left it in Inbox. `nil` when the sorter had no part in
    /// where it is now (it hasn't been read yet, or you moved it since).
    func sortCredit(for thread: ThreadSummary) -> String? {
        guard let record = stats.sorts[thread.id] else { return nil }
        switch (record.outcome, column(of: thread)) {
        case (.stayed, .inbox): return "Left for you"
        case (.lane, .lane(let laneID)) where record.laneID == laneID: return record.sorter.title
        default: return nil
        }
    }

    // MARK: Merged threads

    /// Every thread merged with this one, itself included.
    func members(of threadID: String) -> [String] {
        annotations.group(containing: threadID)?.threadIDs ?? [threadID]
    }

    func mergeCount(for threadID: String) -> Int { members(of: threadID).count }

    /// The threads an action on these cards touches: each one and everything merged with it.
    private func expand(_ threadIDs: [String]) -> [String] {
        var seen = Set<String>()
        return threadIDs.flatMap(members(of:)).filter { seen.insert($0).inserted }
    }

    /// Merges the threads (and anything already merged with them) into one conversation, and
    /// brings them all into the lane of the most recent one so the group has a single home.
    func merge(threadIDs: [String]) async {
        await history.perform { await applyMerge(threadIDs) }
    }

    private func applyMerge(_ threadIDs: [String]) async -> UndoStep? {
        let ids = expand(threadIDs)
        guard ids.count >= 2 else { return nil }

        let previous = annotations.merges
        let previousDeleted = annotations.deletedMerges
        let replaced = previous.filter { $0.threadIDs.contains(where: ids.contains) }
        let kept = previous.filter { !$0.threadIDs.contains(where: ids.contains) }
        let now = Date.now
        let newGroup = MergeGroup(id: UUID().uuidString, threadIDs: ids, modifiedAt: now)
        setMerges(kept + [newGroup], removedIDs: replaced.map(\.id), at: now)

        var moves: UndoStep?
        if let newest = threads.first(where: { ids.contains($0.id) }) {
            let home = column(of: newest)
            moves = await file(ids.filter { $0 != newest.id }.map { Filing(threadID: $0, column: home, teaches: false) }, title: "Merge")
        }
        return step("Merge") {
            _ = await moves?.reverse()
            let undoTime = Date.now
            let replacedIDs = Set(replaced.map(\.id))
            let restored = previous.map { group -> MergeGroup in
                var updated = group
                if replacedIDs.contains(group.id) { updated.modifiedAt = undoTime }
                return updated
            }
            var nextDeleted = previousDeleted
            nextDeleted[newGroup.id] = undoTime
            for id in replacedIDs { nextDeleted[id] = nil }
            self.restoreMerges(restored, deletedMerges: nextDeleted, at: undoTime)
            return self.step("Merge") { await self.applyMerge(ids) }
        }
    }

    func unmerge(threadID: String) {
        history.add(applyUnmerge(threadID))
    }

    private func applyUnmerge(_ threadID: String) -> UndoStep? {
        guard let group = annotations.group(containing: threadID) else { return nil }
        let previous = annotations.merges
        let previousDeleted = annotations.deletedMerges
        let now = Date.now
        setMerges(previous.filter { $0.id != group.id }, removedIDs: [group.id], at: now)
        return step("Unmerge") {
            let undoTime = Date.now
            let restored = previous.map { existing -> MergeGroup in
                guard existing.id == group.id else { return existing }
                var updated = existing
                updated.modifiedAt = undoTime
                return updated
            }
            var nextDeleted = previousDeleted
            nextDeleted[group.id] = nil
            self.restoreMerges(restored, deletedMerges: nextDeleted, at: undoTime)
            return self.step("Unmerge") { self.applyUnmerge(threadID) }
        }
    }

    private func setMerges(_ merges: [MergeGroup], removedIDs: [String] = [], at date: Date = .now) {
        annotations.merges = merges
        annotations.mergesModifiedAt = date
        for id in removedIDs {
            annotations.deletedMerges[id] = date
        }
        saveAnnotations()
    }

    private func restoreMerges(_ merges: [MergeGroup], deletedMerges: [String: Date], at date: Date = .now) {
        annotations.merges = merges
        annotations.mergesModifiedAt = date
        annotations.deletedMerges = deletedMerges
        saveAnnotations()
    }

    // MARK: Notes

    /// Notes on this thread and anything merged with it, oldest first.
    func notes(for threadID: String) -> [ThreadNote] {
        let ids = members(of: threadID)
        return annotations.notes.filter { ids.contains($0.threadID) }
    }

    /// Saves a note, copying any picked files into Stacks' storage first.
    func addNote(threadID: String, text: String, files: [URL]) async {
        await history.perform {
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            var attachments: [NoteAttachment] = []
            var problems: [String] = []
            for file in files {
                do {
                    attachments.append(try await Task.detached { try NoteFiles.add(file) }.value)
                } catch {
                    problems.append(error.localizedDescription)
                }
            }
            if !problems.isEmpty { errorMessage = "Couldn't attach: " + problems.joined(separator: " ") }
            guard !text.isEmpty || !attachments.isEmpty else { return nil }

            let thread = self.thread(threadID)
            let owner = self.inboxID(for: threadID)
            let note = ThreadNote(
                id: UUID().uuidString,
                threadID: threadID,
                text: text,
                attachments: attachments,
                createdAt: .now,
                modifiedAt: .now,
                sender: thread.map(self.senderName(of:)),
                subject: thread?.subject,
                inboxID: owner
            )
            annotations.notes.append(note)
            saveAnnotations(for: threadID)
            return noteStep(note, title: "Add Note")
        }
    }

    /// Ensures emails referenced by notes (including archived ones) are loaded and associated,
    /// backfills cached metadata for older notes, and drops notes whose email was moved to Trash.
    func ensureNoteThreadsLoaded(forceRefresh: Bool = false) async {
        let notes = annotations.notes
        guard !notes.isEmpty else { return }

        let needsArchive = forceRefresh || notes.contains { thread($0.threadID) == nil }
        if needsArchive, forceRefresh || folderThreads[.archive] == nil {
            await loadFolder(.archive)
        }
        let stillMissing = notes.contains { thread($0.threadID) == nil }
        if stillMissing, forceRefresh || folderThreads[.trash] == nil {
            await loadFolder(.trash)
        }

        let trashedIDs = Set((folderThreads[.trash] ?? []).map(\.id))
        var touchedThreads = Set<String>()
        for note in annotations.notes where trashedIDs.contains(note.threadID) {
            removeNote(note)
        }

        // Backfill sender/subject/inboxID on any note whose thread is now known so it never
        // appears orphaned even before Archive finishes loading on a future launch.
        for index in annotations.notes.indices {
            let note = annotations.notes[index]
            guard let found = thread(note.threadID) else { continue }
            let resolvedSender = senderName(of: found)
            let resolvedSubject = found.subject
            let resolvedInbox = inboxID(for: note.threadID)
            if note.sender != resolvedSender || note.subject != resolvedSubject || note.inboxID != resolvedInbox {
                annotations.notes[index].sender = resolvedSender
                annotations.notes[index].subject = resolvedSubject
                annotations.notes[index].inboxID = resolvedInbox
                touchedThreads.insert(note.threadID)
            }
        }
        for id in touchedThreads {
            saveAnnotations(for: id)
        }
    }

    /// The note's attachment files are set aside rather than deleted, so Undo can restore them.
    func deleteNote(_ note: ThreadNote) {
        removeNote(note)
        history.add(step("Delete Note") { self.restoreNote(note, title: "Delete Note") })
    }

    private func removeNote(_ note: ThreadNote) {
        annotations.notes.removeAll { $0.id == note.id }
        annotations.deletedNotes[note.id] = .now
        saveAnnotations(for: note.threadID)
        moveNoteFiles(note.attachments, aside: true)
    }

    /// Puts a deleted note back. It returns under a new ID: the old one is marked deleted, and
    /// that mark travels to your other devices, which would delete the note again.
    private func restoreNote(_ note: ThreadNote, title: String) -> UndoStep {
        let restored = ThreadNote(
            id: UUID().uuidString,
            threadID: note.threadID,
            text: note.text,
            attachments: note.attachments,
            createdAt: note.createdAt,
            modifiedAt: .now,
            sender: note.sender,
            subject: note.subject,
            inboxID: note.inboxID
        )
        annotations.notes.append(restored)
        annotations.notes.sort { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        saveAnnotations(for: note.threadID)
        moveNoteFiles(note.attachments, aside: false)
        return noteStep(restored, title: title)
    }

    /// The step that takes a note away again; reversing that puts it back.
    private func noteStep(_ note: ThreadNote, title: String) -> UndoStep {
        step(title) {
            self.removeNote(note)
            return self.step(title) { self.restoreNote(note, title: title) }
        }
    }

    private func moveNoteFiles(_ attachments: [NoteAttachment], aside: Bool) {
        guard !attachments.isEmpty else { return }
        let previous = noteFileWork
        noteFileWork = Task.detached(priority: .utility) {
            await previous?.value
            for attachment in attachments {
                if aside { NoteFiles.stash(attachment) } else { NoteFiles.unstash(attachment) }
            }
        }
    }

    /// The lane a thread currently sits in.
    func column(of thread: ThreadSummary) -> Column {
        let map = labelToLaneID
        return thread.labels.compactMap { map[$0.id] }.first.map { .lane($0) } ?? .inbox
    }

    // MARK: Setup

    /// Verifies the key against Resend before storing it.
    func connect(resendAPIKey rawKey: String) async -> Bool {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = ResendClient(apiKey: key)
        do {
            let found = try await candidate.listInboxes()
            let status = Keychain.save(key, for: .resendAPIKey)
            guard status == errSecSuccess else {
                let reason = SecCopyErrorMessageString(status, nil) as String? ?? "unknown error"
                errorMessage = "Couldn't save the key to the Keychain (\(status): \(reason))."
                return false
            }
            client = candidate
            inboxes = found
            lastInboxesFetchAt = .now
            hasResendKey = true
            if selectedInboxID == nil || !found.contains(where: { $0.id == selectedInboxID }) {
                selectInbox(found.first?.id)
            }
            await refresh()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func disconnect() {
        let existingClient = client
        Task { await PushManager.shared.disable(using: existingClient) }
        Keychain.delete(.resendAPIKey)
        resetSessionState()
    }

    /// Signs out completely and resets every local setting, key, proxy session, and log on this device.
    func logOut() async {
        let existingClient = client
        await PushManager.shared.disable(using: existingClient)
        PrivacyProxy.signOutAccess()
        DiagnosticsLog.setEnabled(false)
        DiagnosticsLog.clear()
        Keychain.deleteAll()

        // Remove each key individually rather than `removePersistentDomain`, which can stall
        // live `@AppStorage` bindings in an open Settings window until the app relaunches.
        if let domain = Bundle.main.bundleIdentifier,
           let saved = UserDefaults.standard.persistentDomain(forName: domain) {
            for key in saved.keys {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        selectedInboxID = nil
        defaultInboxID = nil
        laneSettings = LaneSettings()
        resetSessionState()
    }

    private func resetSessionState() {
        client = nil
        hasResendKey = false
        inboxes = []
        labels = []
        labelsByInbox = [:]
        threads = []
        threadInboxID = [:]
        drafts = []
        draftInboxID = [:]
        draftsError = nil
        decisions = [:]
        threadSummaries = [:]
        summarizingThreads = []
        summaryErrors = [:]
        triageMemory = TriageMemory()
        annotations = Annotations()
        annotationsByInbox = [:]
        unifiedAnnotations = Annotations()
        offBoard = [:]
        prefetchTask?.cancel()
        prefetchTask = nil
        autoSortTask?.cancel()
        autoSortTask = nil
        connectivityRetryTask?.cancel()
        connectivityRetryTask = nil
        wakeRefreshTask?.cancel()
        wakeRefreshTask = nil
        connectivityStatus = .online
        connectivityRetryAttempts = 0
        awakeOfflineSeconds = 0
        senderNamesSaveTask?.cancel()
        senderNamesSaveTask = nil
        pendingSenderNamesSave = nil
        for task in inFlightEmails.values { task.cancel() }
        inFlightEmails = [:]
        emailMemory = [:]
        senderNames = [:]
        lastInboxesFetchAt = .distantPast
        lastLabelsFetchAt = [:]
        lastDraftsFetchAt = [:]
        history.clear()
        LocalStore.removeAll()
    }

    func selectInbox(_ id: String?) {
        guard id != selectedInboxID else { return }
        flushPendingSenderNames()
        selectedInboxID = id
        lastLabelsFetchAt = [:]
        lastDraftsFetchAt = [:]
        UserDefaults.standard.set(id, forKey: Self.selectedInboxKey)
        laneSettings = id.map(LaneSettingsStore.load(inboxID:)) ?? LaneSettings()
        history.clear()
        restoreLocal(inboxID: id)
    }

    // MARK: Sync

    func switchInbox(to id: String) async {
        selectInbox(id)
        await refresh()
    }

    /// Refreshes only when no refresh is already running and the last successful refresh is older
    /// than `minimumAge`. Used for lifecycle and timer triggers so brief focus changes or launch
    /// races don't fire redundant network passes.
    func refreshIfStale(minimumAge: TimeInterval) async {
        guard !isRefreshing else { return }
        if let lastRefreshed, Date.now.timeIntervalSince(lastRefreshed) < minimumAge { return }
        await refresh()
    }

    /// Cancels speculative prefetching and automatic background sorting when the app moves to the
    /// background, flushing any coalesced disk writes first.
    func pauseBackgroundWork() {
        prefetchTask?.cancel()
        prefetchTask = nil
        autoSortTask?.cancel()
        autoSortTask = nil
        connectivityRetryTask?.cancel()
        connectivityRetryTask = nil
        wakeRefreshTask?.cancel()
        wakeRefreshTask = nil
        if case .reconnecting = connectivityStatus {
            connectivityStatus = .online
            connectivityRetryAttempts = 0
            awakeOfflineSeconds = 0
        }
        flushPendingSenderNames()
    }

    /// Pauses connectivity retries when the Mac goes to sleep so asleep time isn't counted
    /// toward the awake offline threshold.
    func handleSystemSleep() {
        connectivityRetryTask?.cancel()
        connectivityRetryTask = nil
        wakeRefreshTask?.cancel()
        wakeRefreshTask = nil
        awakeOfflineSeconds = 0
        connectivityRetryAttempts = 0
        if case .reconnecting = connectivityStatus {
            connectivityStatus = .online
        }
    }

    /// Gives Wi-Fi a short breather after macOS wakes from sleep before checking Resend, so
    /// routine lid-open reconnects never trigger offline errors.
    func handleSystemWake() {
        connectivityRetryTask?.cancel()
        connectivityRetryTask = nil
        wakeRefreshTask?.cancel()
        wakeRefreshTask = nil
        awakeOfflineSeconds = 0
        connectivityRetryAttempts = 0
        if case .reconnecting = connectivityStatus {
            connectivityStatus = .online
        }
        wakeRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, let self else { return }
            await self.refreshIfStale(minimumAge: 10)
        }
    }

    /// Immediately retries when `NWPathMonitor` reports that a network path is available again.
    func handleNetworkRestored() async {
        guard hasResendKey, connectivityStatus != .online else { return }
        connectivityRetryTask?.cancel()
        connectivityRetryTask = nil
        await refresh(autoSort: true, userInitiated: false)
    }

    /// Triggered by clicking the subtle Offline indicator pill to check connectivity right away.
    func retryConnection() async {
        connectivityRetryTask?.cancel()
        connectivityRetryTask = nil
        await refresh(autoSort: true, userInitiated: true)
    }

    /// If a refresh is requested while one is running (e.g. you switch inboxes mid-load),
    /// another pass runs right after so the latest selection always loads.
    func refresh(autoSort: Bool = true, userInitiated: Bool = false, backoffDelay: TimeInterval = 0) async {
        guard let client else { return }
        guard !isRefreshing else {
            refreshRequested = true
            if !autoSort { suppressAutoSortOnCurrentRefresh = true }
            if userInitiated { userInitiatedRefreshPending = true }
            return
        }
        isRefreshing = true
        suppressAutoSortOnCurrentRefresh = !autoSort
        var currentUserInitiated = userInitiated
        var currentBackoffDelay = backoffDelay
        defer {
            isRefreshing = false
            suppressAutoSortOnCurrentRefresh = false
            userInitiatedRefreshPending = false
        }

        repeat {
            refreshRequested = false
            await performRefresh(
                client,
                runAutoSort: !suppressAutoSortOnCurrentRefresh,
                userInitiated: currentUserInitiated,
                backoffDelay: currentBackoffDelay
            )
            currentUserInitiated = userInitiatedRefreshPending
            userInitiatedRefreshPending = false
            currentBackoffDelay = 0
        } while refreshRequested

        if sortAfterRefreshRequested {
            sortAfterRefreshRequested = false
            await sortUnsortedAfterRefresh()
        }
    }

    /// Checks Resend for new mail and immediately sorts any Inbox messages that haven't been
    /// sorted yet. Used by the Refresh button and ⌘R so one action both fetches and files new mail.
    func refreshAndSort() async {
        guard client != nil else { return }
        if isRefreshing {
            refreshRequested = true
            suppressAutoSortOnCurrentRefresh = true
            sortAfterRefreshRequested = true
            userInitiatedRefreshPending = true
            return
        }
        await refresh(autoSort: false, userInitiated: true)
        await sortUnsortedAfterRefresh()
    }

    @ObservationIgnored private var refreshRequested = false
    @ObservationIgnored private var suppressAutoSortOnCurrentRefresh = false
    @ObservationIgnored private var sortAfterRefreshRequested = false
    @ObservationIgnored private var userInitiatedRefreshPending = false
    @ObservationIgnored private var connectivityRetryTask: Task<Void, Never>?
    @ObservationIgnored private var wakeRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var connectivityRetryAttempts = 0
    @ObservationIgnored private var awakeOfflineSeconds: TimeInterval = 0
    /// Wait ~2 minutes of awake exponential-backoff retries before surfacing the Offline indicator.
    private static let offlineGraceDuration: TimeInterval = 120
    /// Exponential backoff steps in seconds (5 + 10 + 20 + 40 + 60 = 135s before surfacing).
    private static let retryBackoffSchedule: [TimeInterval] = [5, 10, 20, 40, 60]

    private func markOnline() {
        connectivityRetryTask?.cancel()
        connectivityRetryTask = nil
        connectivityRetryAttempts = 0
        awakeOfflineSeconds = 0
        if connectivityStatus != .online {
            DiagnosticsLog.record(.info, category: "Network", "Connection to Resend restored")
            connectivityStatus = .online
        }
    }

    private func recordConnectivityFailure(_ error: Error, userInitiated: Bool, backoffDelay: TimeInterval = 0) {
        let wasShowingIndicator = connectivityStatus.showsIndicator
        let since = connectivityStatus.offlineSince ?? .now
        connectivityRetryAttempts += 1
        awakeOfflineSeconds += backoffDelay

        let shouldSurface = userInitiated || awakeOfflineSeconds >= Self.offlineGraceDuration
        if shouldSurface {
            connectivityStatus = .offline(since: since, lastError: error.localizedDescription)
            if userInitiated && wasShowingIndicator {
                showToast("Still offline — retrying automatically")
            }
        } else {
            connectivityStatus = .reconnecting(since: since, attempts: connectivityRetryAttempts)
        }

        let delayIndex = min(max(connectivityRetryAttempts - 1, 0), Self.retryBackoffSchedule.count - 1)
        let nextDelay = Self.retryBackoffSchedule[delayIndex]
        DiagnosticsLog.record(
            .warning,
            category: "Network",
            "Connectivity error (attempt \(connectivityRetryAttempts), awakeOffline=\(Int(awakeOfflineSeconds))s, retrying in \(Int(nextDelay))s): \(error.localizedDescription)"
        )

        connectivityRetryTask?.cancel()
        connectivityRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(nextDelay))
            guard !Task.isCancelled, let self else { return }
            await self.refresh(autoSort: true, userInitiated: false, backoffDelay: nextDelay)
        }
    }
    /// Inboxes, labels, and drafts change far less often than threads; skip re-fetching them on
    /// every routine refresh so multi-inbox and multi-device polling stays well under Resend's
    /// 10 req/s team rate limit.
    private static let inboxesRefreshInterval: TimeInterval = 10 * 60
    private static let labelsRefreshInterval: TimeInterval = 5 * 60
    private static let draftsRefreshInterval: TimeInterval = 10 * 60
    @ObservationIgnored private var lastInboxesFetchAt: Date = .distantPast
    @ObservationIgnored private var lastLabelsFetchAt: [String: Date] = [:]
    @ObservationIgnored private var lastDraftsFetchAt: [String: Date] = [:]

    private func performRefresh(
        _ client: ResendClient,
        runAutoSort: Bool,
        userInitiated: Bool,
        backoffDelay: TimeInterval
    ) async {
        do {
            let now = Date.now
            if inboxes.isEmpty || now.timeIntervalSince(lastInboxesFetchAt) > Self.inboxesRefreshInterval {
                inboxes = try await client.listInboxes()
                lastInboxesFetchAt = .now
            }
            if selectedInboxID == nil || (selectedInboxID != Self.allInboxesID && !inboxes.contains(where: { $0.id == selectedInboxID })) {
                selectInbox(inboxes.first?.id)
            } else if selectedInboxID == Self.allInboxesID, inboxes.count <= 1 {
                selectInbox(inboxes.first?.id)
            }
            guard let inboxID = selectedInboxID else { return }

            if isUnified {
                await performUnifiedRefresh(
                    client,
                    runAutoSort: runAutoSort,
                    userInitiated: userInitiated,
                    backoffDelay: backoffDelay
                )
                return
            }

            let needLabels = labelsByInbox[inboxID] == nil
                || now.timeIntervalSince(lastLabelsFetchAt[inboxID] ?? .distantPast) > Self.labelsRefreshInterval
            let needDrafts = now.timeIntervalSince(lastDraftsFetchAt[inboxID] ?? .distantPast) > Self.draftsRefreshInterval
            let cachedLabels = labelsByInbox[inboxID] ?? labels

            async let fetchedLabels: [InboxLabel] = needLabels
                ? try await client.listLabels(inboxID: inboxID)
                : cachedLabels
            async let fetchedThreads = client.recentThreads(inboxID: inboxID)
            async let fetchedDrafts: Result<[InboxDraft], Error>? = {
                guard needDrafts else { return nil }
                do { return .success(try await client.listDrafts(inboxID: inboxID, priority: .background)) }
                catch { return .failure(error) }
            }()
            let (newLabels, newThreads, draftResult) = try await (fetchedLabels, fetchedThreads, fetchedDrafts)
            guard inboxID == selectedInboxID else { return }
            if needLabels {
                labels = newLabels
                labelsByInbox = [inboxID: newLabels]
                lastLabelsFetchAt[inboxID] = .now
            }
            threads = newThreads
            threadInboxID = Dictionary(uniqueKeysWithValues: newThreads.map { ($0.id, inboxID) })
            if let draftResult {
                switch draftResult {
                case .success(let list):
                    drafts = Self.sortedDrafts(list)
                    draftInboxID = Dictionary(uniqueKeysWithValues: list.map { ($0.id, inboxID) })
                    draftsError = nil
                    lastDraftsFetchAt[inboxID] = .now
                case .failure(let error) where !(error is CancellationError):
                    draftsError = error.localizedDescription
                case .failure:
                    break
                }
            }
            lastRefreshed = .now
            markOnline()
            didRefresh(inboxID: inboxID, runAutoSort: runAutoSort)
        } catch is CancellationError {
            return
        } catch {
            if NetworkMonitor.isConnectivityError(error) {
                recordConnectivityFailure(error, userInitiated: userInitiated, backoffDelay: backoffDelay)
            } else {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func performUnifiedRefresh(
        _ client: ResendClient,
        runAutoSort: Bool,
        userInitiated: Bool,
        backoffDelay: TimeInterval
    ) async {
        let targets = inboxes
        let now = Date.now
        struct InboxFetchPlan: Sendable {
            let inboxID: String
            let needLabels: Bool
            let needDrafts: Bool
            let cachedLabels: [InboxLabel]
            let cachedDrafts: [InboxDraft]
        }
        let plans = targets.map { inbox in
            InboxFetchPlan(
                inboxID: inbox.id,
                needLabels: labelsByInbox[inbox.id] == nil
                    || now.timeIntervalSince(lastLabelsFetchAt[inbox.id] ?? .distantPast) > Self.labelsRefreshInterval,
                needDrafts: now.timeIntervalSince(lastDraftsFetchAt[inbox.id] ?? .distantPast) > Self.draftsRefreshInterval,
                cachedLabels: labelsByInbox[inbox.id] ?? [],
                cachedDrafts: drafts.filter { draftInboxID[$0.id] == inbox.id }
            )
        }
        struct InboxBatch: Sendable {
            let inboxID: String
            let labels: [InboxLabel]
            let fetchedLabels: Bool
            let threads: [ThreadSummary]
            let drafts: Result<[InboxDraft], Error>
            let fetchedDrafts: Bool
        }
        var batches: [InboxBatch] = []
        var firstError: Error?

        await withTaskGroup(of: Result<InboxBatch, Error>.self) { group in
            for plan in plans {
                group.addTask {
                    do {
                        async let labels: [InboxLabel] = plan.needLabels
                            ? try await client.listLabels(inboxID: plan.inboxID)
                            : plan.cachedLabels
                        async let threads = client.recentThreads(inboxID: plan.inboxID)
                        async let drafts: Result<[InboxDraft], Error> = {
                            guard plan.needDrafts else { return .success(plan.cachedDrafts) }
                            do { return .success(try await client.listDrafts(inboxID: plan.inboxID, priority: .background)) }
                            catch { return .failure(error) }
                        }()
                        return .success(InboxBatch(
                            inboxID: plan.inboxID,
                            labels: try await labels,
                            fetchedLabels: plan.needLabels,
                            threads: try await threads,
                            drafts: await drafts,
                            fetchedDrafts: plan.needDrafts
                        ))
                    } catch {
                        return .failure(error)
                    }
                }
            }
            for await result in group {
                switch result {
                case .success(let batch): batches.append(batch)
                case .failure(let error) where !(error is CancellationError):
                    if firstError == nil { firstError = error }
                case .failure: break
                }
            }
        }

        guard selectedInboxID == Self.allInboxesID else { return }
        if batches.isEmpty, let firstError {
            if NetworkMonitor.isConnectivityError(firstError) {
                recordConnectivityFailure(firstError, userInitiated: userInitiated, backoffDelay: backoffDelay)
            } else {
                errorMessage = firstError.localizedDescription
            }
            return
        }

        var allLabels: [InboxLabel] = []
        var allThreads: [ThreadSummary] = []
        var allDrafts: [InboxDraft] = []
        var newLabelsByInbox: [String: [InboxLabel]] = [:]
        var newThreadInbox = threadInboxID
        var newDraftInbox: [String: String] = [:]
        var draftError: String?

        for batch in batches {
            newLabelsByInbox[batch.inboxID] = batch.labels
            if batch.fetchedLabels { lastLabelsFetchAt[batch.inboxID] = .now }
            allLabels += batch.labels
            for thread in batch.threads {
                newThreadInbox[thread.id] = batch.inboxID
                allThreads.append(thread)
            }
            switch batch.drafts {
            case .success(let list):
                if batch.fetchedDrafts { lastDraftsFetchAt[batch.inboxID] = .now }
                for draft in list {
                    newDraftInbox[draft.id] = batch.inboxID
                    allDrafts.append(draft)
                }
            case .failure(let error) where !(error is CancellationError):
                draftError = draftError ?? error.localizedDescription
            case .failure:
                break
            }
        }

        labels = allLabels
        labelsByInbox = newLabelsByInbox
        threads = allThreads.sorted { $0.receivedAt > $1.receivedAt }
        threadInboxID = newThreadInbox
        drafts = Self.sortedDrafts(allDrafts)
        draftInboxID = newDraftInbox
        draftsError = allDrafts.isEmpty ? draftError : nil
        lastRefreshed = .now
        markOnline()
        didRefresh(inboxID: Self.allInboxesID, runAutoSort: runAutoSort)
    }

    /// Saves the fresh board, forgets threads that left it, and sorts whatever arrived.
    private func didRefresh(inboxID: String, runAutoSort: Bool) {
        saveBoard()
        LocalStore.saveInboxes(inboxes)
        syncFromCloud()
        if stats.noteArrivals(threads) { saveStats() }

        let loaded = Set(threads.map(\.id))
        let newlyArrivedForOTP: [ThreadSummary]
        if let seen = seenThreadIDsForOTP {
            let cutoff = Date.now.addingTimeInterval(-10 * 60)
            newlyArrivedForOTP = threads.filter { !$0.read && !seen.contains($0.id) && $0.receivedAt >= cutoff }
            seenThreadIDsForOTP = seen.union(loaded)
        } else {
            // First refresh after launch: baseline existing threads so old unread OTPs don't notify.
            seenThreadIDsForOTP = loaded
            newlyArrivedForOTP = []
        }
        offBoard = offBoard.filter { !loaded.contains($0.key) }
        if !isUnified {
            emailMemory = emailMemory.filter { key, _ in
                !key.hasPrefix("\(inboxID)/") || loaded.contains(String(key.dropFirst(inboxID.count + 1)))
            }
        }
        prefetchEmails(inboxID: inboxID)
        let previousHandled = triageMemory.handled
        if triageMemory.handled == nil {
            // First refresh on this device: mail already sitting in Inbox is the backlog, not new
            // mail. Leave it for "Sort Inbox" instead of sorting hundreds of threads unasked.
            triageMemory.handled = Set(threads(in: .inbox).map(\.id))
        } else {
            triageMemory.handled?.formIntersection(loaded)
        }
        if triageMemory.handled != previousHandled {
            saveTriageMemory()
        }

        if !isUnified {
            Task.detached(priority: .utility) {
                LocalStore.pruneThreadEmails(inboxID: inboxID, keeping: loaded)
            }
        }
        if runAutoSort, autoSortEnabled {
            autoSortTask?.cancel()
            autoSortTask = Task { await sortNewMail() }
        }
        if !newlyArrivedForOTP.isEmpty {
            Task { await checkFreshOTPs(in: newlyArrivedForOTP) }
        }
        Task { await expireOldMail() }
    }

    /// A thread's messages. Served from disk while the thread is unchanged since they were saved;
    /// if Resend can't be reached, an older saved copy is better than nothing.
    /// For a merged group, that's every member's messages in date order.
    func emails(
        in threadID: String,
        inboxID: String? = nil,
        forceRefresh: Bool = false,
        requestPriority: ResendRequestPriority = .user
    ) async throws -> [ThreadEmail] {
        let others = (inboxID ?? selectedInboxID) == selectedInboxID ? members(of: threadID).filter { $0 != threadID } : []
        var all = try await emailsOfOne(threadID, inboxID: inboxID, forceRefresh: forceRefresh, requestPriority: requestPriority)
        guard !others.isEmpty else { return all }
        for id in others {
            // A member that can't be loaded (deleted, say) shouldn't hide the rest.
            all += (try? await emailsOfOne(id, inboxID: inboxID, forceRefresh: forceRefresh, requestPriority: requestPriority)) ?? []
        }
        return all.sorted { $0.receivedAt < $1.receivedAt }
    }

    /// Who a thread is from, as a person would say it: the sender's name when it's known,
    /// otherwise their address.
    func senderName(of thread: ThreadSummary) -> String {
        guard let sender = thread.sender else { return "Unknown sender" }
        return sender.name ?? senderNames[sender.address.lowercased()] ?? sender.address
    }

    private func learnSenderNames(from emails: [ThreadEmail], inboxID: String) {
        guard inboxID == selectedInboxID || isUnified else { return }
        var names = senderNames
        // Oldest first, so the name on the latest email wins if a sender changed theirs.
        for email in emails where email.direction == "inbound" {
            if let name = email.sender.name { names[email.sender.address.lowercased()] = name }
        }
        guard names != senderNames else { return }
        senderNames = names
        scheduleSenderNamesSave(names, inboxID: inboxID)
    }

    /// Coalesces rapid sender-name discoveries during prefetching into a single disk write.
    private func scheduleSenderNamesSave(_ names: [String: String], inboxID: String) {
        if let pending = pendingSenderNamesSave, pending.inboxID != inboxID {
            LocalStore.saveSenderNames(pending.names, inboxID: pending.inboxID)
        }
        pendingSenderNamesSave = (inboxID, names)
        senderNamesSaveTask?.cancel()
        senderNamesSaveTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.flushPendingSenderNames()
        }
    }

    private func flushPendingSenderNames() {
        senderNamesSaveTask?.cancel()
        senderNamesSaveTask = nil
        guard let pending = pendingSenderNamesSave else { return }
        pendingSenderNamesSave = nil
        LocalStore.saveSenderNames(pending.names, inboxID: pending.inboxID)
    }

    /// A thread's messages if they're already in memory and current: no waiting, no spinner.
    func readyEmails(in threadID: String, inboxID: String? = nil) -> [ThreadEmail]? {
        var all: [ThreadEmail] = []
        for id in members(of: threadID) {
            guard let owner = inboxID ?? self.inboxID(for: id),
                  let summary = thread(id),
                  let held = emailMemory["\(owner)/\(id)"], held.matches(summary) else { return nil }
            all += held.emails
        }
        return all.isEmpty ? nil : all.sorted { $0.receivedAt < $1.receivedAt }
    }

    /// Loads likely-to-be-opened board threads in the background after a refresh (from disk when
    /// saved, otherwise from Resend), unread first then newest, so opening mail feels instant
    /// without draining iOS battery over hundreds of older threads. Only Resend is contacted: no
    /// remote images are fetched, so no sender sees anything.
    private func prefetchEmails(inboxID: String) {
        prefetchTask?.cancel()
        #if os(iOS)
        guard !PowerState.shared.shouldConservePower else { return }
        #endif

        let prioritized = threads.filter { !$0.read } + threads.filter(\.read)
        let maxPrefetch: Int
        let maxWarmImages: Int
        let maxConcurrency: Int
        #if os(iOS)
        maxPrefetch = 25
        maxWarmImages = 10
        maxConcurrency = 2
        #else
        maxPrefetch = prioritized.count
        maxWarmImages = 40
        maxConcurrency = 2
        #endif

        var items: [(threadID: String, ownerID: String, warmImages: Bool)] = []
        items.reserveCapacity(min(prioritized.count, maxPrefetch))
        for thread in prioritized {
            guard items.count < maxPrefetch else { break }
            let owner = isUnified ? (threadInboxID[thread.id] ?? "") : inboxID
            guard !owner.isEmpty, emailMemory["\(owner)/\(thread.id)"] == nil else { continue }
            items.append((thread.id, owner, items.count < maxWarmImages))
        }
        guard !items.isEmpty else { return }

        prefetchTask = Task(priority: .utility) { [weak self] in
            // Paced at `.background` priority by `ResendRateLimiter` so prefetching stays well
            // under Resend's per-second team limit and always yields to interactive clicks.
            await withTaskGroup(of: Void.self) { group in
                var next = items.makeIterator()
                func start() {
                    guard let item = next.next() else { return }
                    group.addTask { [weak self] in
                        guard !Task.isCancelled, let self, await self.selectedInboxID == inboxID else { return }
                        #if os(iOS)
                        if await PowerState.shared.shouldConservePower { return }
                        #endif
                        if let loaded = try? await self.emailsOfOne(item.threadID, inboxID: item.ownerID, diskPriority: .utility, requestPriority: .background), item.warmImages {
                            for email in loaded {
                                guard !Task.isCancelled else { return }
                                await PrivateImageLoader.warmFromDisk(key: email.id)
                            }
                        }
                    }
                }
                for _ in 0..<maxConcurrency { start() }
                while await group.next() != nil {
                    if Task.isCancelled { break }
                    #if os(iOS)
                    if PowerState.shared.shouldConservePower { break }
                    #endif
                    start()
                }
            }
        }
    }

    private func emailsOfOne(
        _ threadID: String,
        inboxID: String?,
        forceRefresh: Bool = false,
        diskPriority: TaskPriority = .userInitiated,
        requestPriority: ResendRequestPriority = .user
    ) async throws -> [ThreadEmail] {
        guard let client, let inboxID = inboxID ?? self.inboxID(for: threadID) else { return [] }
        let key = "\(inboxID)/\(threadID)"
        let summary = (inboxID == selectedInboxID || isUnified) ? thread(threadID) : nil
        if !forceRefresh, let held = emailMemory[key], let summary, held.matches(summary) { return held.emails }

        if forceRefresh {
            return try await loadEmailsOfOne(
                client: client,
                threadID: threadID,
                inboxID: inboxID,
                key: key,
                summary: summary,
                forceRefresh: true,
                diskPriority: diskPriority,
                requestPriority: requestPriority
            )
        }

        // Deduplicate concurrent fetches from prefetching, action scanning, and the reader.
        if let existing = inFlightEmails[key] {
            return try await existing.value
        }
        let task = Task<[ThreadEmail], Error> {
            try await self.loadEmailsOfOne(
                client: client,
                threadID: threadID,
                inboxID: inboxID,
                key: key,
                summary: summary,
                forceRefresh: false,
                diskPriority: diskPriority,
                requestPriority: requestPriority
            )
        }
        inFlightEmails[key] = task
        defer { inFlightEmails.removeValue(forKey: key) }
        return try await task.value
    }

    private func loadEmailsOfOne(
        client: ResendClient,
        threadID: String,
        inboxID: String,
        key: String,
        summary: ThreadSummary?,
        forceRefresh: Bool,
        diskPriority: TaskPriority,
        requestPriority: ResendRequestPriority
    ) async throws -> [ThreadEmail] {
        // Decoding a saved thread can take a moment for long HTML; keep it off the main thread.
        let cached: CachedThreadEmails? = if forceRefresh {
            nil
        } else {
            await Task.detached(priority: diskPriority) {
                LocalStore.loadThreadEmails(inboxID: inboxID, threadID: threadID)
            }.value
        }
        if let cached, let summary, cached.matches(summary) {
            emailMemory[key] = cached
            learnSenderNames(from: cached.emails, inboxID: inboxID)
            inspectOTPs(in: cached.emails, threadID: threadID)
            return cached.emails
        }

        do {
            let emails = try await client.threadEmails(inboxID: inboxID, threadID: threadID, priority: requestPriority)
            learnSenderNames(from: emails, inboxID: inboxID)
            inspectOTPs(in: emails, threadID: threadID)
            if let summary {
                let entry = CachedThreadEmails(emailCount: max(summary.emailCount, emails.count), receivedAt: max(summary.receivedAt, emails.last?.receivedAt ?? summary.receivedAt), emails: emails)
                emailMemory[key] = entry
                Task.detached(priority: .utility) {
                    LocalStore.saveThreadEmails(entry, inboxID: inboxID, threadID: threadID)
                }
            }
            return emails
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let cached { return cached.emails }
            throw error
        }
    }

    // MARK: Thread actions

    // Each public action works out every thread it touches (merged groups included), runs the
    // change a few threads at a time, and hands `history` the step that reverses it. The
    // private pieces below never record anything, so the sorter and lane clean-up use them
    // directly and their moves can't be undone by mistake.

    /// Moves a thread to a column by swapping its lane label. Non-lane labels are kept.
    /// Moves you make yourself (`byUser`) are remembered, steer future sorting, and can be undone.
    /// A merged group moves together.
    func move(threadID: String, to column: Column, byUser: Bool = true) async {
        if byUser {
            await move(threadIDs: [threadID], to: column)
        } else {
            _ = await file(filings([threadID], to: column, byUser: false), title: "")
        }
    }

    func move(threadIDs: [String], to column: Column) async {
        await history.perform {
            await file(filings(threadIDs, to: column, byUser: true), title: "Move to \(title(of: column))")
        }
    }

    private func title(of column: Column) -> String {
        switch column {
        case .inbox: "Inbox"
        case .lane(let id): lane(id)?.name ?? "Lane"
        }
    }

    /// One thread going to one column. Only the card you moved teaches the sorter, not the
    /// threads merged with it. `teachesWhenReversed` is for redo: putting back a filing you
    /// made teaches again, while undoing one never does.
    private struct Filing: Sendable {
        let threadID: String
        let column: Column
        let teaches: Bool
        var teachesWhenReversed = false
    }

    private func filings(_ threadIDs: [String], to column: Column, byUser: Bool) -> [Filing] {
        var seen = Set<String>()
        return threadIDs.flatMap { id in
            members(of: id).filter { seen.insert($0).inserted }.map { member in
                Filing(threadID: member, column: column, teaches: byUser && member == id)
            }
        }
    }

    /// Files each thread, and returns the step that puts them back where they were (and
    /// forgets what the sorter learned from them).
    private func file(_ filings: [Filing], title: String) async -> UndoStep? {
        struct Done: Sendable {
            let filing: Filing
            let from: Column
            let example: FilingExample?
        }
        let done = await forEach(filings) { filing -> Done? in
            guard let current = self.thread(filing.threadID) else { return nil }
            let from = self.column(of: current)
            let result = await self.moveOne(threadID: filing.threadID, to: filing.column, byUser: filing.teaches)
            return result.moved ? Done(filing: filing, from: from, example: result.example) : nil
        }
        guard !done.isEmpty else { return nil }
        return step(title) {
            self.forget(done.compactMap(\.example))
            let back = done.map {
                Filing(threadID: $0.filing.threadID, column: $0.from, teaches: $0.filing.teachesWhenReversed, teachesWhenReversed: $0.filing.teaches)
            }
            return await self.file(back, title: title)
        }
    }

    /// `example` is the filing the sorter learned from this move, if it learned one.
    private func moveOne(threadID: String, to column: Column, byUser: Bool) async -> (moved: Bool, example: FilingExample?) {
        guard let client, let inboxID = inboxID(for: threadID), let original = thread(threadID) else { return (false, nil) }

        let previousColumn = self.column(of: original)
        let map = labelToLaneID
        var newLabels = original.labels.filter { map[$0.id] == nil }
        if case .lane(let targetLaneID) = column {
            if isUnified {
                let inboxLabels = labelsByInbox[inboxID] ?? []
                if let match = inboxLabels.first(where: { Self.unifiedLaneID(forName: $0.name) == targetLaneID }) {
                    newLabels.append(match.asThreadLabel)
                } else if let targetLane = lane(targetLaneID) {
                    // This mailbox doesn't have a matching label yet; create it so the card can land there.
                    do {
                        let newID = try await client.createLabel(inboxID: inboxID, name: targetLane.name, color: targetLane.colorHex)
                        let created = InboxLabel(id: newID, name: targetLane.name, color: targetLane.colorHex, createdAt: .now)
                        labelsByInbox[inboxID, default: []].append(created)
                        labels.append(created)
                        newLabels.append(created.asThreadLabel)
                    } catch {
                        errorMessage = "Couldn't create lane '\(targetLane.name)' in that inbox. \(error.localizedDescription)"
                        return (false, nil)
                    }
                }
            } else if let label = labels.first(where: { $0.id == targetLaneID }) {
                newLabels.append(label.asThreadLabel)
            }
        }
        guard Set(newLabels.map(\.id)) != Set(original.labels.map(\.id)) else { return (false, nil) }

        updateThread(threadID) { $0.labels = newLabels }
        do {
            let confirmed = try await client.setThreadLabels(inboxID: inboxID, threadID: threadID, labelIDs: newLabels.map(\.id))
            updateThread(threadID) { $0.labels = confirmed }
            saveBoard()
            var example: FilingExample?
            if byUser, inboxID == selectedInboxID || isUnified {
                var laneID: String?
                if case .lane(let id) = column { laneID = id }
                var correctedFromLaneID: String?
                if case .lane(let previousLaneID) = previousColumn, previousLaneID != laneID {
                    let wasSortedIntoPrevious =
                        (stats.sorts[threadID]?.outcome == .lane && stats.sorts[threadID]?.laneID == previousLaneID)
                        || (decisions[threadID]?.shouldMove == true && decisions[threadID]?.laneID == previousLaneID)
                    if wasSortedIntoPrevious {
                        correctedFromLaneID = previousLaneID
                    }
                }
                if let sender = original.sender?.address, !sender.isEmpty {
                    example = triageMemory.record(
                        sender: sender,
                        subject: original.subject ?? "",
                        laneID: laneID,
                        correctedFromLaneID: correctedFromLaneID
                    )
                }
                triageMemory.handled?.insert(threadID)
                saveTriageMemory()
            }
            return (true, example)
        } catch {
            updateThread(threadID) { $0.labels = original.labels }
            errorMessage = "Couldn't move that thread. \(error.localizedDescription)"
            return (false, nil)
        }
    }

    private func forget(_ examples: [FilingExample]) {
        guard !examples.isEmpty else { return }
        examples.forEach { triageMemory.forget($0) }
        saveTriageMemory()
    }

    /// Opening an email marks it read by itself (`byUser: false`); that isn't something to undo.
    func setRead(_ read: Bool, threadID: String, byUser: Bool = true) async {
        if byUser {
            await setRead(read, threadIDs: [threadID])
        } else {
            _ = await markRead(expand([threadID]), read, title: "")
        }
    }

    func setRead(_ read: Bool, threadIDs: [String]) async {
        await history.perform {
            await markRead(expand(threadIDs), read, title: read ? "Mark as Read" : "Mark as Unread")
        }
    }

    private func markRead(_ threadIDs: [String], _ read: Bool, title: String) async -> UndoStep? {
        let changed = await forEach(threadIDs) { await self.setReadOne(read, threadID: $0) ? $0 : nil }
        guard !changed.isEmpty else { return nil }
        return step(title) { await self.markRead(changed, !read, title: title) }
    }

    private func setReadOne(_ read: Bool, threadID: String) async -> Bool {
        guard let client, let inboxID = inboxID(for: threadID), let original = thread(threadID), original.read != read else { return false }
        updateThread(threadID) { $0.read = read }
        do {
            try await client.updateThread(inboxID: inboxID, threadID: threadID, read: read)
            saveBoard()
            return true
        } catch {
            updateThread(threadID) { $0.read = original.read }
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Archiving takes a thread off the board (it stays in Resend's archive folder).
    func archive(threadID: String) async {
        await archive(threadIDs: [threadID])
    }

    // MARK: Push Notifications

    func enablePushNotifications() async -> Bool {
        guard let client else { return false }
        return await PushManager.shared.enable(using: client)
    }

    func disablePushNotifications() async {
        await PushManager.shared.disable(using: client)
    }

    /// Whether mail that stays in Inbox after triage should fire a notification. Off by default.
    var notifiesInbox: Bool { laneSettings.notifyInbox ?? false }

    /// Whether new mail sorted into `laneID` should fire a notification. Off by default.
    func notifies(forLane laneID: String) -> Bool {
        if let set = laneSettings.notifyLanes {
            return set.contains(laneID)
        }
        if isUnified {
            for inbox in inboxes {
                let perInbox = LaneSettingsStore.load(inboxID: inbox.id)
                guard let set = perInbox.notifyLanes, !set.isEmpty else { continue }
                let inboxLabels = labelsByInbox[inbox.id] ?? LocalStore.loadBoard(inboxID: inbox.id)?.labels ?? []
                if inboxLabels.contains(where: { Self.unifiedLaneID(forName: $0.name) == laneID && set.contains($0.id) }) {
                    return true
                }
            }
        }
        return false
    }

    var hasAnyStackNotificationEnabled: Bool {
        notifiesInbox || !vipSenders.isEmpty || lanes.contains { notifies(forLane: $0.id) }
    }

    var vipSenders: [String] { laneSettings.vipSenders ?? [] }
    var mutedSenders: [String] { laneSettings.mutedSenders ?? [] }

    @discardableResult
    func addVIPSender(_ raw: String) -> Bool {
        guard let rule = LaneSettings.normalizeSenderRule(raw) else { return false }
        var vips = laneSettings.vipSenders ?? []
        if !vips.contains(rule) {
            vips.append(rule)
            vips.sort()
        }
        var muted = laneSettings.mutedSenders ?? []
        muted.removeAll { $0 == rule }
        updateSenderNotificationLists(vip: vips, muted: muted)
        return true
    }

    func removeVIPSender(_ rule: String) {
        var vips = laneSettings.vipSenders ?? []
        vips.removeAll { $0 == rule }
        updateSenderNotificationLists(vip: vips, muted: laneSettings.mutedSenders ?? [])
    }

    @discardableResult
    func addMutedSender(_ raw: String) -> Bool {
        guard let rule = LaneSettings.normalizeSenderRule(raw) else { return false }
        var muted = laneSettings.mutedSenders ?? []
        if !muted.contains(rule) {
            muted.append(rule)
            muted.sort()
        }
        var vips = laneSettings.vipSenders ?? []
        vips.removeAll { $0 == rule }
        updateSenderNotificationLists(vip: vips, muted: muted)
        return true
    }

    func removeMutedSender(_ rule: String) {
        var muted = laneSettings.mutedSenders ?? []
        muted.removeAll { $0 == rule }
        updateSenderNotificationLists(vip: laneSettings.vipSenders ?? [], muted: muted)
    }

    private func updateSenderNotificationLists(vip: [String], muted: [String]) {
        laneSettings.vipSenders = vip
        laneSettings.mutedSenders = muted
        saveLaneSettings()
        if isUnified {
            for inbox in inboxes {
                var perInbox = LaneSettingsStore.load(inboxID: inbox.id)
                if perInbox.vipSenders != vip || perInbox.mutedSenders != muted {
                    perInbox.vipSenders = vip
                    perInbox.mutedSenders = muted
                    perInbox.modifiedAt = .now
                    LaneSettingsStore.save(perInbox, inboxID: inbox.id)
                    CloudStore.setLaneSettings(perInbox, inboxID: inbox.id)
                }
            }
        } else if inboxes.count > 1 {
            var unified = LaneSettingsStore.load(inboxID: Self.allInboxesID)
            if unified.vipSenders != vip || unified.mutedSenders != muted {
                unified.vipSenders = vip
                unified.mutedSenders = muted
                unified.modifiedAt = .now
                LaneSettingsStore.save(unified, inboxID: Self.allInboxesID)
                CloudStore.setLaneSettings(unified, inboxID: Self.allInboxesID)
            }
        }
    }

    private func isVIPSender(_ address: String, inboxID: String) -> Bool {
        if isUnified || selectedInboxID == inboxID, let rules = laneSettings.vipSenders {
            return LaneSettings.senderMatches(address, rules: rules)
        }
        if let rules = LaneSettingsStore.load(inboxID: inboxID).vipSenders,
           LaneSettings.senderMatches(address, rules: rules) {
            return true
        }
        if let rules = LaneSettingsStore.load(inboxID: Self.allInboxesID).vipSenders,
           LaneSettings.senderMatches(address, rules: rules) {
            return true
        }
        return false
    }

    private func isMutedSender(_ address: String, inboxID: String) -> Bool {
        if isUnified || selectedInboxID == inboxID, let rules = laneSettings.mutedSenders {
            return LaneSettings.senderMatches(address, rules: rules)
        }
        if let rules = LaneSettingsStore.load(inboxID: inboxID).mutedSenders,
           LaneSettings.senderMatches(address, rules: rules) {
            return true
        }
        if let rules = LaneSettingsStore.load(inboxID: Self.allInboxesID).mutedSenders,
           LaneSettings.senderMatches(address, rules: rules) {
            return true
        }
        return false
    }

    func setNotifiesInbox(_ enabled: Bool) {
        laneSettings.notifyInbox = enabled
        saveLaneSettings()
        if isUnified {
            for inbox in inboxes {
                var perInbox = LaneSettingsStore.load(inboxID: inbox.id)
                if perInbox.notifyInbox != enabled {
                    perInbox.notifyInbox = enabled
                    perInbox.modifiedAt = .now
                    LaneSettingsStore.save(perInbox, inboxID: inbox.id)
                    CloudStore.setLaneSettings(perInbox, inboxID: inbox.id)
                }
            }
        } else if inboxes.count > 1 {
            var unified = LaneSettingsStore.load(inboxID: Self.allInboxesID)
            if unified.notifyInbox != enabled {
                unified.notifyInbox = enabled
                unified.modifiedAt = .now
                LaneSettingsStore.save(unified, inboxID: Self.allInboxesID)
                CloudStore.setLaneSettings(unified, inboxID: Self.allInboxesID)
            }
        }
    }

    func setNotifies(_ enabled: Bool, forLane laneID: String) {
        var set = laneSettings.notifyLanes ?? []
        if enabled {
            set.insert(laneID)
        } else {
            set.remove(laneID)
        }
        laneSettings.notifyLanes = set
        saveLaneSettings()

        if isUnified {
            for inbox in inboxes {
                let inboxLabels = labelsByInbox[inbox.id] ?? LocalStore.loadBoard(inboxID: inbox.id)?.labels ?? []
                let matching = inboxLabels.filter { Self.unifiedLaneID(forName: $0.name) == laneID }
                guard !matching.isEmpty else { continue }
                var perInbox = LaneSettingsStore.load(inboxID: inbox.id)
                var perSet = perInbox.notifyLanes ?? []
                let before = perSet
                for label in matching {
                    if enabled { perSet.insert(label.id) } else { perSet.remove(label.id) }
                }
                if perSet != before {
                    perInbox.notifyLanes = perSet
                    perInbox.modifiedAt = .now
                    LaneSettingsStore.save(perInbox, inboxID: inbox.id)
                    CloudStore.setLaneSettings(perInbox, inboxID: inbox.id)
                }
            }
        } else if inboxes.count > 1, let laneName = lane(laneID)?.name {
            let unifiedID = Self.unifiedLaneID(forName: laneName)
            var unified = LaneSettingsStore.load(inboxID: Self.allInboxesID)
            var uSet = unified.notifyLanes ?? []
            let before = uSet
            if enabled { uSet.insert(unifiedID) } else { uSet.remove(unifiedID) }
            if uSet != before {
                unified.notifyLanes = uSet
                unified.modifiedAt = .now
                LaneSettingsStore.save(unified, inboxID: Self.allInboxesID)
                CloudStore.setLaneSettings(unified, inboxID: Self.allInboxesID)
            }
        }
    }

    private func shouldNotifyInbox(inboxID: String) -> Bool {
        if isUnified || selectedInboxID == inboxID {
            return laneSettings.notifyInbox ?? false
        }
        if let perInbox = LaneSettingsStore.load(inboxID: inboxID).notifyInbox {
            return perInbox
        }
        return LaneSettingsStore.load(inboxID: Self.allInboxesID).notifyInbox ?? false
    }

    private func shouldNotify(labelID: String, laneName: String, inboxID: String) -> Bool {
        let unifiedID = Self.unifiedLaneID(forName: laneName)
        if isUnified || selectedInboxID == inboxID, let set = laneSettings.notifyLanes {
            return set.contains(labelID) || set.contains(unifiedID)
        }
        if let set = LaneSettingsStore.load(inboxID: inboxID).notifyLanes, set.contains(labelID) {
            return true
        }
        if let set = LaneSettingsStore.load(inboxID: Self.allInboxesID).notifyLanes, set.contains(unifiedID) {
            return true
        }
        return false
    }

    /// Handles a silent background push (`content-available: 1`): pulls the email from Resend,
    /// checks for verification codes, runs full triage into the right stack, and only fires a rich
    /// local notification if it's an OTP or landed in a notification-enabled stack (or Inbox).
    func handleIncomingMailPush(_ push: PushManager.IncomingMailPush) async -> Bool {
        guard let client else { return false }
        guard processingPushEmailIDs.insert(push.emailID).inserted else { return true }
        defer { processingPushEmailIDs.remove(push.emailID) }

        syncFromCloud()

        do {
            async let fetchedDetail = client.getThread(inboxID: push.inboxID, threadID: push.threadID, priority: .user)
            async let fetchedEmails = client.threadEmails(inboxID: push.inboxID, threadID: push.threadID, priority: .user)
            let threadDetail = try await fetchedDetail
            let threadEmails = try await fetchedEmails

            guard let email = threadEmails.first(where: { $0.id == push.emailID })
                ?? threadEmails.last(where: { $0.direction == "inbound" }),
                email.direction == "inbound" else {
                return true
            }
            guard !threadDetail.read, threadDetail.folder == .inbox else {
                DiagnosticsLog.record(.info, category: "Push", "Skipping notification for \(push.emailID): read=\(threadDetail.read), folder=\(threadDetail.folder.rawValue)")
                return true
            }

            // 1. Check for OTP verification code first (headers + body).
            let headers = OTPNotifier.isEnabled
                ? ((try? await client.receivedHeaders(emailID: email.id)) ?? [:])
                : [:]
            let otp = OTPCode.parse(headers: headers) ?? OTPCode.extract(from: email)
            var postedOTP = false
            if let otp {
                otpCodes[email.id] = otp
                threadOTPCodes[push.threadID] = otp
                postedOTP = await OTPNotifier.shared.notifyIfNeeded(
                    emailID: email.id,
                    threadID: push.threadID,
                    inboxID: push.inboxID,
                    sender: email.sender.displayName,
                    otp: otp,
                    receivedAt: email.receivedAt
                )
            }

            // 2. Load labels/lanes for this inbox (using cached labels first to stay fast in background).
            var inboxLabels = labelsByInbox[push.inboxID] ?? LocalStore.loadBoard(inboxID: push.inboxID)?.labels ?? []
            if inboxLabels.isEmpty {
                inboxLabels = (try? await client.listLabels(inboxID: push.inboxID)) ?? []
                if !inboxLabels.isEmpty { labelsByInbox[push.inboxID] = inboxLabels }
            }
            let userLabels = inboxLabels.filter { !$0.name.lowercased().hasPrefix(Self.reservedLabelPrefix) }
            let perInboxSettings = LaneSettingsStore.load(inboxID: push.inboxID)
            let unifiedSettings = LaneSettingsStore.load(inboxID: Self.allInboxesID)
            let inboxLanes: [Lane] = userLabels.map { label in
                let unifiedID = Self.unifiedLaneID(forName: label.name)
                let desc = perInboxSettings.descriptions[label.id]
                    ?? unifiedSettings.descriptions[unifiedID]
                    ?? ""
                return Lane(id: label.id, name: label.name, colorHex: label.color, description: desc)
            }

            enum PushDestination {
                case inbox
                case lane(id: String, name: String)
                case spam
            }

            let destination: PushDestination
            if let existingLabel = threadDetail.labels.first(where: { !$0.name.lowercased().hasPrefix(Self.reservedLabelPrefix) }) {
                destination = .lane(id: existingLabel.id, name: existingLabel.name)
            } else if !inboxLanes.isEmpty {
                let memory: TriageMemory = (isUnified || selectedInboxID == push.inboxID)
                    ? self.triageMemory
                    : LocalStore.loadTriageMemory(inboxID: push.inboxID)
                let senderAddress = email.sender.address.lowercased()
                let catchesSpam = UserDefaults.standard.object(forKey: "aiSpamFilter") as? Bool ?? true
                let laneByUnifiedID = Dictionary(
                    inboxLanes.map { (Self.unifiedLaneID(forName: $0.name), $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                let validMemoryLaneIDs = Set(inboxLanes.map(\.id)).union(laneByUnifiedID.keys)

                var decision: TriageDecision?
                if catchesSpam, memory.isSpammer(senderAddress) {
                    decision = .knownSpammer("You marked this sender's mail as spam before.")
                } else if let matchedID = memory.lane(forSender: senderAddress, validLanes: validMemoryLaneIDs),
                          let matchedLane = inboxLanes.first(where: { $0.id == matchedID }) ?? laneByUnifiedID[matchedID] {
                    decision = TriageDecision(
                        laneID: matchedLane.id,
                        laneName: matchedLane.name,
                        confidence: .high,
                        reason: "You filed this sender's mail here before.",
                        source: .history
                    )
                } else if !backgroundAITriageEnabled || PowerState.shared.shouldConservePower {
                    // Protect iPhone battery in Low Power Mode / thermal pressure (or when disabled):
                    // known senders, spammers, VIPs, and OTPs still run instantly above.
                    DiagnosticsLog.record(.info, category: "Push", "Skipped background AI triage for \(push.emailID) (lowPower=\(PowerState.shared.isLowPowerMode), thermal=\(PowerState.shared.isThermallyConstrained), enabled=\(backgroundAITriageEnabled))")
                } else {
                    let engine = TriageEngine(
                        lanes: inboxLanes.map { TriageLane(id: $0.id, name: $0.name, description: $0.description) },
                        claudeAPIKey: Keychain.read(.anthropicAPIKey),
                        detectsSpam: catchesSpam
                    )
                    if engine.unavailableReason() == nil {
                        let subjectText = email.subject ?? threadDetail.subject ?? ""
                        let plainBody = await Task.detached(priority: .utility) {
                            EmailText.plain(email)
                        }.value
                        let rankedExamples = await SemanticPrecedentRanker.shared.rank(
                            examples: memory.examples,
                            forSender: senderAddress,
                            subject: subjectText,
                            bodyExcerpt: plainBody,
                            validLanes: validMemoryLaneIDs,
                            limit: 12
                        )
                        let precedents = rankedExamples.map { example in
                            let nameFor: (String) -> String? = { id in
                                inboxLanes.first(where: { $0.id == id })?.name ?? laneByUnifiedID[id]?.name
                            }
                            return TriagePrecedent(
                                sender: example.sender,
                                subject: example.subject,
                                laneName: example.laneID.flatMap(nameFor),
                                correctedFromLaneName: example.correctedFromLaneID.flatMap(nameFor)
                            )
                        }
                        decision = try? await engine.classify(
                            TriageCandidate(sender: email.from, subject: subjectText, body: plainBody),
                            precedents: precedents
                        )
                    }
                }

                if var resolved = decision {
                    if resolved.isSpam, memory.isTrusted(senderAddress) {
                        resolved = resolved.downgraded()
                    }
                    decisions[push.threadID] = resolved
                    if autoSortEnabled {
                        if resolved.shouldMarkSpam {
                            try? await client.updateThread(inboxID: push.inboxID, threadID: push.threadID, folder: .spam, priority: .user)
                            destination = .spam
                        } else if resolved.shouldMove,
                                  let chosenID = resolved.laneID,
                                  let chosenLane = inboxLanes.first(where: { $0.id == chosenID }) {
                            let reservedIDs = threadDetail.labels
                                .filter { $0.name.lowercased().hasPrefix(Self.reservedLabelPrefix) }
                                .map(\.id)
                            _ = try? await client.setThreadLabels(
                                inboxID: push.inboxID,
                                threadID: push.threadID,
                                labelIDs: reservedIDs + [chosenLane.id],
                                priority: .user
                            )
                            destination = .lane(id: chosenLane.id, name: chosenLane.name)
                        } else {
                            destination = .inbox
                        }
                        if isUnified || selectedInboxID == push.inboxID {
                            if triageMemory.handled == nil {
                                triageMemory.handled = [push.threadID]
                            } else {
                                triageMemory.handled?.insert(push.threadID)
                            }
                            saveTriageMemory()
                        }
                    } else {
                        destination = .inbox
                    }
                } else {
                    destination = .inbox
                }
            } else {
                destination = .inbox
            }

            // 3. Fire a rich local notification based on sender overrides (Muted / VIP) and stack settings.
            if PushManager.shared.isEnabled && !postedOTP {
                let subjectText = email.subject ?? threadDetail.subject ?? ""
                let senderAddress = email.sender.address
                let muted = isMutedSender(senderAddress, inboxID: push.inboxID)
                let vip = !muted && isVIPSender(senderAddress, inboxID: push.inboxID)

                switch destination {
                case .spam:
                    DiagnosticsLog.record(.info, category: "Push", "Suppressed notification for spam email \(email.id)")
                case .lane(let labelID, let laneName):
                    if muted {
                        DiagnosticsLog.record(.info, category: "Push", "Suppressed notification for muted sender \(senderAddress)")
                    } else if vip || shouldNotify(labelID: labelID, laneName: laneName, inboxID: push.inboxID) {
                        await OTPNotifier.shared.notifyMailIfNeeded(
                            emailID: email.id,
                            threadID: push.threadID,
                            inboxID: push.inboxID,
                            senderName: email.sender.name,
                            senderAddress: senderAddress,
                            subject: subjectText,
                            stackName: laneName,
                            receivedAt: email.receivedAt
                        )
                    } else {
                        DiagnosticsLog.record(.info, category: "Push", "Suppressed notification for stack '\(laneName)' (notifications off)")
                    }
                case .inbox:
                    if muted {
                        DiagnosticsLog.record(.info, category: "Push", "Suppressed notification for muted sender \(senderAddress)")
                    } else if vip || shouldNotifyInbox(inboxID: push.inboxID) {
                        await OTPNotifier.shared.notifyMailIfNeeded(
                            emailID: email.id,
                            threadID: push.threadID,
                            inboxID: push.inboxID,
                            senderName: email.sender.name,
                            senderAddress: senderAddress,
                            subject: subjectText,
                            stackName: vip ? "VIP" : "Inbox",
                            receivedAt: email.receivedAt
                        )
                    } else {
                        DiagnosticsLog.record(.info, category: "Push", "Suppressed notification for Inbox (Inbox notifications off)")
                    }
                }
            }

            // Refresh the board asynchronously so an open window updates without delaying background completion.
            Task { await self.refresh(autoSort: false) }
            return true
        } catch {
            DiagnosticsLog.record(.warning, category: "Push", "Background push handling failed for \(push.emailID): \(error.localizedDescription)")
            return false
        }
    }

    func handleNotificationAction(inboxID: String, threadID: String, action: String) async {
        if thread(threadID) != nil {
            if action == OTPNotifier.markReadActionID {
                await setRead(true, threadIDs: [threadID])
            } else if action == OTPNotifier.archiveActionID {
                await archive(threadID: threadID)
            }
            return
        }
        guard let client else { return }
        if action == OTPNotifier.markReadActionID {
            try? await client.updateThread(inboxID: inboxID, threadID: threadID, read: true)
        } else if action == OTPNotifier.archiveActionID {
            try? await client.updateThread(inboxID: inboxID, threadID: threadID, folder: .archive)
        }
        await refresh()
    }

    func archive(threadIDs: [String]) async {
        await history.perform { await remove(expand(threadIDs), to: .archive, title: "Archive") }
    }

    /// Moves a thread to Resend's trash, which deletes it for good after 30 days. Until then it
    /// can be restored from Resend.
    func trash(threadID: String) async {
        await trash(threadIDs: [threadID])
    }

    func trash(threadIDs: [String]) async {
        await history.perform { await remove(expand(threadIDs), to: .trash, title: "Move to Trash") }
    }

    /// Steps about separate threads, taken back a few at a time rather than one by one.
    private func together(_ title: String, _ steps: [UndoStep]) -> UndoStep? {
        guard !steps.isEmpty else { return nil }
        return step(title) {
            let back = await self.forEach(steps) { await $0.reverse() }
            return self.together(title, back)
        }
    }

    func undo() { history.undo() }
    func redo() { history.redo() }

    /// Wraps a reversal so it does nothing once another inbox is open: its threads aren't there.
    private func step(_ title: String, _ reverse: @escaping @MainActor @Sendable () async -> UndoStep?) -> UndoStep {
        let inboxID = selectedInboxID
        return UndoStep(title: title) {
            guard self.selectedInboxID == inboxID else { return nil }
            return await reverse()
        }
    }

    /// A few at a time: cards leave in a quick wave instead of one by one, and Resend's
    /// 10 requests a second limit (the client backs off if it's hit) is never tested.
    /// Returns what each piece of work reported, for the ones that reported something.
    private func forEach<Item: Sendable, Result: Sendable>(
        _ items: [Item], _ work: @escaping @MainActor (Item) async -> Result?
    ) async -> [Result] {
        await withTaskGroup(of: Result?.self) { group in
            var results: [Result] = []
            var remaining = items.makeIterator()
            for _ in 0..<4 {
                guard let item = remaining.next() else { break }
                group.addTask { await work(item) }
            }
            while let finished = await group.next() {
                if let finished { results.append(finished) }
                if let item = remaining.next() { group.addTask { await work(item) } }
            }
            return results
        }
    }

    // MARK: Attachment preview cache

    /// Downloads an email attachment into `Caches/Stacks/attachments/` (reusing any cached copy)
    /// so Quick Look can preview it in-app without cluttering the user's Desktop or Downloads.
    func attachmentPreviewURL(email: ThreadEmail, attachment: ThreadEmail.Attachment) async throws -> URL {
        guard let client else { throw ResendError.invalidResponse }
        let safeEmail = Self.safeCacheComponent(email.id)
        let safeID = Self.safeCacheComponent(attachment.id)
        let rawName = attachment.filename?.trimmingCharacters(in: .whitespacesAndNewlines)
        let preferredName = (rawName?.isEmpty == false ? rawName! : "attachment")
            .replacing("/", with: "-")
            .replacing(":", with: "-")
        let folder = URL.cachesDirectory.appending(path: "Stacks/attachments/\(safeEmail)/\(safeID)")
        let cachedFile = folder.appending(path: preferredName)

        if FileManager.default.fileExists(atPath: cachedFile.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: cachedFile.path),
           let size = attrs[.size] as? Int, size > 0 {
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: cachedFile.path)
            return cachedFile
        }

        let downloaded = try await client.downloadAttachment(
            emailID: email.id,
            attachmentID: attachment.id,
            filename: attachment.filename,
            inbound: email.direction == "inbound"
        )
        let finalName = (downloaded.filename?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                         ? downloaded.filename! : preferredName)
            .replacing("/", with: "-")
            .replacing(":", with: "-")
        let destination = folder.appending(path: finalName)

        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try downloaded.data.write(to: destination, options: .atomic)
        }.value

        Task.detached(priority: .utility) {
            Self.pruneAttachmentCache()
        }
        return destination
    }

    private static func safeCacheComponent(_ raw: String) -> String {
        String(raw.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
    }

    /// Removes cached attachment previews older than 48 hours to keep disk usage lean.
    nonisolated static func pruneAttachmentCache(maxAge: TimeInterval = 48 * 60 * 60) {
        let root = URL.cachesDirectory.appending(path: "Stacks/attachments")
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date.now.addingTimeInterval(-maxAge)
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  modified < cutoff else { continue }
            try? fm.removeItem(at: url)
        }
    }

    // MARK: Unsubscribe & OTP

    /// Verification code for a recent unread thread (within 30 minutes), shown on cards and New rows.
    func recentOTP(for thread: ThreadSummary) -> OTPCode? {
        guard !thread.read, Date.now.timeIntervalSince(thread.receivedAt) <= 30 * 60 else { return nil }
        return threadOTPCodes[thread.id]
    }

    /// Verification code for a specific email shown in the reader.
    func otpCode(for email: ThreadEmail) -> OTPCode? {
        otpCodes[email.id] ?? OTPCode.extract(from: email)
    }

    /// Scans loaded messages for OTP codes (preferring any `OTP-Token` header already fetched).
    private func inspectOTPs(in emails: [ThreadEmail], threadID: String) {
        guard let latest = emails.last(where: { $0.direction == "inbound" }) else { return }
        if let existing = otpCodes[latest.id], existing.source == .header {
            threadOTPCodes[threadID] = existing
            return
        }
        if let extracted = OTPCode.extract(from: latest) {
            otpCodes[latest.id] = extracted
            threadOTPCodes[threadID] = extracted
        }
    }

    /// Runs on-device Vision OCR over already-embedded or privately loaded email images to catch
    /// verification codes rendered inside images (never makes remote network requests).
    func extractImageOTP(for email: ThreadEmail, threadID: String?, html: String) async {
        guard email.direction == "inbound", otpCode(for: email) == nil else { return }
        guard html.contains("data:image/") else { return }
        let ocrText = await VisionTextExtractor.extractText(fromHTML: html, cacheKey: email.id)
        guard !Task.isCancelled, !ocrText.isEmpty else { return }
        if let extracted = OTPCode.extract(subject: email.subject, body: ocrText) {
            otpCodes[email.id] = extracted
            if let threadID {
                threadOTPCodes[threadID] = extracted
            }
        }
    }

    /// Extracts text from an image or PDF attachment using PDFKit + Vision OCR and copies it.
    func copyAttachmentText(email: ThreadEmail, attachment: ThreadEmail.Attachment) async throws -> Bool {
        let url = try await attachmentPreviewURL(email: email, attachment: attachment)
        let extracted = await VisionTextExtractor.extractText(fromFile: url)
        let name = attachment.filename?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (name?.isEmpty == false ? name! : "attachment")
        guard !extracted.isEmpty else {
            showToast("No text found in \(label)")
            return false
        }
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(extracted, forType: .string)
        #else
        UIPasteboard.general.string = extracted
        #endif
        showToast("Copied text from \(label)")
        return true
    }

    /// Inspects newly arrived unread threads for `OTP-Token` headers or body codes and posts a
    /// local notification when enabled.
    private func checkFreshOTPs(in freshThreads: [ThreadSummary]) async {
        for thread in freshThreads {
            guard let owner = inboxID(for: thread.id),
                  let loaded = try? await emailsOfOne(thread.id, inboxID: owner, diskPriority: .utility, requestPriority: .background),
                  let latest = loaded.last(where: { $0.direction == "inbound" }) else { continue }
            await findUnsubscribe(for: latest, threadID: thread.id)
            let otp = otpCodes[latest.id] ?? OTPCode.extract(from: latest)
            if let otp {
                otpCodes[latest.id] = otp
                threadOTPCodes[thread.id] = otp
                await OTPNotifier.shared.notifyIfNeeded(
                    emailID: latest.id,
                    threadID: thread.id,
                    inboxID: owner,
                    sender: latest.sender.displayName,
                    otp: otp,
                    receivedAt: latest.receivedAt
                )
            }
        }
    }

    /// Looks up an email's inbound headers once to extract `List-Unsubscribe` and `OTP-Token`.
    func findUnsubscribe(for email: ThreadEmail, threadID: String? = nil) async {
        guard let client, email.direction == "inbound", unsubscribeChecked.insert(email.id).inserted else { return }
        do {
            let headers = try await client.receivedHeaders(emailID: email.id)
            if let option = UnsubscribeOption(headers: headers) {
                unsubscribeOptions[email.id] = option
            }
            if let otp = OTPCode.parse(headers: headers) {
                otpCodes[email.id] = otp
                if let threadID {
                    threadOTPCodes[threadID] = otp
                }
            }
        } catch is CancellationError {
            unsubscribeChecked.remove(email.id)
        } catch {
            // No button is the right result for an email whose headers can't be read.
        }
    }

    /// Unsubscribes using the sender's own mechanism. Returns an address to open when the
    /// sender needs you to finish on a web page or by sending an email.
    func unsubscribe(from email: ThreadEmail) async -> URL? {
        guard let option = unsubscribeOptions[email.id] else { return nil }
        do {
            switch try await option.perform() {
            case .done:
                unsubscribedSenders.insert(email.sender.address.lowercased())
                return nil
            case .open(let url):
                return url
            }
        } catch {
            errorMessage = "Couldn't unsubscribe. \(error.localizedDescription)"
            return nil
        }
    }

    /// Shows a brief floating confirmation message (for clipboard copies and similar quick actions).
    func showToast(_ message: String) {
        statusToast = message
        statusToastTask?.cancel()
        statusToastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled, let self, self.statusToast == message else { return }
            self.statusToast = nil
        }
    }

    /// Copies a Resend `email_id` directly to the clipboard and confirms with a brief toast.
    func copyEmailID(_ emailID: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(emailID, forType: .string)
        #else
        UIPasteboard.general.string = emailID
        #endif
        showToast("Copied email ID")
    }

    /// Resolves a thread's latest message (from memory if already loaded, otherwise from Resend)
    /// and copies its Resend `email_id` to the clipboard.
    func copyEmailID(forThreadID threadID: String, inboxID: String? = nil) async {
        if let ready = readyEmails(in: threadID, inboxID: inboxID), let latest = ready.last {
            copyEmailID(latest.id)
            return
        }
        do {
            let loaded = try await emails(in: threadID, inboxID: inboxID)
            if let latest = loaded.last {
                copyEmailID(latest.id)
            } else {
                errorMessage = "Couldn't find an email ID for this thread."
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = "Couldn't copy email ID. \(error.localizedDescription)"
        }
    }

    /// Fetches the original headers, authentication verdicts, and raw `.eml` file for an email.
    func loadOriginalEmail(for email: ThreadEmail) async throws -> OriginalEmailData {
        guard let client else { throw ResendError.invalidResponse }
        return try await client.originalEmail(for: email, priority: .user)
    }

    /// Marks a thread as spam. When you do it yourself, the sender is remembered: their later
    /// mail goes straight to Spam. The sorter's own verdicts (`byUser: false`) teach it nothing.
    func markSpam(threadID: String, byUser: Bool = true) async {
        if byUser {
            await markSpam(threadIDs: [threadID])
        } else {
            _ = await remove(expand([threadID]), to: .spam, title: "")
        }
    }

    func markSpam(threadIDs: [String]) async {
        await history.perform {
            var steps: [UndoStep] = []
            for id in threadIDs {
                if let sender = thread(id)?.sender?.address, sender.lowercased() != selectedInbox?.emailAddress.lowercased(),
                   let remembered = setSpamStatus(true, sender: sender) {
                    steps.append(remembered)
                }
            }
            if let removed = await remove(expand(threadIDs), to: .spam, title: "Mark as Spam") { steps.append(removed) }
            return UndoStep.all("Mark as Spam", steps)
        }
    }

    /// Changes what the sorter knows about a sender, and returns the step that changes it back.
    private func setSpamStatus(_ status: Bool?, sender: String) -> UndoStep? {
        let previous = triageMemory.spamStatus(of: sender)
        guard previous != status else { return nil }
        triageMemory.setSpamStatus(status, sender: sender)
        saveTriageMemory()
        return step("") { self.setSpamStatus(previous, sender: sender) }
    }

    /// Loads (or reloads) Sent, Archive, Spam or Trash for browsing.
    func loadFolder(_ folder: Folder) async {
        guard let client, let active = selectedInboxID, !loadingFolders.contains(folder) else { return }
        loadingFolders.insert(folder)
        defer { loadingFolders.remove(folder) }
        do {
            if isUnified {
                let targets = inboxes
                var merged: [ThreadSummary] = []
                var ownership = threadInboxID
                await withTaskGroup(of: (String, [ThreadSummary])?.self) { group in
                    for inbox in targets {
                        group.addTask {
                            guard let list = try? await client.recentThreads(inboxID: inbox.id, folders: [folder], maxPages: 2) else { return nil }
                            return (inbox.id, list)
                        }
                    }
                    for await pair in group {
                        if let (ownerID, list) = pair {
                            for item in list { ownership[item.id] = ownerID }
                            merged += list
                        }
                    }
                }
                guard selectedInboxID == active else { return }
                threadInboxID = ownership
                folderThreads[folder] = merged.sorted { $0.receivedAt > $1.receivedAt }
            } else {
                let found = try await client.recentThreads(inboxID: active, folders: [folder], maxPages: 2)
                guard active == selectedInboxID else { return }
                for item in found { threadInboxID[item.id] = active }
                folderThreads[folder] = found
            }
        } catch is CancellationError {
        } catch {
            if NetworkMonitor.isConnectivityError(error) {
                recordConnectivityFailure(error, userInitiated: false)
            } else {
                errorMessage = "Couldn't load \(folder.title). \(error.localizedDescription)"
            }
        }
    }

    // MARK: Sending, Replies & Drafts

    /// Opens the floating Compose sheet for a new message.
    func openNewCompose(inboxID: String? = nil) {
        composeRequest = .new(inboxID: inboxID ?? composeDefaultInboxID)
    }

    /// Loads unsent drafts stored in Resend for the selected inbox (or all inboxes in unified mode).
    func loadDrafts(quiet: Bool = false) async {
        guard let client, let active = selectedInboxID else { return }
        if loadingDrafts {
            draftsRefreshRequested = true
            return
        }
        loadingDrafts = true
        defer { loadingDrafts = false }
        repeat {
            draftsRefreshRequested = false
            do {
                if isUnified {
                    let targets = inboxes
                    var merged: [InboxDraft] = []
                    var ownership: [String: String] = [:]
                    var firstError: Error?
                    await withTaskGroup(of: (String, Result<[InboxDraft], Error>).self) { group in
                        for inbox in targets {
                            group.addTask {
                                do { return (inbox.id, .success(try await client.listDrafts(inboxID: inbox.id))) }
                                catch { return (inbox.id, .failure(error)) }
                            }
                        }
                        for await (ownerID, result) in group {
                            switch result {
                            case .success(let list):
                                lastDraftsFetchAt[ownerID] = .now
                                for draft in list { ownership[draft.id] = ownerID }
                                merged += list
                            case .failure(let error) where !(error is CancellationError):
                                if firstError == nil { firstError = error }
                            case .failure: break
                            }
                        }
                    }
                    guard selectedInboxID == active else { return }
                    drafts = Self.sortedDrafts(merged)
                    draftInboxID = ownership
                    draftsError = merged.isEmpty ? firstError?.localizedDescription : nil
                    if merged.isEmpty, let firstError, !quiet {
                        if NetworkMonitor.isConnectivityError(firstError) {
                            recordConnectivityFailure(firstError, userInitiated: false)
                        } else {
                            errorMessage = "Couldn't load drafts. \(firstError.localizedDescription)"
                        }
                    }
                } else {
                    let fetched = try await client.listDrafts(inboxID: active)
                    guard active == selectedInboxID else { return }
                    lastDraftsFetchAt[active] = .now
                    drafts = Self.sortedDrafts(fetched)
                    draftInboxID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, active) })
                    draftsError = nil
                }
            } catch is CancellationError {
                return
            } catch {
                guard active == selectedInboxID else { return }
                draftsError = error.localizedDescription
                if !quiet {
                    if NetworkMonitor.isConnectivityError(error) {
                        recordConnectivityFailure(error, userInitiated: false)
                    } else {
                        errorMessage = "Couldn't load drafts. \(error.localizedDescription)"
                    }
                }
            }
        } while draftsRefreshRequested && active == selectedInboxID
    }

    private static func sortedDrafts(_ list: [InboxDraft]) -> [InboxDraft] {
        list.sorted {
            ($0.updatedAt ?? $0.createdAt ?? .distantPast) > ($1.updatedAt ?? $1.createdAt ?? .distantPast)
        }
    }

    /// Fetches a draft's full body from Resend and opens it in the Compose sheet.
    func resumeDraft(_ draft: InboxDraft) async {
        guard let client, let inboxID = inboxID(forDraft: draft.id) else { return }
        do {
            let full = try await client.getDraft(inboxID: inboxID, draftID: draft.id)
            guard inboxID == selectedInboxID || isUnified else { return }
            upsertLocalDraft(full, inboxID: inboxID)
            composeRequest = .draft(full, inboxID: inboxID)
        } catch is CancellationError {
        } catch {
            // Fall back to the summary we already have if retrieval fails momentarily.
            composeRequest = .draft(draft, inboxID: inboxID)
        }
    }

    /// Creates or updates an unsent draft in Resend so it persists across restarts and devices.
    func saveDraft(
        inboxID: String? = nil,
        draftID: String?,
        to: [String],
        cc: [String],
        bcc: [String],
        subject: String,
        body: String,
        threadID: String? = nil,
        replyToEmailID: String? = nil,
        attachments: [OutgoingAttachment] = []
    ) async throws -> InboxDraft {
        guard let client, let inboxID = inboxID ?? composeDefaultInboxID else {
            throw ResendError.invalidResponse
        }
        let html = body.isEmpty ? nil : ComposeFormat.html(fromPlainText: body)
        let savedID: String
        if let draftID {
            savedID = try await client.updateDraft(
                inboxID: inboxID,
                draftID: draftID,
                to: to,
                cc: cc,
                bcc: bcc,
                subject: subject,
                text: body,
                html: html,
                attachments: attachments.isEmpty ? nil : attachments
            )
        } else {
            savedID = try await client.createDraft(
                inboxID: inboxID,
                to: to,
                cc: cc,
                bcc: bcc,
                subject: subject.isEmpty ? nil : subject,
                text: body.isEmpty ? nil : body,
                html: html,
                threadID: threadID,
                replyToEmailID: replyToEmailID,
                attachments: attachments
            )
        }
        let existingAttachments = draftID.flatMap { id in drafts.first { $0.id == id }?.attachments } ?? []
        let savedAttachments = attachments.isEmpty
            ? existingAttachments
            : attachments.map { InboxDraft.Attachment(filename: $0.filename, contentType: $0.contentType, size: $0.size) }
        let saved = InboxDraft(
            id: savedID,
            type: threadID == nil ? "standalone" : "reply",
            to: to,
            cc: cc,
            bcc: bcc,
            subject: subject.isEmpty ? nil : subject,
            html: html,
            text: body.isEmpty ? nil : body,
            threadId: threadID,
            replyToEmailId: replyToEmailID,
            updatedAt: .now,
            attachments: savedAttachments
        )
        upsertLocalDraft(saved, inboxID: inboxID)
        return saved
    }

    /// Deletes an unsent draft from Resend.
    func deleteDraft(id: String, inboxID: String? = nil, quiet: Bool = false) async {
        guard let client, let inboxID = inboxID ?? self.inboxID(forDraft: id) else { return }
        let removed = drafts.first { $0.id == id }
        if inboxID == selectedInboxID || isUnified { drafts.removeAll { $0.id == id } }
        do {
            try await client.deleteDraft(inboxID: inboxID, draftID: id)
        } catch is CancellationError {
        } catch {
            if let removed, inboxID == selectedInboxID || isUnified {
                upsertLocalDraft(removed, inboxID: inboxID)
            }
            if !quiet { errorMessage = "Couldn't delete draft. \(error.localizedDescription)" }
        }
    }

    /// Sends a new outbound email from an inbox via Resend's Draft → Send flow so the sent message
    /// starts a proper thread inside the inbox and appears in Sent.
    func sendNewEmail(
        inboxID: String? = nil,
        draftID: String?,
        to: [String],
        cc: [String],
        bcc: [String],
        subject: String,
        body: String,
        attachments: [OutgoingAttachment]
    ) async throws {
        guard let client, let inboxID = inboxID ?? composeDefaultInboxID else {
            throw ResendError.invalidResponse
        }
        let html = ComposeFormat.html(fromPlainText: body)
        let preparedID: String
        if let draftID {
            preparedID = try await client.updateDraft(
                inboxID: inboxID,
                draftID: draftID,
                to: to,
                cc: cc,
                bcc: bcc,
                subject: subject,
                text: body,
                html: html,
                attachments: attachments.isEmpty ? nil : attachments
            )
        } else {
            preparedID = try await client.createDraft(
                inboxID: inboxID,
                to: to,
                cc: cc,
                bcc: bcc,
                subject: subject,
                text: body,
                html: html,
                attachments: attachments
            )
        }
        _ = try await client.sendDraft(inboxID: inboxID, draftID: preparedID)
        if inboxID == selectedInboxID || isUnified {
            drafts.removeAll { $0.id == preparedID }
            if folderThreads[.sent] != nil { Task { await loadFolder(.sent) } }
        }
    }

    /// Replies (or replies all) to an email inside a thread, refreshes the thread's messages, and
    /// cleans up any saved reply draft.
    func sendReply(
        inboxID: String? = nil,
        threadID: String,
        emailID: String,
        draftID: String?,
        replyAll: Bool,
        cc: [String],
        bcc: [String],
        subject: String?,
        body: String,
        attachments: [OutgoingAttachment]
    ) async throws {
        guard let client, let inboxID = inboxID ?? self.inboxID(for: threadID) else {
            throw ResendError.invalidResponse
        }
        let html = ComposeFormat.html(fromPlainText: body)
        _ = try await client.replyToEmail(
            inboxID: inboxID,
            threadID: threadID,
            emailID: emailID,
            text: body,
            html: html,
            subject: subject,
            replyAll: replyAll,
            cc: cc,
            bcc: bcc,
            attachments: attachments
        )
        if let draftID {
            await deleteDraft(id: draftID, inboxID: inboxID, quiet: true)
        }
        didSendInThread(threadID: threadID, inboxID: inboxID)
    }

    /// Forwards a thread email to new recipients, refreshes the thread, and cleans up any draft.
    func sendForward(
        inboxID: String? = nil,
        threadID: String,
        emailID: String,
        draftID: String?,
        to: [String],
        cc: [String],
        bcc: [String],
        body: String,
        attachments: [OutgoingAttachment]
    ) async throws {
        guard let client, let inboxID = inboxID ?? self.inboxID(for: threadID) else {
            throw ResendError.invalidResponse
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let html = trimmed.isEmpty ? nil : ComposeFormat.html(fromPlainText: body)
        _ = try await client.forwardEmail(
            inboxID: inboxID,
            threadID: threadID,
            emailID: emailID,
            to: to,
            cc: cc,
            bcc: bcc,
            text: trimmed.isEmpty ? nil : body,
            html: html,
            attachments: attachments
        )
        if let draftID {
            await deleteDraft(id: draftID, inboxID: inboxID, quiet: true)
        }
        didSendInThread(threadID: threadID, inboxID: inboxID)
    }

    private func upsertLocalDraft(_ draft: InboxDraft, inboxID: String) {
        guard inboxID == selectedInboxID || isUnified else { return }
        draftInboxID[draft.id] = inboxID
        drafts.removeAll { $0.id == draft.id }
        drafts.insert(draft, at: 0)
    }

    private func didSendInThread(threadID: String, inboxID: String) {
        emailMemory.removeValue(forKey: "\(inboxID)/\(threadID)")
        threadReloadToken[threadID, default: 0] += 1
        if (inboxID == selectedInboxID || isUnified), folderThreads[.sent] != nil {
            Task { await loadFolder(.sent) }
        }
    }

    /// Where a thread was before `takeOffBoard`, so Undo can put it back exactly there.
    private struct Removal: Sendable {
        /// As it was, `folder` included.
        let thread: ThreadSummary
        let wasOnBoard: Bool
        let wasOffBoard: Bool
        let removedNotes: [ThreadNote]
    }

    /// Takes threads off the board into a folder, and returns the step that brings them back.
    private func remove(_ threadIDs: [String], to folder: Folder, title: String) async -> UndoStep? {
        let removals = await forEach(threadIDs) { await self.takeOffBoard(threadID: $0, to: folder) }
        guard !removals.isEmpty else { return nil }
        return step(title) {
            let returned = await self.forEach(removals) { await self.putBack($0) ? $0.thread.id : nil }
            guard !returned.isEmpty else { return nil }
            return self.step(title) { await self.remove(returned, to: folder, title: title) }
        }
    }

    private func takeOffBoard(threadID: String, to folder: Folder) async -> Removal? {
        guard let client, let inboxID = inboxID(for: threadID), var moving = thread(threadID), moving.folder != folder else { return nil }
        // Wherever it is now (the board, a folder being browsed, or just open from search), it
        // leaves at once and shows up in the folder it's going to, if that one is loaded.
        let boardIndex = threads.firstIndex { $0.id == threadID }
        let before = (folderThreads, offBoard[threadID])
        let removedNotes: [ThreadNote] = folder == .trash
            ? annotations.notes.filter { $0.threadID == threadID }
            : []
        let removal = Removal(
            thread: moving,
            wasOnBoard: boardIndex != nil,
            wasOffBoard: offBoard[threadID] != nil,
            removedNotes: removedNotes
        )
        if let boardIndex { threads.remove(at: boardIndex) }
        for key in Array(folderThreads.keys) { folderThreads[key]?.removeAll { $0.id == threadID } }
        offBoard[threadID] = nil
        let removed = moving
        moving.folder = folder
        if folderThreads[folder] != nil {
            let at = folderThreads[folder]!.firstIndex { $0.receivedAt < moving.receivedAt } ?? folderThreads[folder]!.endIndex
            folderThreads[folder]!.insert(moving, at: at)
        }
        // Keep archived emails with notes reachable from the Notes tab immediately (even if the
        // Archive folder hasn't been browsed yet this session).
        if folder == .archive, !notes(for: threadID).isEmpty {
            offBoard[threadID] = moving
        }
        // Deleting (trashing) an email removes its notes; Undo brings them back with the thread.
        if !removedNotes.isEmpty {
            for note in removedNotes { removeNote(note) }
        }
        do {
            try await client.updateThread(inboxID: inboxID, threadID: threadID, folder: folder)
            if boardIndex != nil { saveBoard() }
            return removal
        } catch {
            if let boardIndex { threads.insert(removed, at: min(boardIndex, threads.count)) }
            (folderThreads, offBoard[threadID]) = before
            if !removedNotes.isEmpty {
                for note in removedNotes {
                    annotations.notes.append(note)
                    annotations.deletedNotes[note.id] = nil
                    moveNoteFiles(note.attachments, aside: false)
                }
                annotations.notes.sort { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
                saveAnnotations(for: threadID)
            }
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Undoes `takeOffBoard`: the thread returns to the folder it came from, and shows again on
    /// the board, in the folder list, or as the search result it was.
    private func putBack(_ removal: Removal) async -> Bool {
        let id = removal.thread.id
        guard let client, let inboxID = inboxID(for: id) else { return false }
        // Keep anything that changed since (read in the Trash list, say), but not where it is.
        let current = thread(id)
        if let current, current.folder == removal.thread.folder { return false }
        var restored = current ?? removal.thread
        restored.folder = removal.thread.folder

        let before = (folderThreads, offBoard[id])
        for key in Array(folderThreads.keys) { folderThreads[key]?.removeAll { $0.id == id } }
        let toBoard = removal.wasOnBoard && !threads.contains { $0.id == id }
        if toBoard {
            threads.insert(restored, at: threads.firstIndex { $0.receivedAt < restored.receivedAt } ?? threads.endIndex)
        }
        if folderThreads[restored.folder] != nil {
            let at = folderThreads[restored.folder]!.firstIndex { $0.receivedAt < restored.receivedAt } ?? folderThreads[restored.folder]!.endIndex
            folderThreads[restored.folder]!.insert(restored, at: at)
        }
        if removal.wasOffBoard { offBoard[id] = restored }
        do {
            try await client.updateThread(inboxID: inboxID, threadID: id, folder: restored.folder)
            if !removal.removedNotes.isEmpty {
                for note in removal.removedNotes {
                    annotations.notes.append(note)
                    annotations.deletedNotes[note.id] = nil
                    moveNoteFiles(note.attachments, aside: false)
                }
                annotations.notes.sort { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
                saveAnnotations(for: id)
            }
            if toBoard { saveBoard() }
            return true
        } catch {
            if toBoard { threads.removeAll { $0.id == id } }
            (folderThreads, offBoard[id]) = before
            errorMessage = "Couldn't undo that. \(error.localizedDescription)"
            return false
        }
    }

    // MARK: Sorting

    private enum SortTrigger {
        /// Passive auto-sort after a background/lifecycle refresh.
        case automatic
        /// Paired with the user clicking Refresh or pressing ⌘R (interactive, no summary dialog).
        case refresh
        /// Explicit "Sort Inbox" command (interactive, shows a summary dialog).
        case manual

        var isInteractive: Bool { self != .automatic }
        var announcesSummary: Bool { self == .manual }
    }

    /// Sorts everything in Inbox, including mail that was looked at before, and reports back.
    func sortInbox() async {
        await sort(threads(in: .inbox), trigger: .manual)
    }

    /// Sorts Inbox threads that haven't been looked at yet. Runs quietly after each passive refresh.
    private func sortNewMail() async {
        let handled = triageMemory.handled ?? []
        let fresh = threads(in: .inbox).filter { !handled.contains($0.id) }
        guard !fresh.isEmpty else { return }
        await sort(fresh, trigger: .automatic)
    }

    /// Sorts Inbox threads that haven't been sorted yet right after an explicit Refresh / ⌘R.
    private func sortUnsortedAfterRefresh() async {
        if let running = autoSortTask {
            running.cancel()
            await running.value
            autoSortTask = nil
        }
        let handled = triageMemory.handled ?? []
        let unsorted = threads(in: .inbox).filter { !handled.contains($0.id) }
        guard !unsorted.isEmpty else { return }
        await sort(unsorted, trigger: .refresh)
    }

    /// For each thread: a sender you've filed before goes straight to that lane. Anything else
    /// is read by the models, which also see your past filing. Confident picks move; the rest stay.
    private func sort(_ candidates: [ThreadSummary], trigger: SortTrigger) async {
        guard sortProgress == nil, client != nil, let inboxID = selectedInboxID else { return }
        guard !lanes.isEmpty else {
            if trigger.announcesSummary { errorMessage = TriageError.noLanes.errorDescription }
            return
        }
        guard !candidates.isEmpty else {
            if trigger.announcesSummary { sortSummary = "Inbox is already empty." }
            return
        }

        let currentLanes = lanes
        let laneIDs = Set(currentLanes.map(\.id))
        let catchesSpam = UserDefaults.standard.object(forKey: "aiSpamFilter") as? Bool ?? true
        let engine = TriageEngine(
            lanes: currentLanes.map { TriageLane(id: $0.id, name: $0.name, description: $0.description) },
            claudeAPIKey: Keychain.read(.anthropicAPIKey),
            detectsSpam: catchesSpam
        )
        let modelProblem = engine.unavailableReason()

        sortProgress = (0, candidates.count)
        defer {
            sortProgress = nil
            saveTriageMemory()
            saveStats()
        }

        var movedByLane: [String: Int] = [:]
        var leftInInbox = 0
        /// Why each message that stayed put did, and who decided, for the summary.
        var leftNotes: [String] = []
        var claudeErrors: [String] = []
        var movedToSpam = 0
        var needsModel = 0
        var failures: [String] = []
        /// What a sort you asked for did, so ⌘Z can put it all back in Inbox.
        var undoSteps: [UndoStep] = []
        /// The threads it moved, so undoing the sort takes them out of the counts too.
        var movedRecords: [String: MailStats.SortRecord] = [:]

        for thread in candidates {
            guard !Task.isCancelled, inboxID == selectedInboxID else { break }
            defer { sortProgress?.done += 1 }
            // Skip anything that was moved or archived while this was running.
            guard let current = self.thread(thread.id), column(of: current) == .inbox else { continue }

            do {
                var decision: TriageDecision
                let threadSender = thread.sender?.address ?? ""
                if catchesSpam, triageMemory.isSpammer(threadSender) {
                    decision = .knownSpammer("You marked this sender's mail as spam before.")
                } else if let known = knownHome(for: thread, lanes: currentLanes) {
                    decision = known
                } else if modelProblem != nil {
                    needsModel += 1
                    continue
                } else if !trigger.isInteractive && PowerState.shared.isThermallyConstrained {
                    // Wait until the device cools down before running automatic LLM triage;
                    // known senders above still sort instantly with zero model cost.
                    continue
                } else {
                    let emails = try await emails(
                        in: thread.id,
                        inboxID: self.inboxID(for: thread.id),
                        requestPriority: trigger.isInteractive ? .user : .background
                    )
                    guard !Task.isCancelled else { break }
                    guard let email = emails.last(where: { $0.direction == "inbound" }) ?? emails.last else { continue }
                    let sender = EmailAddress(parsing: email.from).address
                    let subjectText = email.subject ?? thread.subject ?? ""
                    var plainBody = await Task.detached(priority: .utility) {
                        EmailText.plain(email)
                    }.value
                    // Image-only mail (flyers, graphic receipts, visual newsletters): read text
                    // from any already-embedded or privately cached images via Vision OCR.
                    if plainBody.count < 240,
                       let htmlForOCR = PrivateImageLoader.remembered(key: email.id)?.html ?? email.html,
                       htmlForOCR.contains("data:image/") {
                        let imageText = await VisionTextExtractor.extractText(fromHTML: htmlForOCR, cacheKey: email.id)
                        if !imageText.isEmpty {
                            plainBody = plainBody.isEmpty ? imageText : "\(plainBody)\n\n[Text in images]\n\(imageText)"
                        }
                    }
                    guard !Task.isCancelled else { break }
                    let rankedExamples = await SemanticPrecedentRanker.shared.rank(
                        examples: triageMemory.examples,
                        forSender: sender,
                        subject: subjectText,
                        bodyExcerpt: plainBody,
                        validLanes: laneIDs,
                        limit: 12
                    )
                    guard !Task.isCancelled else { break }
                    let precedents = rankedExamples.map { example in
                        TriagePrecedent(
                            sender: example.sender,
                            subject: example.subject,
                            laneName: example.laneID.flatMap { id in currentLanes.first { $0.id == id }?.name },
                            correctedFromLaneName: example.correctedFromLaneID.flatMap { id in currentLanes.first { $0.id == id }?.name }
                        )
                    }
                    decision = try await engine.classify(
                        TriageCandidate(sender: email.from, subject: subjectText, body: plainBody),
                        precedents: precedents
                    )
                }
                guard inboxID == selectedInboxID else { break }
                // Someone you rescued from Spam is never sent back there by a model.
                if decision.isSpam, triageMemory.isTrusted(threadSender) { decision = decision.downgraded() }
                decisions[thread.id] = decision
                triageMemory.handled?.insert(thread.id)

                var outcome = MailStats.Outcome.stayed
                if decision.shouldMarkSpam {
                    if let step = await remove(expand([thread.id]), to: .spam, title: "Sort Inbox") {
                        undoSteps.append(step)
                        outcome = .spam
                    }
                    movedToSpam += 1
                } else if decision.shouldMove, let laneID = decision.laneID {
                    if let step = await file(filings([thread.id], to: .lane(laneID), byUser: false), title: "Sort Inbox") {
                        undoSteps.append(step)
                        outcome = .lane
                    }
                    celebrate(thread.id)
                    movedByLane[decision.laneName ?? "a lane", default: 0] += 1
                } else {
                    leftInInbox += 1
                    let subject = thread.subject?.isEmpty == false ? thread.subject! : "(no subject)"
                    let why = decision.reason.isEmpty ? "no reason given" : decision.reason
                    leftNotes.append("• \(subject.prefix(40)): \(why) (\(decision.source.rawValue))")
                }
                if let problem = decision.claudeError { claudeErrors.append(problem) }
                if inboxID == selectedInboxID {
                    let record = MailStats.SortRecord(
                        date: .now,
                        sorter: MailStats.Sorter(decision.source),
                        outcome: outcome,
                        laneID: outcome == .lane ? decision.laneID : nil
                    )
                    stats.sorts[thread.id] = record
                    if record.moved { movedRecords[thread.id] = record }
                }

                // Fallback local notification during passive auto-sort (e.g. if iOS throttled a silent push).
                if trigger == .automatic,
                   PushManager.shared.isEnabled,
                   !current.read,
                   Date.now.timeIntervalSince(current.receivedAt) <= 30 * 60,
                   let owner = self.inboxID(for: thread.id) {
                    let muted = isMutedSender(threadSender, inboxID: owner)
                    let vip = !muted && isVIPSender(threadSender, inboxID: owner)
                    let targetStackName: String? = switch outcome {
                    case .lane:
                        if !muted,
                           let laneID = decision.laneID,
                           let laneName = decision.laneName ?? currentLanes.first(where: { $0.id == laneID })?.name,
                           vip || shouldNotify(labelID: laneID, laneName: laneName, inboxID: owner) {
                            laneName
                        } else {
                            nil
                        }
                    case .stayed:
                        if muted {
                            nil
                        } else if vip {
                            "VIP"
                        } else {
                            shouldNotifyInbox(inboxID: owner) ? "Inbox" : nil
                        }
                    case .spam:
                        nil
                    }
                    if let targetStackName {
                        let loaded: [ThreadEmail]
                        if let cached = readyEmails(in: thread.id) {
                            loaded = cached
                        } else {
                            loaded = (try? await emailsOfOne(thread.id, inboxID: owner, diskPriority: .utility, requestPriority: .background)) ?? []
                        }
                        if let latest = loaded.last(where: { $0.direction == "inbound" }) {
                            await OTPNotifier.shared.notifyMailIfNeeded(
                                emailID: latest.id,
                                threadID: thread.id,
                                inboxID: owner,
                                senderName: latest.sender.name,
                                senderAddress: latest.sender.address,
                                subject: latest.subject ?? current.subject ?? "",
                                stackName: targetStackName,
                                receivedAt: latest.receivedAt
                            )
                        }
                    }
                }
            } catch is CancellationError {
                break
            } catch {
                // Not marked as handled, so the next refresh tries again.
                failures.append("\(thread.subject ?? "A message"): \(error.localizedDescription)")
            }
        }

        if trigger.isInteractive, inboxID == selectedInboxID {
            history.add(counted(together("Sort Inbox", undoSteps), records: movedRecords))
        }
        if trigger == .refresh {
            let movedCount = movedByLane.values.reduce(0, +) + movedToSpam
            if movedCount > 0 {
                showToast("Sorted \(movedCount) \(movedCount == 1 ? "message" : "messages")")
            }
            return
        }
        guard trigger.announcesSummary else { return }
        var lines: [String] = []
        if !movedByLane.isEmpty {
            lines.append(movedByLane.sorted { $0.key < $1.key }.map { "\($0.value) → \($0.key)" }.joined(separator: ", "))
        }
        if movedToSpam > 0 { lines.append("\(movedToSpam) moved to Spam. Check the Spam view if something's missing.") }
        if leftInInbox > 0 {
            lines.append(([ "\(leftInInbox) left in Inbox (no clear match)." ] + leftNotes.prefix(5)).joined(separator: "\n"))
        }
        if let problem = claudeErrors.first {
            lines.append("Claude couldn't check \(claudeErrors.count), so the on-device answer was used. \(problem)")
        }
        if needsModel > 0, let modelProblem { lines.append("\(needsModel) not read. \(modelProblem)") }
        if !failures.isEmpty { lines.append("Couldn't sort \(failures.count):\n" + failures.prefix(3).joined(separator: "\n")) }
        sortSummary = lines.isEmpty ? "Nothing to sort." : lines.joined(separator: "\n")
    }

    /// Undoing a sort also takes what it did out of Analytics; redoing it puts that back.
    private func counted(_ sort: UndoStep?, records: [String: MailStats.SortRecord]) -> UndoStep? {
        guard let sort else { return nil }
        return step(sort.title) {
            for id in records.keys { self.stats.sorts[id] = nil }
            self.saveStats()
            guard let redo = await sort.reverse() else { return nil }
            return self.step(sort.title) {
                self.stats.sorts.merge(records) { _, recorded in recorded }
                self.saveStats()
                return self.counted(await redo.reverse(), records: records)
            }
        }
    }

    private func celebrate(_ threadID: String) {
        justSorted.insert(threadID)
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            justSorted.remove(threadID)
        }
    }

    /// Where a sender's mail goes without asking a model: the lane you've filed them into, or
    /// failing that, the one lane their other mail on the board already sits in.
    private func knownHome(for thread: ThreadSummary, lanes: [Lane]) -> TriageDecision? {
        guard let sender = thread.sender?.address.lowercased(), !sender.isEmpty else { return nil }
        let laneIDs = Set(lanes.map(\.id))

        func decision(_ laneID: String, reason: String) -> TriageDecision? {
            guard let lane = lanes.first(where: { $0.id == laneID }) else { return nil }
            return TriageDecision(laneID: lane.id, laneName: lane.name, confidence: .high, reason: reason, source: .history)
        }

        if let laneID = triageMemory.lane(forSender: sender, validLanes: laneIDs) {
            return decision(laneID, reason: "You filed this sender's mail here before.")
        }
        // Your own filing of this sender was mixed (or back to Inbox): let the models read it.
        guard !triageMemory.hasHistory(sender: sender) else { return nil }

        let homes = threads
            .filter { $0.id != thread.id && $0.sender?.address.lowercased() == sender }
            .compactMap { other in other.labels.first { laneIDs.contains($0.id) }?.id }
        if homes.count >= 2, Set(homes).count == 1 {
            return decision(homes[0], reason: "This sender's other mail is all in this lane.")
        }
        return nil
    }

    private func updateThread(_ id: String, _ change: (inout ThreadSummary) -> Void) {
        if let index = threads.firstIndex(where: { $0.id == id }) {
            change(&threads[index])
        } else if var thread = offBoard[id] {
            change(&thread)
            offBoard[id] = thread
        }
    }

    // MARK: Search

    /// Searches the text of every email in Inbox and Archive for the words typed.
    func searchMail(_ text: String?, sender: String? = nil, startDate: String? = nil, endDate: String? = nil) async throws -> [ThreadSummary] {
        guard let client, let active = selectedInboxID else { return [] }
        if isUnified {
            let targets = inboxes
            var merged: [ThreadSummary] = []
            var seen = Set<String>()
            await withTaskGroup(of: (String, [ThreadSummary])?.self) { group in
                for inbox in targets {
                    group.addTask {
                        guard let list = try? await client.searchThreads(inboxID: inbox.id, text: text, sender: sender, startDate: startDate, endDate: endDate) else { return nil }
                        return (inbox.id, list)
                    }
                }
                for await pair in group {
                    if let (ownerID, list) = pair {
                        for item in list where seen.insert(item.id).inserted {
                            threadInboxID[item.id] = ownerID
                            merged.append(thread(item.id) ?? item)
                        }
                    }
                }
            }
            guard selectedInboxID == active else { return [] }
            return merged.sorted { $0.receivedAt > $1.receivedAt }
        }
        let found = try await client.searchThreads(inboxID: active, text: text, sender: sender, startDate: startDate, endDate: endDate)
        guard active == selectedInboxID else { return [] }
        for item in found { threadInboxID[item.id] = active }
        // The search index can lag by a minute; the board's copy of a thread is the current one.
        return found.map { thread($0.id) ?? $0 }
    }

    /// Finds mail from a description: a model picks the words (and sender or dates) to search
    /// for, then each search runs against Inbox and Archive. `note` says what was searched.
    func smartSearch(_ description: String) async throws -> (threads: [ThreadSummary], note: String, plan: SearchPlan) {
        let plan = try await SearchPlanner(claudeAPIKey: Keychain.read(.anthropicAPIKey)).plan(for: description)

        func run(filtered: Bool) async throws -> [ThreadSummary] {
            var seen = Set<String>()
            var results: [ThreadSummary] = []
            for keywords in plan.keywordSets {
                let found = try await searchMail(
                    keywords,
                    sender: filtered ? plan.sender : nil,
                    startDate: filtered ? plan.startDate : nil,
                    endDate: filtered ? plan.endDate : nil
                )
                results += found.filter { seen.insert($0.id).inserted }
            }
            return results
        }

        var results = try await run(filtered: true)
        var note = plan.summary
        // A guessed sender or date that's slightly off hides everything; fall back to the words alone.
        if results.isEmpty, plan.hasFilters {
            results = try await run(filtered: false)
            if !results.isEmpty { note = plan.keywordSets.map { "“\($0)”" }.joined(separator: ", ") + " (any sender, any date)" }
        }
        return (results, note, plan)
    }

    /// Call before showing a thread from search, so the reader can find it if it isn't on the board.
    func prepareToOpen(_ thread: ThreadSummary) {
        if !threads.contains(where: { $0.id == thread.id }) { offBoard[thread.id] = thread }
    }

    /// Moves a thread out of Archive, Spam or Trash and back to the board. It keeps its lane
    /// label, so it returns to that lane. Rescuing mail from Spam also marks its sender as
    /// trusted, so the sorter never sends them there again.
    func unarchive(_ archived: ThreadSummary) async {
        await history.perform { await bringBack(archived) }
    }

    private func bringBack(_ archived: ThreadSummary) async -> UndoStep? {
        guard let client, let inboxID = inboxID(for: archived.id) else { return nil }
        let active = selectedInboxID
        do {
            try await client.updateThread(inboxID: inboxID, threadID: archived.id, folder: .inbox)
            guard selectedInboxID == active else { return nil }
            var thread = self.thread(archived.id) ?? archived
            let from = thread.folder
            let title = from == .spam ? "Not Spam" : "Move to Inbox"
            var steps: [UndoStep] = []
            if from == .spam, let sender = thread.sender?.address, let trusted = setSpamStatus(false, sender: sender) {
                steps.append(trusted)
            }
            thread.folder = .inbox
            offBoard[archived.id] = nil
            for key in Array(folderThreads.keys) { folderThreads[key]?.removeAll { $0.id == archived.id } }
            decisions[archived.id] = nil
            if !threads.contains(where: { $0.id == thread.id }) {
                let index = threads.firstIndex { $0.receivedAt < thread.receivedAt } ?? threads.endIndex
                threads.insert(thread, at: index)
            }
            triageMemory.handled?.insert(thread.id)
            saveTriageMemory()
            saveBoard()
            if from != .inbox {
                steps.append(step(title) { await self.remove([archived.id], to: from, title: title) })
            }
            return UndoStep.all(title, steps)
        } catch {
            errorMessage = "Couldn't move that thread back. \(error.localizedDescription)"
            return nil
        }
    }

    // MARK: Lane management

    func createLane(name: String, colorHex: String, description: String) async -> Bool {
        guard let client, let active = selectedInboxID else { return false }
        if isUnified {
            do {
                for inbox in inboxes {
                    let existing = labelsByInbox[inbox.id]?.first { Self.unifiedLaneID(forName: $0.name) == Self.unifiedLaneID(forName: name) }
                    if existing == nil {
                        let newID = try await client.createLabel(inboxID: inbox.id, name: name, color: colorHex)
                        var perInbox = LaneSettingsStore.load(inboxID: inbox.id)
                        perInbox.descriptions[newID] = description
                        LaneSettingsStore.save(perInbox, inboxID: inbox.id)
                        let fresh = try await client.listLabels(inboxID: inbox.id)
                        labelsByInbox[inbox.id] = fresh
                        lastLabelsFetchAt[inbox.id] = .now
                    }
                }
                let unifiedID = Self.unifiedLaneID(forName: name)
                laneSettings.order = lanes.map(\.id).filter { $0 != unifiedID } + [unifiedID]
                laneSettings.descriptions[unifiedID] = description
                saveLaneSettings()
                labels = inboxes.flatMap { labelsByInbox[$0.id] ?? [] }
                return true
            } catch {
                errorMessage = error.localizedDescription
                return false
            }
        }
        do {
            let id = try await client.createLabel(inboxID: active, name: name, color: colorHex)
            laneSettings.order = lanes.map(\.id) + [id]
            laneSettings.descriptions[id] = description
            saveLaneSettings()
            labels = try await client.listLabels(inboxID: active)
            labelsByInbox[active] = labels
            lastLabelsFetchAt[active] = .now
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func updateLane(_ lane: Lane, name: String, colorHex: String, description: String) async -> Bool {
        guard let client, let active = selectedInboxID else { return false }
        if isUnified {
            do {
                let targetKey = Self.unifiedLaneID(forName: lane.name)
                let newKey = Self.unifiedLaneID(forName: name)
                for inbox in inboxes {
                    guard let match = labelsByInbox[inbox.id]?.first(where: { Self.unifiedLaneID(forName: $0.name) == targetKey }) else { continue }
                    if name != match.name || colorHex.uppercased() != match.color.uppercased() {
                        try await client.updateLabel(inboxID: inbox.id, labelID: match.id, name: name, color: colorHex)
                        labelsByInbox[inbox.id] = try await client.listLabels(inboxID: inbox.id)
                        lastLabelsFetchAt[inbox.id] = .now
                    }
                    var perInbox = LaneSettingsStore.load(inboxID: inbox.id)
                    perInbox.descriptions[match.id] = description
                    LaneSettingsStore.save(perInbox, inboxID: inbox.id)
                }
                if targetKey != newKey {
                    laneSettings.order = laneSettings.order.map { $0 == targetKey ? newKey : $0 }
                    laneSettings.descriptions[targetKey] = nil
                    if let oldExpiry = laneSettings.expiry?[targetKey] {
                        laneSettings.expiry?[targetKey] = nil
                        laneSettings.expiry?[newKey] = oldExpiry
                    }
                    if laneSettings.notifyLanes?.remove(targetKey) != nil {
                        laneSettings.notifyLanes?.insert(newKey)
                    }
                }
                laneSettings.descriptions[newKey] = description
                saveLaneSettings()
                labels = inboxes.flatMap { labelsByInbox[$0.id] ?? [] }
                return true
            } catch {
                errorMessage = error.localizedDescription
                return false
            }
        }
        do {
            if name != lane.name || colorHex.uppercased() != lane.colorHex.uppercased() {
                try await client.updateLabel(inboxID: active, labelID: lane.id, name: name, color: colorHex)
                labels = try await client.listLabels(inboxID: active)
                labelsByInbox[active] = labels
                lastLabelsFetchAt[active] = .now
                threads = try await client.recentThreads(inboxID: active)
            }
            laneSettings.descriptions[lane.id] = description
            saveLaneSettings()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Deleting the label sends its threads back to Inbox; Resend removes it from every thread.
    func deleteLane(_ lane: Lane) async {
        guard let client, let active = selectedInboxID else { return }
        if isUnified {
            do {
                let targetKey = Self.unifiedLaneID(forName: lane.name)
                var removedLabelIDs = Set<String>()
                for inbox in inboxes {
                    guard let match = labelsByInbox[inbox.id]?.first(where: { Self.unifiedLaneID(forName: $0.name) == targetKey }) else { continue }
                    try await client.deleteLabel(inboxID: inbox.id, labelID: match.id)
                    removedLabelIDs.insert(match.id)
                    labelsByInbox[inbox.id]?.removeAll { $0.id == match.id }
                }
                labels.removeAll { removedLabelIDs.contains($0.id) }
                for index in threads.indices {
                    threads[index].labels.removeAll { removedLabelIDs.contains($0.id) }
                }
                laneSettings.order.removeAll { $0 == lane.id }
                laneSettings.descriptions[lane.id] = nil
                laneSettings.expiry?[lane.id] = nil
                laneSettings.notifyLanes?.remove(lane.id)
                saveLaneSettings()
            } catch {
                errorMessage = error.localizedDescription
            }
            return
        }
        do {
            try await client.deleteLabel(inboxID: active, labelID: lane.id)
            labels.removeAll { $0.id == lane.id }
            labelsByInbox[active] = labels
            for index in threads.indices {
                threads[index].labels.removeAll { $0.id == lane.id }
            }
            laneSettings.order.removeAll { $0 == lane.id }
            laneSettings.descriptions[lane.id] = nil
            laneSettings.expiry?[lane.id] = nil
            laneSettings.notifyLanes?.remove(lane.id)
            saveLaneSettings()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func moveLane(_ lane: Lane, by offset: Int) {
        var order = lanes.map(\.id)
        guard let from = order.firstIndex(of: lane.id) else { return }
        let to = from + offset
        guard order.indices.contains(to) else { return }
        order.swapAt(from, to)
        history.add(setLaneOrder(order))
    }

    /// Moves a lane to sit at another lane's position (for drag-and-drop column reordering).
    func moveLane(id sourceID: String, toTargetID targetID: String) {
        guard sourceID != targetID else { return }
        var order = lanes.map(\.id)
        guard let from = order.firstIndex(of: sourceID),
              let to = order.firstIndex(of: targetID) else { return }
        let moved = order.remove(at: from)
        order.insert(moved, at: to)
        history.add(setLaneOrder(order))
    }

    /// Moves a lane to the very front of the board (e.g. dropped onto the Inbox column).
    func moveLaneToFront(id sourceID: String) {
        var order = lanes.map(\.id)
        guard let from = order.firstIndex(of: sourceID), from > 0 else { return }
        let moved = order.remove(at: from)
        order.insert(moved, at: 0)
        history.add(setLaneOrder(order))
    }

    private func setLaneOrder(_ order: [String]) -> UndoStep? {
        let previous = lanes.map(\.id)
        guard order != previous else { return nil }
        laneSettings.order = order
        saveLaneSettings()
        return step("Move Lane") { self.setLaneOrder(previous) }
    }

    /// Saves the lane editor's changes as one step: Undo puts back the name, color, description,
    /// notifications setting, and clean-up rule, and returns any mail the new rule cleared out.
    func editLane(_ lane: Lane, name: String, colorHex: String, description: String, expiry: LaneExpiry?, notifies: Bool) async -> Bool {
        var ok = false
        await history.perform {
            let result = await applyLaneEdit(laneID: lane.id, name: name, colorHex: colorHex, description: description, expiry: expiry, notifies: notifies)
            ok = result.ok
            return result.step
        }
        return ok
    }

    private func applyLaneEdit(
        laneID: String, name: String, colorHex: String, description: String, expiry: LaneExpiry?, notifies: Bool
    ) async -> (ok: Bool, step: UndoStep?) {
        guard let old = lane(laneID) else { return (false, nil) }
        let oldExpiry = self.expiry(forLane: laneID)
        let oldNotifies = self.notifies(forLane: laneID)
        guard await updateLane(old, name: name, colorHex: colorHex, description: description) else { return (false, nil) }
        let effectiveLaneID = isUnified ? Self.unifiedLaneID(forName: name) : laneID
        let cleared = await setExpiry(expiry, laneID: effectiveLaneID)
        if notifies != oldNotifies {
            setNotifies(notifies, forLane: effectiveLaneID)
        }

        let unchanged = name == old.name && colorHex.uppercased() == old.colorHex.uppercased()
            && description == old.description && expiry == oldExpiry && notifies == oldNotifies
        guard !unchanged else { return (true, nil) }
        return (true, step("Edit Lane") {
            // The old rule first, so a refresh meanwhile can't clear the mail out again.
            self.storeExpiry(oldExpiry, laneID: effectiveLaneID)
            if notifies != oldNotifies {
                self.setNotifies(oldNotifies, forLane: effectiveLaneID)
            }
            _ = await cleared?.reverse()
            guard let current = self.lane(effectiveLaneID),
                  await self.updateLane(current, name: old.name, colorHex: old.colorHex, description: old.description)
            else { return nil }
            return self.step("Edit Lane") {
                await self.applyLaneEdit(laneID: laneID, name: name, colorHex: colorHex, description: description, expiry: expiry, notifies: notifies).step
            }
        })
    }

    // MARK: On-demand email summaries

    var summaryStyle: SummaryStyle {
        get {
            UserDefaults.standard.string(forKey: ThreadSummarizer.styleKey)
                .flatMap(SummaryStyle.init(rawValue:)) ?? .adaptive
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: ThreadSummarizer.styleKey)
        }
    }

    /// Cached summary for `threadID` when it still matches the currently loaded messages.
    func summary(for threadID: String, emails: [ThreadEmail]) -> ThreadSummaryResult? {
        guard let cached = threadSummaries[threadID],
              let latestID = emails.last?.id,
              cached.messageCount == emails.count,
              cached.latestEmailID == latestID else { return nil }
        return cached
    }

    /// Summarizes an open email or thread strictly on demand using Apple's on-device model first,
    /// falling back to Claude for long threads or when Apple Intelligence is unavailable.
    func summarize(threadID: String, emails: [ThreadEmail], style: SummaryStyle? = nil, force: Bool = false) async {
        guard !emails.isEmpty, let latestID = emails.last?.id else { return }
        guard !summarizingThreads.contains(threadID) else { return }

        let chosenStyle = style ?? summaryStyle
        if !force,
           let cached = summary(for: threadID, emails: emails),
           cached.style == chosenStyle {
            return
        }

        summarizingThreads.insert(threadID)
        summaryErrors[threadID] = nil
        defer { summarizingThreads.remove(threadID) }

        let subjectText = thread(threadID)?.subject ?? emails.last?.subject ?? ""
        var messages: [ThreadSummarizer.Message] = []
        messages.reserveCapacity(emails.count)

        for email in emails {
            var plain = await Task.detached(priority: .userInitiated) {
                EmailText.plain(email)
            }.value
            if plain.count < 240,
               let htmlForOCR = PrivateImageLoader.remembered(key: email.id)?.html ?? email.html,
               htmlForOCR.contains("data:image/") {
                let imageText = await VisionTextExtractor.extractText(fromHTML: htmlForOCR, cacheKey: email.id)
                if !imageText.isEmpty {
                    plain = plain.isEmpty ? imageText : "\(plain)\n\n[Text in images]\n\(imageText)"
                }
            }
            messages.append(ThreadSummarizer.Message(
                sender: email.sender.displayName,
                date: email.receivedAt,
                direction: email.direction,
                body: plain
            ))
        }

        do {
            let summarizer = ThreadSummarizer(claudeAPIKey: Keychain.read(.anthropicAPIKey))
            let result = try await summarizer.summarize(
                subject: subjectText,
                messages: messages,
                style: chosenStyle,
                latestEmailID: latestID
            )
            threadSummaries[threadID] = result
        } catch is CancellationError {
            return
        } catch {
            summaryErrors[threadID] = error.localizedDescription
        }
    }

    func dismissSummary(for threadID: String) {
        threadSummaries[threadID] = nil
        summaryErrors[threadID] = nil
    }

    // MARK: Lane descriptions

    /// Proposes a description for a lane from the mail in it (and mail you filed there before
    /// that has since left), worded to set it apart from your other lanes. Nothing is saved;
    /// the lane editor shows the proposal for you to keep, edit, or undo.
    func suggestDescription(for lane: Lane) async throws -> String {
        var samples: [LaneDescriber.Sample] = []
        var seen = Set<String>()
        for thread in threads(in: .lane(lane.id)).prefix(30) {
            let sender = senderName(of: thread)
            let subject = thread.subject ?? ""
            guard seen.insert("\(sender.lowercased())|\(subject.lowercased())").inserted else { continue }
            // A few get the start of their text too, when it's already in memory.
            let excerpt = samples.count < 10
                ? readyEmails(in: thread.id).flatMap { $0.last { $0.direction == "inbound" } ?? $0.last }.map { String(EmailText.plain($0).prefix(300)) }
                : nil
            samples.append(.init(sender: sender, subject: subject, excerpt: excerpt))
        }
        for example in triageMemory.examples.reversed() where example.laneID == lane.id && samples.count < 45 {
            guard seen.insert("\(example.sender.lowercased())|\(example.subject.lowercased())").inserted else { continue }
            samples.append(.init(sender: example.sender, subject: example.subject))
        }
        guard !samples.isEmpty else {
            throw TriageError.noModelAvailable("Put a few emails in \(lane.name) first, so there's something to learn from.")
        }

        let others = lanes.filter { $0.id != lane.id }.map { other in
            LaneDescriber.OtherLane(
                name: other.name,
                description: other.description,
                subjects: threads(in: .lane(other.id)).prefix(4).compactMap(\.subject)
            )
        }
        var corrections: [LaneDescriber.Correction] = []
        for example in triageMemory.examples.reversed() where corrections.count < 10 {
            guard let fromID = example.correctedFromLaneID else { continue }
            if example.laneID == lane.id, fromID != lane.id {
                let fromName = lanes.first { $0.id == fromID }?.name ?? "another lane"
                corrections.append(.init(sender: example.sender, subject: example.subject, otherLaneName: fromName, movedIntoThisLane: true))
            } else if fromID == lane.id, example.laneID != lane.id {
                let toName = example.laneID.flatMap { id in lanes.first { $0.id == id }?.name } ?? "Inbox"
                corrections.append(.init(sender: example.sender, subject: example.subject, otherLaneName: toName, movedIntoThisLane: false))
            }
        }
        return try await LaneDescriber(claudeAPIKey: Keychain.read(.anthropicAPIKey))
            .describe(laneName: lane.name, current: lane.description, samples: samples, others: others, corrections: corrections)
    }

    // MARK: Lane clean-up

    func expiry(forLane laneID: String) -> LaneExpiry? { laneSettings.expiry?[laneID] }

    /// Sets (or with `nil`, removes) a lane's clean-up rule and applies it straight away.
    /// Returns the step that brings back whatever it cleared.
    @discardableResult
    func setExpiry(_ expiry: LaneExpiry?, laneID: String) async -> UndoStep? {
        guard laneSettings.expiry?[laneID] != expiry else { return nil }
        storeExpiry(expiry, laneID: laneID)
        return await expireOldMail()
    }

    private func storeExpiry(_ expiry: LaneExpiry?, laneID: String) {
        var all = laneSettings.expiry ?? [:]
        all[laneID] = expiry
        laneSettings.expiry = all
        saveLaneSettings()
    }

    /// The cards in a lane that a rule would clear out now. Age is counted from the newest
    /// email in the thread, so a conversation that's still going isn't old. Mail you've written
    /// a note on is never cleared.
    func expiring(inLane laneID: String, rule: LaneExpiry) -> [ThreadSummary] {
        let cutoff = Date.now.addingTimeInterval(-Double(rule.days) * 86_400)
        return threads(in: .lane(laneID)).filter { thread in
            thread.receivedAt < cutoff && !(rule.unreadOnly && thread.read) && notes(for: thread.id).isEmpty
        }
    }

    /// Moves mail that has outstayed its lane's rule to Trash (where Resend keeps it for 30
    /// days). Runs after each refresh. Not a filing example: the sorter learns nothing from it.
    /// Isn't recorded for undo by itself: it's the lane's rule at work, not something you did.
    @discardableResult
    func expireOldMail() async -> UndoStep? {
        guard let rules = laneSettings.expiry, !rules.isEmpty else { return nil }
        let laneIDs = Set(lanes.map(\.id))
        let old = rules.filter { laneIDs.contains($0.key) }.flatMap { expiring(inLane: $0.key, rule: $0.value).map(\.id) }
        guard !old.isEmpty else { return nil }
        return await remove(expand(old), to: .trash, title: "Clean Up")
    }

    private func saveLaneSettings() {
        guard let selectedInboxID else { return }
        laneSettings.modifiedAt = .now
        LaneSettingsStore.save(laneSettings, inboxID: selectedInboxID)
        CloudStore.setLaneSettings(laneSettings, inboxID: selectedInboxID)
    }
}
