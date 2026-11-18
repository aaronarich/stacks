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
    /// Threads the sorter filed a moment ago; their cards sparkle as they land.
    private(set) var justSorted: Set<String> = []

    /// Set to a thread ID to make its reader open the note composer (from ⌘K).
    var noteRequest: String?
    /// A thread whose reader should open its reminder editor (the phone's floating action bar asks).
    var reminderRequest: String?

    /// Your merges and notes for the open inbox.
    private(set) var annotations = Annotations()

    /// Threads opened from search that aren't on the board, so the reader can show and act on them.
    private(set) var offBoard: [String: ThreadSummary] = [:]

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
        decisions = [:]
        offBoard = [:]
        annotations = inboxID.map(AnnotationStore.load(inboxID:)) ?? Annotations()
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

    // MARK: Merged threads

    /// Every thread merged with this one, itself included.
    func members(of threadID: String) -> [String] {
        annotations.group(containing: threadID)?.threadIDs ?? [threadID]
    }

    func mergeCount(for threadID: String) -> Int { members(of: threadID).count }

    /// Merges the threads (and anything already merged with them) into one conversation, and
    /// brings them all into the lane of the most recent one so the group has a single home.
    func merge(threadIDs: [String]) async {
        var ids: [String] = []
        for id in threadIDs.flatMap(members(of:)) where !ids.contains(id) { ids.append(id) }
        guard ids.count >= 2 else { return }

        annotations.merges.removeAll { group in group.threadIDs.contains(where: ids.contains) }
        annotations.merges.append(MergeGroup(id: UUID().uuidString, threadIDs: ids))
        annotations.mergesModifiedAt = .now
        saveAnnotations()

        guard let newest = threads.first(where: { ids.contains($0.id) }) else { return }
        let home = column(of: newest)
        for id in ids where id != newest.id {
            await moveOne(threadID: id, to: home, byUser: false)
        }
    }

    func unmerge(threadID: String) {
        guard let group = annotations.group(containing: threadID) else { return }
        annotations.merges.removeAll { $0.id == group.id }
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
        guard !text.isEmpty || !attachments.isEmpty else { return }

        annotations.notes.append(ThreadNote(
            id: UUID().uuidString, threadID: threadID, text: text, attachments: attachments, createdAt: .now, modifiedAt: .now
        ))
        saveAnnotations()
    }

    func deleteNote(_ note: ThreadNote) {
        annotations.notes.removeAll { $0.id == note.id }
        annotations.deletedNotes[note.id] = .now
        saveAnnotations()
        Task.detached(priority: .utility) {
            note.attachments.forEach(NoteFiles.delete)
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
        LocalStore.removeAll()
    }

    func selectInbox(_ id: String?) {
        guard id != selectedInboxID else { return }
        selectedInboxID = id
        UserDefaults.standard.set(id, forKey: Self.selectedInboxKey)
        laneSettings = id.map(LaneSettingsStore.load(inboxID:)) ?? LaneSettings()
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
    }

    /// A thread's messages. Served from disk while the thread is unchanged since they were saved;
    /// if Resend can't be reached, an older saved copy is better than nothing.
    /// For a merged group, that's every member's messages in date order.
    func emails(in threadID: String, inboxID: String? = nil) async throws -> [ThreadEmail] {
        let others = (inboxID ?? selectedInboxID) == selectedInboxID ? members(of: threadID).filter { $0 != threadID } : []
        var all = try await emailsOfOne(threadID, inboxID: inboxID)
        guard !others.isEmpty else { return all }
        for id in others {
            // A member that can't be loaded (deleted, say) shouldn't hide the rest.
            all += (try? await emailsOfOne(id, inboxID: inboxID)) ?? []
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

    private func emailsOfOne(_ threadID: String, inboxID: String?) async throws -> [ThreadEmail] {
        guard let client, let inboxID = inboxID ?? selectedInboxID else { return [] }
        let key = "\(inboxID)/\(threadID)"
        let summary = inboxID == selectedInboxID ? thread(threadID) : nil
        if let held = emailMemory[key], let summary, held.matches(summary) { return held.emails }
        // Decoding a saved thread can take a moment for long HTML; keep it off the main thread.
        let cached = await Task.detached(priority: .userInitiated) {
            LocalStore.loadThreadEmails(inboxID: inboxID, threadID: threadID)
        }.value
        if let cached, let summary, cached.matches(summary) {
            emailMemory[key] = cached
            learnSenderNames(from: cached.emails, inboxID: inboxID)
            return cached.emails
        }

        do {
            let emails = try await client.threadEmails(inboxID: inboxID, threadID: threadID)
            learnSenderNames(from: emails, inboxID: inboxID)
            if let summary {
                let entry = CachedThreadEmails(emailCount: summary.emailCount, receivedAt: summary.receivedAt, emails: emails)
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

    /// Moves a thread to a column by swapping its lane label. Non-lane labels are kept.
    /// Moves you make yourself (`byUser`) are remembered and steer future sorting.
    /// A merged group moves together.
    func move(threadID: String, to column: Column, byUser: Bool = true) async {
        await moveOne(threadID: threadID, to: column, byUser: byUser)
        for id in members(of: threadID) where id != threadID {
            await moveOne(threadID: id, to: column, byUser: false)
        }
    }

    private func moveOne(threadID: String, to column: Column, byUser: Bool) async {
        guard let client, let inboxID = selectedInboxID, let original = thread(threadID) else { return }

        let laneIDs = Set(lanes.map(\.id))
        var newLabels = original.labels.filter { !laneIDs.contains($0.id) }
        if case .lane(let labelID) = column, let label = labels.first(where: { $0.id == labelID }) {
            newLabels.append(label.asThreadLabel)
        }
        guard Set(newLabels.map(\.id)) != Set(original.labels.map(\.id)) else { return }

        updateThread(threadID) { $0.labels = newLabels }
        do {
            let confirmed = try await client.setThreadLabels(inboxID: inboxID, threadID: threadID, labelIDs: newLabels.map(\.id))
            updateThread(threadID) { $0.labels = confirmed }
            saveBoard()
            if byUser, inboxID == selectedInboxID {
                var laneID: String?
                if case .lane(let id) = column { laneID = id }
                if let sender = original.sender?.address, !sender.isEmpty {
                    triageMemory.record(sender: sender, subject: original.subject ?? "", laneID: laneID)
                }
                triageMemory.handled?.insert(threadID)
                saveTriageMemory()
            }
        } catch {
            updateThread(threadID) { $0.labels = original.labels }
            errorMessage = "Couldn't move that thread. \(error.localizedDescription)"
        }
    }

    func setRead(_ read: Bool, threadID: String) async {
        for id in members(of: threadID) { await setReadOne(read, threadID: id) }
    }

    private func setReadOne(_ read: Bool, threadID: String) async {
        guard let client, let inboxID = selectedInboxID, let original = thread(threadID), original.read != read else { return }
        updateThread(threadID) { $0.read = read }
        do {
            try await client.updateThread(inboxID: inboxID, threadID: threadID, read: read)
            saveBoard()
        } catch {
            updateThread(threadID) { $0.read = original.read }
            errorMessage = error.localizedDescription
        }
    }

    /// Archiving takes a thread off the board (it stays in Resend's archive folder).
    func archive(threadID: String) async {
        for id in members(of: threadID) { await takeOffBoard(threadID: id, to: .archive) }
    }

    /// Moves a thread to Resend's trash, which deletes it for good after 30 days. Until then it
    /// can be restored from Resend.
    func trash(threadID: String) async {
        for id in members(of: threadID) { await takeOffBoard(threadID: id, to: .trash) }
    }

    // MARK: Bulk actions

    // Each one is the single-thread action run over a selection, so merged groups, optimistic
    // updates, rollback and sorting memory all behave exactly as they do one card at a time.

    func move(threadIDs: [String], to column: Column) async {
        await forEach(threadIDs) { await self.move(threadID: $0, to: column) }
    }

    func setRead(_ read: Bool, threadIDs: [String]) async {
        await forEach(threadIDs) { await self.setRead(read, threadID: $0) }
    }

    func archive(threadIDs: [String]) async {
        await forEach(threadIDs) { await self.archive(threadID: $0) }
    }

    func trash(threadIDs: [String]) async {
        await forEach(threadIDs) { await self.trash(threadID: $0) }
    }

    func markSpam(threadIDs: [String]) async {
        await forEach(threadIDs) { await self.markSpam(threadID: $0) }
    }

    /// A few at a time: cards leave in a quick wave instead of one by one, and Resend's
    /// 10 requests a second limit (the client backs off if it's hit) is never tested.
    private func forEach(_ ids: [String], _ work: @escaping @MainActor (String) async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            var remaining = ids.makeIterator()
            for _ in 0..<4 {
                guard let id = remaining.next() else { break }
                group.addTask { await work(id) }
            }
            while await group.next() != nil {
                if let id = remaining.next() { group.addTask { await work(id) } }
            }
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
        if byUser, let sender = thread(threadID)?.sender?.address, sender.lowercased() != selectedInbox?.emailAddress.lowercased() {
            triageMemory.recordSpam(true, sender: sender)
            saveTriageMemory()
        }
        for id in members(of: threadID) { await takeOffBoard(threadID: id, to: .spam) }
    }

    /// Loads (or reloads) Archive, Spam or Trash for browsing.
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

    private func takeOffBoard(threadID: String, to folder: Folder) async {
        guard let client, let inboxID = selectedInboxID, var moving = thread(threadID), moving.folder != folder else { return }
        // Wherever it is now (the board, a folder being browsed, or just open from search), it
        // leaves at once and shows up in the folder it's going to, if that one is loaded.
        let boardIndex = threads.firstIndex { $0.id == threadID }
        let before = (folderThreads, offBoard[threadID])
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
            guard boardIndex != nil else { return }
            saveBoard()
        } catch {
            if let boardIndex { threads.insert(removed, at: min(boardIndex, threads.count)) }
            (folderThreads, offBoard[threadID]) = before
            errorMessage = error.localizedDescription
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
        }

        var movedByLane: [String: Int] = [:]
        var leftInInbox = 0
        /// Why each message that stayed put did, and who decided, for the summary.
        var leftNotes: [String] = []
        var claudeErrors: [String] = []
        var movedToSpam = 0
        var needsModel = 0
        var failures: [String] = []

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

                if decision.shouldMarkSpam {
                    await markSpam(threadID: thread.id, byUser: false)
                    movedToSpam += 1
                } else if decision.shouldMove, let laneID = decision.laneID {
                    await move(threadID: thread.id, to: .lane(laneID), byUser: false)
                    celebrate(thread.id)
                    movedByLane[decision.laneName ?? "a lane", default: 0] += 1
                } else {
                    leftInInbox += 1
                    let subject = thread.subject?.isEmpty == false ? thread.subject! : "(no subject)"
                    let why = decision.reason.isEmpty ? "no reason given" : decision.reason
                    leftNotes.append("• \(subject.prefix(40)): \(why) (\(decision.source.rawValue))")
                }
                if let problem = decision.claudeError { claudeErrors.append(problem) }
            } catch {
                // Not marked as handled, so the next refresh tries again.
                failures.append("\(thread.subject ?? "A message"): \(error.localizedDescription)")
            }
        }

        guard announce else { return }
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
        guard let client, let inboxID = selectedInboxID else { return }
        do {
            try await client.updateThread(inboxID: inboxID, threadID: archived.id, folder: .inbox)
            guard inboxID == selectedInboxID else { return }
            var thread = self.thread(archived.id) ?? archived
            if thread.folder == .spam, let sender = thread.sender?.address {
                triageMemory.recordSpam(false, sender: sender)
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
        } catch {
            errorMessage = "Couldn't move that thread back. \(error.localizedDescription)"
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
        laneSettings.order = order
        saveLaneSettings()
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
    func setExpiry(_ expiry: LaneExpiry?, laneID: String) async {
        guard laneSettings.expiry?[laneID] != expiry else { return }
        var all = laneSettings.expiry ?? [:]
        all[laneID] = expiry
        laneSettings.expiry = all
        saveLaneSettings()
        await expireOldMail()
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
    func expireOldMail() async {
        guard let rules = laneSettings.expiry, !rules.isEmpty else { return }
        let laneIDs = Set(lanes.map(\.id))
        let old = rules.filter { laneIDs.contains($0.key) }.flatMap { expiring(inLane: $0.key, rule: $0.value).map(\.id) }
        guard !old.isEmpty else { return }
        await trash(threadIDs: old)
    }

    private func saveLaneSettings() {
        guard let selectedInboxID else { return }
        laneSettings.modifiedAt = .now
        LaneSettingsStore.save(laneSettings, inboxID: selectedInboxID)
        CloudStore.setLaneSettings(laneSettings, inboxID: selectedInboxID)
    }
}
