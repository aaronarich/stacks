import Foundation
import Observation
import Security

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

enum RefreshInterval: Int, CaseIterable, Identifiable {
    case off = 0
    case fiveMinutes = 5
    case fifteenMinutes = 15
    case thirtyMinutes = 30

    var id: Int { rawValue }
    var title: String { self == .off ? "Only when opened" : "Every \(rawValue) minutes" }
    var duration: Duration? { self == .off ? nil : .seconds(rawValue * 60) }
}

@Observable
final class AppModel {
    /// Labels whose names start with this are Stacks bookkeeping (e.g. "stacks/triaged"), not lanes.
    static let reservedLabelPrefix = "stacks/"
    private static let selectedInboxKey = "selectedInboxID"
    private static let defaultInboxKey = "defaultInboxID"
    static let autoSortKey = "autoSortNewMail"

    /// On unless turned off in Settings.
    private var autoSortEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.autoSortKey) as? Bool ?? true
    }

    /// The inbox Stacks opens to at launch. `nil` means whichever inbox was open last.
    var defaultInboxID: String? {
        didSet { UserDefaults.standard.set(defaultInboxID, forKey: Self.defaultInboxKey) }
    }

    private(set) var hasResendKey: Bool
    private(set) var inboxes: [Inbox] = []
    private(set) var selectedInboxID: String?
    private(set) var labels: [InboxLabel] = []
    private(set) var threads: [ThreadSummary] = []
    private(set) var isRefreshing = false
    private(set) var lastRefreshed: Date?
    var errorMessage: String?

    /// Set while "Sort Inbox" runs.
    private(set) var sortProgress: (done: Int, total: Int)?
    /// What the AI decided for each thread this session (shown on cards).
    private(set) var decisions: [String: TriageDecision] = [:]
    /// Result of the last sort, shown once.
    var sortSummary: String?
    /// Archive, Spam and Trash as last loaded, for browsing them. Not saved; loaded on demand.
    private(set) var folderThreads: [Folder: [ThreadSummary]] = [:]
    private(set) var loadingFolders: Set<Folder> = []
    /// How to unsubscribe from the list that sent an email, by email ID, once looked up.
    private(set) var unsubscribeOptions: [String: UnsubscribeOption] = [:]
    @ObservationIgnored private var unsubscribeChecked: Set<String> = []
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
    /// Incremented after sending a reply/forward so any open reader reloads live messages.
    private(set) var threadReloadToken: [String: Int] = [:]

    /// New mail and what the sorter did with it, for the Analytics tab. This device only.
    private(set) var stats = MailStats()

    /// Your merges and notes for the open inbox.
    private(set) var annotations = Annotations()

    /// Threads opened from search that aren't on the board, so the reader can show and act on them.
    private(set) var offBoard: [String: ThreadSummary] = [:]

    /// What ⌘Z and ⇧⌘Z take back and put back: the actions you take, not the sorter's.
    let history = UndoHistory()
    /// Moves of note files (aside on delete, back on undo), in the order they were asked for.
    @ObservationIgnored private var noteFileWork: Task<Void, Never>?

    private var laneSettings = LaneSettings()
    @ObservationIgnored private var triageMemory = TriageMemory()
    @ObservationIgnored private var client: ResendClient?
    /// Senders' names by address ("vsco@customer.vsco.co" → "VSCO"). Resend's thread list only
    /// has the address; the name is on each email, so it's learned as emails load and kept.
    private(set) var senderNames: [String: String] = [:]
    /// Messages already read from disk or Resend this run, keyed by inbox and thread, so opening
    /// an email is instant. Filled ahead of time by `prefetchEmails`.
    @ObservationIgnored private var emailMemory: [String: CachedThreadEmails] = [:]
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?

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
    }

    private func restoreLocal(inboxID: String?) {
        let snapshot = inboxID.flatMap(LocalStore.loadBoard(inboxID:))
        labels = snapshot?.labels ?? []
        threads = snapshot?.threads ?? []
        triageMemory = inboxID.map(LocalStore.loadTriageMemory(inboxID:)) ?? TriageMemory()
        senderNames = inboxID.map(LocalStore.loadSenderNames(inboxID:)) ?? [:]
        folderThreads = [:]
        drafts = []
        decisions = [:]
        offBoard = [:]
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

    /// Folds in what the other device saved to iCloud. Runs when an inbox loads and whenever
    /// iCloud delivers a change.
    func mergeFromCloud() {
        guard hasResendKey, let inboxID = selectedInboxID else { return }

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

    private func saveAnnotations() {
        guard let selectedInboxID else { return }
        AnnotationStore.save(annotations, inboxID: selectedInboxID)
        CloudStore.setAnnotations(annotations, inboxID: selectedInboxID)
    }

    private func saveBoard() {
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

    var selectedInbox: Inbox? { inboxes.first { $0.id == selectedInboxID } }

    var lanes: [Lane] {
        let order = laneSettings.order
        return labels
            .filter { !$0.name.lowercased().hasPrefix(Self.reservedLabelPrefix) }
            .sorted { a, b in
                let ia = order.firstIndex(of: a.id) ?? .max
                let ib = order.firstIndex(of: b.id) ?? .max
                return ia != ib ? ia < ib : a.createdAt < b.createdAt
            }
            .map { Lane(id: $0.id, name: $0.name, colorHex: $0.color, description: laneSettings.descriptions[$0.id] ?? "") }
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
        if annotations.merges.isEmpty {
            let laneIDs = Set(lanes.map(\.id))
            return threads.contains { thread in !thread.labels.contains { laneIDs.contains($0.id) } }
        }
        return !threads(in: .inbox).isEmpty
    }

    func lane(_ id: String) -> Lane? { lanes.first { $0.id == id } }

    /// A thread on the board, or one opened from search that isn't on it (archived mail).
    func thread(_ id: String) -> ThreadSummary? {
        if let onBoard = threads.first(where: { $0.id == id }) { return onBoard }
        if let opened = offBoard[id] { return opened }
        for list in folderThreads.values {
            if let found = list.first(where: { $0.id == id }) { return found }
        }
        return nil
    }

    /// The cards in a column. A merged group shows as one card: its most recently active thread,
    /// unread if any thread in the group is.
    func threads(in column: Column) -> [ThreadSummary] {
        let matching: [ThreadSummary]
        switch column {
        case .inbox:
            let laneIDs = Set(lanes.map(\.id))
            matching = threads.filter { thread in !thread.labels.contains { laneIDs.contains($0.id) } }
        case .lane(let labelID):
            matching = threads.filter { thread in thread.labels.contains { $0.id == labelID } }
        }
        guard !annotations.merges.isEmpty else { return matching }

        // `threads` is newest first, so the first member seen is the group's card.
        var cardFor: [String: String] = [:]
        var unreadGroups = Set<String>()
        for thread in threads {
            guard let group = annotations.group(containing: thread.id) else { continue }
            if cardFor[group.id] == nil { cardFor[group.id] = thread.id }
            if !thread.read { unreadGroups.insert(group.id) }
        }
        return matching.compactMap { thread in
            guard let group = annotations.group(containing: thread.id) else { return thread }
            guard cardFor[group.id] == thread.id else { return nil }
            var card = thread
            card.read = !unreadGroups.contains(group.id)
            return card
        }
    }

    /// The cards on the board that hold unread mail, across every lane.
    var unreadCards: [ThreadSummary] {
        columns.flatMap { threads(in: $0) }.filter { !$0.read }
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
        setMerges(previous.filter { !$0.threadIDs.contains(where: ids.contains) } + [MergeGroup(id: UUID().uuidString, threadIDs: ids)])

        var moves: UndoStep?
        if let newest = threads.first(where: { ids.contains($0.id) }) {
            let home = column(of: newest)
            moves = await file(ids.filter { $0 != newest.id }.map { Filing(threadID: $0, column: home, teaches: false) }, title: "Merge")
        }
        return step("Merge") {
            _ = await moves?.reverse()
            self.setMerges(previous)
            return self.step("Merge") { await self.applyMerge(ids) }
        }
    }

    func unmerge(threadID: String) {
        history.add(applyUnmerge(threadID))
    }

    private func applyUnmerge(_ threadID: String) -> UndoStep? {
        guard let group = annotations.group(containing: threadID) else { return nil }
        let previous = annotations.merges
        setMerges(previous.filter { $0.id != group.id })
        return step("Unmerge") {
            self.setMerges(previous)
            return self.step("Unmerge") { self.applyUnmerge(threadID) }
        }
    }

    private func setMerges(_ merges: [MergeGroup]) {
        annotations.merges = merges
        annotations.mergesModifiedAt = .now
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

            let note = ThreadNote(
                id: UUID().uuidString, threadID: threadID, text: text, attachments: attachments, createdAt: .now, modifiedAt: .now
            )
            annotations.notes.append(note)
            saveAnnotations()
            return noteStep(note, title: "Add Note")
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
        saveAnnotations()
        moveNoteFiles(note.attachments, aside: true)
    }

    /// Puts a deleted note back. It returns under a new ID: the old one is marked deleted, and
    /// that mark travels to your other devices, which would delete the note again.
    private func restoreNote(_ note: ThreadNote, title: String) -> UndoStep {
        let restored = ThreadNote(
            id: UUID().uuidString, threadID: note.threadID, text: note.text, attachments: note.attachments,
            createdAt: note.createdAt, modifiedAt: .now
        )
        annotations.notes.append(restored)
        annotations.notes.sort { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        saveAnnotations()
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
        let laneIDs = Set(lanes.map(\.id))
        return thread.labels.first { laneIDs.contains($0.id) }.map { .lane($0.id) } ?? .inbox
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
        Keychain.delete(.resendAPIKey)
        client = nil
        hasResendKey = false
        inboxes = []
        labels = []
        threads = []
        decisions = [:]
        triageMemory = TriageMemory()
        annotations = Annotations()
        offBoard = [:]
        prefetchTask?.cancel()
        emailMemory = [:]
        senderNames = [:]
        history.clear()
        LocalStore.removeAll()
    }

    func selectInbox(_ id: String?) {
        guard id != selectedInboxID else { return }
        selectedInboxID = id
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

    /// If a refresh is requested while one is running (e.g. you switch inboxes mid-load),
    /// another pass runs right after so the latest selection always loads.
    func refresh() async {
        guard let client else { return }
        guard !isRefreshing else {
            refreshRequested = true
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }

        repeat {
            refreshRequested = false
            await performRefresh(client)
        } while refreshRequested
    }

    @ObservationIgnored private var refreshRequested = false

    private func performRefresh(_ client: ResendClient) async {
        do {
            inboxes = try await client.listInboxes()
            if selectedInboxID == nil || !inboxes.contains(where: { $0.id == selectedInboxID }) {
                selectInbox(inboxes.first?.id)
            }
            guard let inboxID = selectedInboxID else { return }

            async let fetchedLabels = client.listLabels(inboxID: inboxID)
            async let fetchedThreads = client.recentThreads(inboxID: inboxID)
            let (newLabels, newThreads) = try await (fetchedLabels, fetchedThreads)
            guard inboxID == selectedInboxID else { return }
            labels = newLabels
            threads = newThreads
            lastRefreshed = .now
            didRefresh(inboxID: inboxID)
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Saves the fresh board, forgets threads that left it, and sorts whatever arrived.
    private func didRefresh(inboxID: String) {
        saveBoard()
        LocalStore.saveInboxes(inboxes)
        if stats.noteArrivals(threads) { saveStats() }

        let loaded = Set(threads.map(\.id))
        offBoard = offBoard.filter { !loaded.contains($0.key) }
        emailMemory = emailMemory.filter { key, _ in
            !key.hasPrefix("\(inboxID)/") || loaded.contains(String(key.dropFirst(inboxID.count + 1)))
        }
        prefetchEmails(inboxID: inboxID)
        if triageMemory.handled == nil {
            // First refresh on this device: mail already sitting in Inbox is the backlog, not new
            // mail. Leave it for "Sort Inbox" instead of sorting hundreds of threads unasked.
            triageMemory.handled = Set(threads(in: .inbox).map(\.id))
        } else {
            triageMemory.handled?.formIntersection(loaded)
        }
        saveTriageMemory()

        Task.detached(priority: .utility) {
            LocalStore.pruneThreadEmails(inboxID: inboxID, keeping: loaded)
        }
        if autoSortEnabled {
            Task { await sortNewMail() }
        }
        Task { await expireOldMail() }
        Task { await loadDrafts(quiet: true) }
    }

    /// A thread's messages. Served from disk while the thread is unchanged since they were saved;
    /// if Resend can't be reached, an older saved copy is better than nothing.
    /// For a merged group, that's every member's messages in date order.
    func emails(in threadID: String, inboxID: String? = nil, forceRefresh: Bool = false) async throws -> [ThreadEmail] {
        let others = (inboxID ?? selectedInboxID) == selectedInboxID ? members(of: threadID).filter { $0 != threadID } : []
        var all = try await emailsOfOne(threadID, inboxID: inboxID, forceRefresh: forceRefresh)
        guard !others.isEmpty else { return all }
        for id in others {
            // A member that can't be loaded (deleted, say) shouldn't hide the rest.
            all += (try? await emailsOfOne(id, inboxID: inboxID, forceRefresh: forceRefresh)) ?? []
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
        guard inboxID == selectedInboxID else { return }
        var names = senderNames
        // Oldest first, so the name on the latest email wins if a sender changed theirs.
        for email in emails where email.direction == "inbound" {
            if let name = email.sender.name { names[email.sender.address.lowercased()] = name }
        }
        guard names != senderNames else { return }
        senderNames = names
        LocalStore.saveSenderNames(names, inboxID: inboxID)
    }

    /// A thread's messages if they're already in memory and current: no waiting, no spinner.
    func readyEmails(in threadID: String, inboxID: String? = nil) -> [ThreadEmail]? {
        guard let inboxID = inboxID ?? selectedInboxID, inboxID == selectedInboxID else { return nil }
        var all: [ThreadEmail] = []
        for id in members(of: threadID) {
            guard let summary = thread(id), let held = emailMemory["\(inboxID)/\(id)"], held.matches(summary) else { return nil }
            all += held.emails
        }
        return all.sorted { $0.receivedAt < $1.receivedAt }
    }

    /// Loads every board thread's messages in the background after a refresh (from disk when
    /// they're saved, otherwise from Resend), newest first, so nothing waits on the network when
    /// you open it. Only Resend is contacted: no images are fetched, so no sender sees anything.
    private func prefetchEmails(inboxID: String) {
        prefetchTask?.cancel()
        let ids = threads.map(\.id).filter { emailMemory["\(inboxID)/\($0)"] == nil }
        guard !ids.isEmpty else { return }
        prefetchTask = Task { [weak self] in
            // A few at a time: well under Resend's 10 requests a second, and room for your own clicks.
            await withTaskGroup(of: Void.self) { group in
                var next = ids.makeIterator()
                func start() {
                    guard let id = next.next() else { return }
                    group.addTask { [weak self] in
                        guard !Task.isCancelled, let self, await self.selectedInboxID == inboxID else { return }
                        _ = try? await self.emailsOfOne(id, inboxID: inboxID)
                    }
                }
                for _ in 0..<3 { start() }
                while await group.next() != nil {
                    if Task.isCancelled { break }
                    start()
                }
            }
        }
    }

    private func emailsOfOne(_ threadID: String, inboxID: String?, forceRefresh: Bool = false) async throws -> [ThreadEmail] {
        guard let client, let inboxID = inboxID ?? selectedInboxID else { return [] }
        let key = "\(inboxID)/\(threadID)"
        let summary = inboxID == selectedInboxID ? thread(threadID) : nil
        if !forceRefresh, let held = emailMemory[key], let summary, held.matches(summary) { return held.emails }
        // Decoding a saved thread can take a moment for long HTML; keep it off the main thread.
        let cached: CachedThreadEmails? = if forceRefresh {
            nil
        } else {
            await Task.detached(priority: .userInitiated) {
                LocalStore.loadThreadEmails(inboxID: inboxID, threadID: threadID)
            }.value
        }
        if let cached, let summary, cached.matches(summary) {
            emailMemory[key] = cached
            learnSenderNames(from: cached.emails, inboxID: inboxID)
            return cached.emails
        }

        do {
            let emails = try await client.threadEmails(inboxID: inboxID, threadID: threadID)
            learnSenderNames(from: emails, inboxID: inboxID)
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
        guard let client, let inboxID = selectedInboxID, let original = thread(threadID) else { return (false, nil) }

        let laneIDs = Set(lanes.map(\.id))
        var newLabels = original.labels.filter { !laneIDs.contains($0.id) }
        if case .lane(let labelID) = column, let label = labels.first(where: { $0.id == labelID }) {
            newLabels.append(label.asThreadLabel)
        }
        guard Set(newLabels.map(\.id)) != Set(original.labels.map(\.id)) else { return (false, nil) }

        updateThread(threadID) { $0.labels = newLabels }
        do {
            let confirmed = try await client.setThreadLabels(inboxID: inboxID, threadID: threadID, labelIDs: newLabels.map(\.id))
            updateThread(threadID) { $0.labels = confirmed }
            saveBoard()
            var example: FilingExample?
            if byUser, inboxID == selectedInboxID {
                var laneID: String?
                if case .lane(let id) = column { laneID = id }
                if let sender = original.sender?.address, !sender.isEmpty {
                    example = triageMemory.record(sender: sender, subject: original.subject ?? "", laneID: laneID)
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
        guard let client, let inboxID = selectedInboxID, let original = thread(threadID), original.read != read else { return false }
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

    // MARK: Unsubscribe

    /// Looks up an email's List-Unsubscribe header (once) so the reader can offer the button.
    func findUnsubscribe(for email: ThreadEmail) async {
        guard let client, email.direction == "inbound", unsubscribeChecked.insert(email.id).inserted else { return }
        do {
            if let option = UnsubscribeOption(headers: try await client.receivedHeaders(emailID: email.id)) {
                unsubscribeOptions[email.id] = option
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
        guard let client, let inboxID = selectedInboxID, !loadingFolders.contains(folder) else { return }
        loadingFolders.insert(folder)
        defer { loadingFolders.remove(folder) }
        do {
            let found = try await client.recentThreads(inboxID: inboxID, folders: [folder], maxPages: 2)
            guard inboxID == selectedInboxID else { return }
            folderThreads[folder] = found
        } catch is CancellationError {
        } catch {
            errorMessage = "Couldn't load \(folder.title). \(error.localizedDescription)"
        }
    }

    // MARK: Sending, Replies & Drafts

    /// Opens the floating Compose sheet for a new message.
    func openNewCompose(inboxID: String? = nil) {
        composeRequest = .new(inboxID: inboxID ?? selectedInboxID)
    }

    /// Loads unsent drafts stored in Resend for the selected inbox.
    func loadDrafts(quiet: Bool = false) async {
        guard let client, let inboxID = selectedInboxID, !loadingDrafts else { return }
        loadingDrafts = true
        defer { loadingDrafts = false }
        do {
            let fetched = try await client.listDrafts(inboxID: inboxID)
            guard inboxID == selectedInboxID else { return }
            drafts = fetched.sorted {
                ($0.updatedAt ?? $0.createdAt ?? .distantPast) > ($1.updatedAt ?? $1.createdAt ?? .distantPast)
            }
        } catch is CancellationError {
        } catch {
            if !quiet { errorMessage = "Couldn't load drafts. \(error.localizedDescription)" }
        }
    }

    /// Fetches a draft's full body from Resend and opens it in the Compose sheet.
    func resumeDraft(_ draft: InboxDraft) async {
        guard let client, let inboxID = selectedInboxID else { return }
        do {
            let full = try await client.getDraft(inboxID: inboxID, draftID: draft.id)
            guard inboxID == selectedInboxID else { return }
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
        guard let client, let inboxID = inboxID ?? selectedInboxID else {
            throw ResendError.invalidResponse
        }
        let html = body.isEmpty ? nil : ComposeFormat.html(fromPlainText: body)
        let saved: InboxDraft
        if let draftID {
            saved = try await client.updateDraft(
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
            saved = try await client.createDraft(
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
        upsertLocalDraft(saved, inboxID: inboxID)
        return saved
    }

    /// Deletes an unsent draft from Resend.
    func deleteDraft(id: String, inboxID: String? = nil, quiet: Bool = false) async {
        guard let client, let inboxID = inboxID ?? selectedInboxID else { return }
        let removed = drafts.first { $0.id == id }
        if inboxID == selectedInboxID { drafts.removeAll { $0.id == id } }
        do {
            try await client.deleteDraft(inboxID: inboxID, draftID: id)
        } catch is CancellationError {
        } catch {
            if let removed, inboxID == selectedInboxID {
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
        guard let client, let inboxID = inboxID ?? selectedInboxID else {
            throw ResendError.invalidResponse
        }
        let html = ComposeFormat.html(fromPlainText: body)
        let prepared: InboxDraft
        if let draftID {
            prepared = try await client.updateDraft(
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
            prepared = try await client.createDraft(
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
        _ = try await client.sendDraft(inboxID: inboxID, draftID: prepared.id)
        if inboxID == selectedInboxID {
            drafts.removeAll { $0.id == prepared.id }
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
        guard let client, let inboxID = inboxID ?? selectedInboxID else {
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
        guard let client, let inboxID = inboxID ?? selectedInboxID else {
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
        guard inboxID == selectedInboxID else { return }
        drafts.removeAll { $0.id == draft.id }
        drafts.insert(draft, at: 0)
    }

    private func didSendInThread(threadID: String, inboxID: String) {
        emailMemory.removeValue(forKey: "\(inboxID)/\(threadID)")
        threadReloadToken[threadID, default: 0] += 1
        if inboxID == selectedInboxID, folderThreads[.sent] != nil {
            Task { await loadFolder(.sent) }
        }
    }

    /// Where a thread was before `takeOffBoard`, so Undo can put it back exactly there.
    private struct Removal: Sendable {
        /// As it was, `folder` included.
        let thread: ThreadSummary
        let wasOnBoard: Bool
        let wasOffBoard: Bool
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
        guard let client, let inboxID = selectedInboxID, var moving = thread(threadID), moving.folder != folder else { return nil }
        // Wherever it is now (the board, a folder being browsed, or just open from search), it
        // leaves at once and shows up in the folder it's going to, if that one is loaded.
        let boardIndex = threads.firstIndex { $0.id == threadID }
        let before = (folderThreads, offBoard[threadID])
        let removal = Removal(thread: moving, wasOnBoard: boardIndex != nil, wasOffBoard: offBoard[threadID] != nil)
        if let boardIndex { threads.remove(at: boardIndex) }
        for key in Array(folderThreads.keys) { folderThreads[key]?.removeAll { $0.id == threadID } }
        offBoard[threadID] = nil
        let removed = moving
        moving.folder = folder
        if folderThreads[folder] != nil {
            let at = folderThreads[folder]!.firstIndex { $0.receivedAt < moving.receivedAt } ?? folderThreads[folder]!.endIndex
            folderThreads[folder]!.insert(moving, at: at)
        }
        do {
            try await client.updateThread(inboxID: inboxID, threadID: threadID, folder: folder)
            if boardIndex != nil { saveBoard() }
            return removal
        } catch {
            if let boardIndex { threads.insert(removed, at: min(boardIndex, threads.count)) }
            (folderThreads, offBoard[threadID]) = before
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Undoes `takeOffBoard`: the thread returns to the folder it came from, and shows again on
    /// the board, in the folder list, or as the search result it was.
    private func putBack(_ removal: Removal) async -> Bool {
        guard let client, let inboxID = selectedInboxID else { return false }
        let id = removal.thread.id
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

    /// Sorts everything in Inbox, including mail that was looked at before, and reports back.
    func sortInbox() async {
        await sort(threads(in: .inbox), announce: true)
    }

    /// Sorts Inbox threads that haven't been looked at yet. Runs quietly after each refresh.
    private func sortNewMail() async {
        let handled = triageMemory.handled ?? []
        let fresh = threads(in: .inbox).filter { !handled.contains($0.id) }
        guard !fresh.isEmpty else { return }
        await sort(fresh, announce: false)
    }

    /// For each thread: a sender you've filed before goes straight to that lane. Anything else
    /// is read by the models, which also see your past filing. Confident picks move; the rest stay.
    private func sort(_ candidates: [ThreadSummary], announce: Bool) async {
        guard sortProgress == nil, client != nil, let inboxID = selectedInboxID else { return }
        guard !lanes.isEmpty else {
            if announce { errorMessage = TriageError.noLanes.errorDescription }
            return
        }
        guard !candidates.isEmpty else {
            if announce { sortSummary = "Inbox is already empty." }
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
                } else {
                    let emails = try await emails(in: thread.id, inboxID: inboxID)
                    guard let email = emails.last(where: { $0.direction == "inbound" }) ?? emails.last else { continue }
                    let sender = EmailAddress(parsing: email.from).address
                    let precedents = triageMemory.examples(relevantTo: sender, validLanes: laneIDs, limit: 12).map { example in
                        TriagePrecedent(
                            sender: example.sender,
                            subject: example.subject,
                            laneName: example.laneID.flatMap { id in currentLanes.first { $0.id == id }?.name }
                        )
                    }
                    decision = try await engine.classify(
                        TriageCandidate(sender: email.from, subject: email.subject ?? thread.subject ?? "", body: EmailText.plain(email)),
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
            } catch {
                // Not marked as handled, so the next refresh tries again.
                failures.append("\(thread.subject ?? "A message"): \(error.localizedDescription)")
            }
        }

        guard announce else { return }
        if inboxID == selectedInboxID { history.add(counted(together("Sort Inbox", undoSteps), records: movedRecords)) }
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
        guard let client, let inboxID = selectedInboxID else { return [] }
        let found = try await client.searchThreads(inboxID: inboxID, text: text, sender: sender, startDate: startDate, endDate: endDate)
        guard inboxID == selectedInboxID else { return [] }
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
        guard let client, let inboxID = selectedInboxID else { return nil }
        do {
            try await client.updateThread(inboxID: inboxID, threadID: archived.id, folder: .inbox)
            guard inboxID == selectedInboxID else { return nil }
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
        guard let client, let inboxID = selectedInboxID else { return false }
        do {
            let id = try await client.createLabel(inboxID: inboxID, name: name, color: colorHex)
            laneSettings.order = lanes.map(\.id) + [id]
            laneSettings.descriptions[id] = description
            saveLaneSettings()
            labels = try await client.listLabels(inboxID: inboxID)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func updateLane(_ lane: Lane, name: String, colorHex: String, description: String) async -> Bool {
        guard let client, let inboxID = selectedInboxID else { return false }
        do {
            if name != lane.name || colorHex.uppercased() != lane.colorHex.uppercased() {
                try await client.updateLabel(inboxID: inboxID, labelID: lane.id, name: name, color: colorHex)
                labels = try await client.listLabels(inboxID: inboxID)
                threads = try await client.recentThreads(inboxID: inboxID)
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
        guard let client, let inboxID = selectedInboxID else { return }
        do {
            try await client.deleteLabel(inboxID: inboxID, labelID: lane.id)
            labels.removeAll { $0.id == lane.id }
            for index in threads.indices {
                threads[index].labels.removeAll { $0.id == lane.id }
            }
            laneSettings.order.removeAll { $0 == lane.id }
            laneSettings.descriptions[lane.id] = nil
            laneSettings.expiry?[lane.id] = nil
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

    private func setLaneOrder(_ order: [String]) -> UndoStep? {
        let previous = lanes.map(\.id)
        guard order != previous else { return nil }
        laneSettings.order = order
        saveLaneSettings()
        return step("Move Lane") { self.setLaneOrder(previous) }
    }

    /// Saves the lane editor's changes as one step: Undo puts back the name, color, description
    /// and clean-up rule, and returns any mail the new rule cleared out.
    func editLane(_ lane: Lane, name: String, colorHex: String, description: String, expiry: LaneExpiry?) async -> Bool {
        var ok = false
        await history.perform {
            let result = await applyLaneEdit(laneID: lane.id, name: name, colorHex: colorHex, description: description, expiry: expiry)
            ok = result.ok
            return result.step
        }
        return ok
    }

    private func applyLaneEdit(
        laneID: String, name: String, colorHex: String, description: String, expiry: LaneExpiry?
    ) async -> (ok: Bool, step: UndoStep?) {
        guard let old = lane(laneID) else { return (false, nil) }
        let oldExpiry = self.expiry(forLane: laneID)
        guard await updateLane(old, name: name, colorHex: colorHex, description: description) else { return (false, nil) }
        let cleared = await setExpiry(expiry, laneID: laneID)

        let unchanged = name == old.name && colorHex.uppercased() == old.colorHex.uppercased()
            && description == old.description && expiry == oldExpiry
        guard !unchanged else { return (true, nil) }
        return (true, step("Edit Lane") {
            // The old rule first, so a refresh meanwhile can't clear the mail out again.
            self.storeExpiry(oldExpiry, laneID: laneID)
            _ = await cleared?.reverse()
            guard let current = self.lane(laneID),
                  await self.updateLane(current, name: old.name, colorHex: old.colorHex, description: old.description)
            else { return nil }
            return self.step("Edit Lane") {
                await self.applyLaneEdit(laneID: laneID, name: name, colorHex: colorHex, description: description, expiry: expiry).step
            }
        })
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
        return try await LaneDescriber(claudeAPIKey: Keychain.read(.anthropicAPIKey))
            .describe(laneName: lane.name, current: lane.description, samples: samples, others: others)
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
