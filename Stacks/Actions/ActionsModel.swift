import EventKit
import Foundation
import Observation
#if os(macOS)
import AppKit
#endif

/// Due dates and events found in mail, and what's been added to Reminders or Calendar.
///
/// Recent threads are read in the background after each refresh (cheap pre-check first, then the
/// on-device model, then Claude if needed). Suggestions show on cards as a one-click chip; lanes
/// set to automatic add them without asking.
@Observable
final class ActionsModel {
    private static let autoLanesKey = "autoActionLanes"
    private static let recentWindow: TimeInterval = 14 * 86_400
    private static let maxRecords = 3_000

    private(set) var records: [String: ActionRecord] = [:]
    /// Threads currently being read or added.
    private(set) var working: Set<String> = []
    private(set) var autoLanes: Set<String>
    var errorMessage: String?
    /// A thread a deep link or notification asked to show (used where there's no pop-out window, i.e. iOS).
    var requestedThread: ThreadRef?
    @ObservationIgnored private var lastDeepLinkAt: Date = .distantPast

    var handledDeepLinkRecently: Bool {
        Date.now.timeIntervalSince(lastDeepLinkAt) < 3.0
    }

    func requestThread(_ ref: ThreadRef) {
        lastDeepLinkAt = .now
        requestedThread = ref
    }

    @ObservationIgnored private let bridge = CalendarBridge()
    @ObservationIgnored private var isScanning = false
    @ObservationIgnored private var isSyncing = false
    @ObservationIgnored private var lastSyncedAt: Date?
    @ObservationIgnored private var eventStoreSyncTask: Task<Void, Never>?
    /// Threads that failed extraction for their current `receivedAt` this session; not retried on
    /// every background scan (opening the email still allows an explicit attempt).
    @ObservationIgnored private var failedReads: [String: Date] = [:]
    /// Automatic adds that failed this session (e.g. permission denied); not retried until relaunch.
    @ObservationIgnored private var autoFailed: Set<String> = []

    init() {
        autoLanes = Set(UserDefaults.standard.stringArray(forKey: Self.autoLanesKey) ?? [])
        if let data = try? Data(contentsOf: Self.fileURL),
           let saved = try? JSONDecoder().decode([String: ActionRecord].self, from: data) {
            records = saved
        }
        mergeFromCloud()
        // The Reminders/Calendar app (or another device, through iCloud) changed something: catch up
        // after a short debounce so bursts of EventKit notifications collapse into one sync.
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleEventStoreSync()
            }
        }
        #if os(macOS)
        // On macOS, `scenePhase` stays `.active` when switching to Reminders or Calendar on the same
        // desktop, so sync whenever Stacks comes back to the front.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.syncReminders() }
        }
        #endif
    }

    private func scheduleEventStoreSync() {
        eventStoreSyncTask?.cancel()
        eventStoreSyncTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            await self.syncReminders(force: true)
        }
    }

    /// Cancels deferred sync work when the app moves to the background.
    func pauseBackgroundWork() {
        eventStoreSyncTask?.cancel()
        eventStoreSyncTask = nil
    }

    func record(for threadID: String) -> ActionRecord? { records[threadID] }

    // MARK: Automatic lanes

    func isAutomatic(laneID: String) -> Bool { autoLanes.contains(laneID) }

    func setAutomatic(_ on: Bool, laneID: String) {
        if on { autoLanes.insert(laneID) } else { autoLanes.remove(laneID) }
        UserDefaults.standard.set(Array(autoLanes), forKey: Self.autoLanesKey)
    }

    // MARK: Reading mail

    struct ReadOutcome: Sendable {
        let savedRecord: Bool
        let usedModel: Bool
    }

    /// Reads recent threads that haven't been read since their last message, one at a time,
    /// pausing while sorting runs (both use the on-device model). Steps back in Low Power Mode
    /// or when the device is warm, and caps per-pass work on iOS so a backlog doesn't burn
    /// battery in one burst.
    func scan(app: AppModel) async {
        await syncReminders()
        guard !isScanning, !Task.isCancelled, let active = app.selectedInboxID else { return }
        isScanning = true
        defer { isScanning = false }

        if !PowerState.shared.shouldConservePower {
            let cutoff = Date.now.addingTimeInterval(-Self.recentWindow)
            let pending = app.threads.filter { thread in
                thread.receivedAt >= cutoff
                    && needsReading(thread)
                    && failedReads[thread.id] != thread.receivedAt
            }

            #if os(iOS)
            let maxThreadsPerPass = 20
            let maxModelRunsPerPass = 8
            #else
            let maxThreadsPerPass = Int.max
            let maxModelRunsPerPass = Int.max
            #endif

            var threadsChecked = 0
            var modelRuns = 0
            var unsavedChanges = 0
            defer {
                if unsavedChanges > 0 { save() }
            }

            for thread in pending {
                guard threadsChecked < maxThreadsPerPass, modelRuns < maxModelRunsPerPass else { break }
                while app.sortProgress != nil, !Task.isCancelled, !PowerState.shared.shouldConservePower {
                    try? await Task.sleep(for: .seconds(1))
                }
                guard !Task.isCancelled, !PowerState.shared.shouldConservePower, active == app.selectedInboxID else { return }
                guard let owner = app.inboxID(for: thread.id) else { continue }
                let outcome = await read(thread, inboxID: owner, app: app, saveImmediately: false)
                threadsChecked += 1
                if outcome.usedModel { modelRuns += 1 }
                if outcome.savedRecord {
                    unsavedChanges += 1
                    if unsavedChanges >= 8 {
                        save()
                        unsavedChanges = 0
                    }
                }
            }
        }
        guard !Task.isCancelled, active == app.selectedInboxID else { return }
        await applyAutomatic(app: app)
        pruneStaleSuggestions(app: app)
    }

    func needsReading(_ thread: ThreadSummary) -> Bool {
        guard let record = records[thread.id] else { return true }
        return !record.isAdded && record.threadStamp < thread.receivedAt
    }

    /// Reads one thread for a dated action. Also runs when you open a thread that hasn't been read.
    @discardableResult
    func read(
        _ thread: ThreadSummary,
        inboxID: String,
        app: AppModel,
        saveImmediately: Bool = true
    ) async -> ReadOutcome {
        guard !working.contains(thread.id) else { return ReadOutcome(savedRecord: false, usedModel: false) }
        working.insert(thread.id)
        defer { working.remove(thread.id) }

        do {
            let emails = try await app.emails(in: thread.id, inboxID: inboxID, requestPriority: .background)
            guard !Task.isCancelled else { return ReadOutcome(savedRecord: false, usedModel: false) }
            guard let email = emails.last(where: { $0.direction == "inbound" }) ?? emails.last else {
                return ReadOutcome(savedRecord: false, usedModel: false)
            }
            let extractor = ActionExtractor(claudeAPIKey: Keychain.read(.anthropicAPIKey))
            let result = try await extractor.extractResult(.init(
                sender: email.from,
                subject: email.subject ?? thread.subject ?? "",
                text: email.text,
                html: email.html,
                receivedAt: email.receivedAt
            ))

            failedReads.removeValue(forKey: thread.id)
            var record = records[thread.id] ?? ActionRecord(threadStamp: thread.receivedAt)
            guard !record.isAdded else { return ReadOutcome(savedRecord: false, usedModel: result.usedModel) }
            record.suggestion = result.suggestion
            record.dismissed = false
            record.threadStamp = thread.receivedAt
            record.inboxID = inboxID
            record.subject = thread.subject
            record.sender = app.senderName(of: thread)
            if result.suggestion != nil { record.updatedAt = .now }
            records[thread.id] = record
            if saveImmediately { save() }
            return ReadOutcome(savedRecord: true, usedModel: result.usedModel)
        } catch is CancellationError {
            return ReadOutcome(savedRecord: false, usedModel: false)
        } catch {
            // Remember the failure for this timestamp so background scans don't loop on it every refresh.
            failedReads[thread.id] = thread.receivedAt
            return ReadOutcome(savedRecord: false, usedModel: true)
        }
    }

    // MARK: Adding to Reminders / Calendar

    /// Adds the thread's suggestion (or an edited one) to Reminders or Calendar, with a link back.
    func add(threadID: String, inboxID: String, app: AppModel, suggestion edited: ActionSuggestion? = nil, automatic: Bool = false) async {
        let thread = app.thread(threadID)
        var record = records[threadID] ?? ActionRecord(threadStamp: thread?.receivedAt ?? .now)
        guard let suggestion = edited ?? record.suggestion, !record.isAdded, !working.contains(threadID) else { return }

        working.insert(threadID)
        defer { working.remove(threadID) }

        let link = DeepLink.url(inboxID: inboxID, threadID: threadID)
        var notes: [String] = []
        if let sender = thread?.sender?.displayName { notes.append("From: \(sender)") }
        if let subject = thread?.subject, !subject.isEmpty { notes.append("Email: \(subject)") }
        if let amount = suggestion.amount { notes.append("Amount: \(amount)") }
        notes.append("Open in Stacks: \(link.absoluteString)")

        do {
            if suggestion.kind.goesToCalendar {
                record.eventID = try await bridge.addEvent(suggestion, notes: notes.joined(separator: "\n"), link: link)
            } else {
                record.reminderID = try await bridge.addReminder(suggestion, notes: notes.joined(separator: "\n"), link: link)
            }
            record.suggestion = suggestion
            record.addedAt = .now
            record.dismissed = false
            record.completedAt = nil
            record.reminderGone = nil
            record.inboxID = inboxID
            record.updatedAt = .now
            if let thread {
                record.subject = thread.subject
                record.sender = app.senderName(of: thread)
            }
            records[threadID] = record
            save()
        } catch {
            if automatic {
                autoFailed.insert(threadID)
                if errorMessage == nil { errorMessage = "Couldn't add automatically. \(error.localizedDescription)" }
            } else {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Adds pending suggestions for threads sitting in automatic lanes.
    func applyAutomatic(app: AppModel) async {
        guard !autoLanes.isEmpty else { return }
        for thread in app.threads {
            guard let owner = app.inboxID(for: thread.id),
                  let record = records[thread.id], record.isPending, !autoFailed.contains(thread.id),
                  case .lane(let laneID) = app.column(of: thread), autoLanes.contains(laneID) else { continue }
            await add(threadID: thread.id, inboxID: owner, app: app, automatic: true)
        }
    }

    func dismiss(threadID: String) {
        guard var record = records[threadID] else { return }
        record.dismissed = true
        record.updatedAt = .now
        records[threadID] = record
        save()
    }

    /// Removes a single completed item from the Completed stack without altering Reminders or Calendar.
    func clearCompleted(threadID: String) {
        guard var record = records[threadID], record.stage == .completed else { return }
        let now = Date.now
        record.clearedAt = now
        record.updatedAt = now
        records[threadID] = record
        save()
    }

    /// Clears every item currently in the Completed stack (for `inboxID`, or across all inboxes when `nil`).
    func clearAllCompleted(inboxID: String?) {
        var changed = false
        let now = Date.now
        for (threadID, old) in records {
            guard old.stage == .completed else { continue }
            guard inboxID == nil || old.inboxID == nil || old.inboxID == inboxID else { continue }
            var updated = old
            updated.clearedAt = now
            updated.updatedAt = now
            records[threadID] = updated
            changed = true
        }
        if changed { save() }
    }

    /// Drops any unadded suggested to-do whose email was deleted (trashed). Already-added
    /// reminders and calendar events stay in To-Dos / Events / Completed.
    func removeSuggested(for threadIDs: [String]) {
        var changed = false
        for id in threadIDs {
            if let record = records[id], record.isPending {
                records[id] = nil
                changed = true
            }
        }
        if changed { save() }
    }

    /// Removes pending suggested to-dos whose suggested date has already passed, or whose source
    /// email is no longer on the board (e.g. deleted locally or on another device).
    func pruneStaleSuggestions(app: AppModel) {
        let boardLoaded = app.lastRefreshed != nil || !app.threads.isEmpty
        let liveIDs = boardLoaded ? Set(app.threads.map(\.id)) : nil
        let trashedIDs = Set((app.folderThreads[.trash] ?? []).map(\.id))
        let activeInbox = app.isUnified ? nil : app.selectedInboxID

        var changed = false
        for (threadID, record) in records {
            guard record.isPending, let suggestion = record.suggestion else { continue }
            if suggestion.isPast || trashedIDs.contains(threadID) {
                records[threadID] = nil
                changed = true
                continue
            }
            if let liveIDs,
               (activeInbox == nil || record.inboxID == nil || record.inboxID == activeInbox),
               !liveIDs.contains(threadID) {
                records[threadID] = nil
                changed = true
            }
        }
        if changed { save() }
    }

    // MARK: The To-Dos tab

    /// The cards for one stack of the To-Dos tab. Open ones are soonest first; completed ones
    /// are most recently finished first, capped so years of history don't pile up.
    func items(in stage: ActionStage, inboxID: String?, liveThreadIDs: Set<String>? = nil) -> [ActionItem] {
        let found = records.compactMap { threadID, record -> ActionItem? in
            guard record.stage == stage, let suggestion = record.suggestion else { return nil }
            // `inboxID == nil` (unified mode) shows items from all inboxes; legacy records with no inbox show everywhere.
            guard inboxID == nil || record.inboxID == nil || record.inboxID == inboxID else { return nil }
            if stage == .suggested, let liveThreadIDs, !liveThreadIDs.contains(threadID) { return nil }
            return ActionItem(id: threadID, record: record, suggestion: suggestion)
        }
        if stage == .completed {
            let finished: (ActionItem) -> Date = { $0.record.completedAt ?? $0.suggestion.start }
            return Array(found.sorted { (finished($0), $0.id) > (finished($1), $1.id) }.prefix(60))
        }
        return found.sorted { ($0.suggestion.start, $0.id) < ($1.suggestion.start, $1.id) }
    }

    /// Brings every tracked reminder and calendar event in line with Apple Reminders and Apple
    /// Calendar: done in Reminders marks done here, rescheduled titles/dates update here, and
    /// items deleted in Reminders or Calendar drop out of the tab. Never prompts for permissions.
    func syncReminders(force: Bool = false) async {
        if !force, let lastSyncedAt, Date.now.timeIntervalSince(lastSyncedAt) < 15 { return }
        let hasReminders = records.values.contains { $0.reminderID != nil && (force || $0.reminderGone != true) }
        let activeEventIDs = records.values.compactMap { $0.eventGone == true ? nil : $0.eventID }
        let hasGoneEvents = records.values.contains { $0.eventID != nil && $0.eventGone == true }
        let shouldSyncEvents = !activeEventIDs.isEmpty || (force && hasGoneEvents)
        guard !isSyncing, hasReminders || shouldSyncEvents else { return }
        isSyncing = true
        defer {
            isSyncing = false
            lastSyncedAt = .now
        }

        var changed = false

        if hasReminders, let states = await CalendarBridge.reminderStates(refreshSources: force) {
            let byID = Dictionary(states.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let byThread = Dictionary(states.compactMap { state in state.threadID.map { ($0, state) } }, uniquingKeysWith: { first, _ in first })

            for (threadID, old) in records {
                guard let reminderID = old.reminderID else { continue }
                var record = old
                if let state = byID[reminderID] ?? byThread[threadID] {
                    record.reminderID = state.id
                    record.reminderGone = nil
                    record.completedAt = state.isCompleted ? (state.completedAt ?? old.completedAt ?? .now) : nil
                    if !state.isCompleted { record.clearedAt = nil }
                    if let title = state.title, !title.isEmpty { record.suggestion?.title = title }
                    if let due = state.dueDate { record.suggestion?.start = due }
                } else if old.addedAt.map({ Date.now.timeIntervalSince($0) > 120 }) ?? true {
                    // Wait briefly before marking a brand-new item gone so EventKit sync lag after
                    // an iCloud KV update doesn't hide it on the other device.
                    record.reminderGone = true
                }
                if record != old {
                    record.updatedAt = .now
                    records[threadID] = record
                    changed = true
                }
            }
        }

        if shouldSyncEvents, let events = await CalendarBridge.eventStates(
            trackedIDs: activeEventIDs,
            allowFullScan: force && hasGoneEvents,
            refreshSources: force
        ) {
            let byID = Dictionary(events.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let byCalendarItem = Dictionary(events.map { ($0.calendarItemID, $0) }, uniquingKeysWith: { first, _ in first })
            let byThread = Dictionary(events.compactMap { event in event.threadID.map { ($0, event) } }, uniquingKeysWith: { first, _ in first })

            for (threadID, old) in records {
                guard let eventID = old.eventID else { continue }
                var record = old
                if let state = byID[eventID] ?? byCalendarItem[eventID] ?? byThread[threadID] {
                    record.eventID = state.id
                    record.eventGone = nil
                    if let title = state.title, !title.isEmpty { record.suggestion?.title = title }
                    record.suggestion?.start = state.startDate
                    record.suggestion?.end = state.endDate
                    record.suggestion?.hasTime = !state.isAllDay
                    if let location = state.location, !location.isEmpty { record.suggestion?.location = location }
                } else if old.addedAt.map({ Date.now.timeIntervalSince($0) > 120 }) ?? true {
                    record.eventGone = true
                }
                if record != old {
                    record.updatedAt = .now
                    records[threadID] = record
                    changed = true
                }
            }
        }

        if changed { save() }
    }

    /// Ticks a to-do off (or back on) from Stacks, in the Reminders app too.
    func setCompleted(_ done: Bool, threadID: String) {
        guard var record = records[threadID], let reminderID = record.reminderID else { return }
        do {
            try bridge.setReminder(id: reminderID, completed: done)
            let now = Date.now
            record.completedAt = done ? now : nil
            if !done { record.clearedAt = nil }
            record.updatedAt = now
            records[threadID] = record
            save()
        } catch {
            errorMessage = error.localizedDescription
            Task { await syncReminders(force: true) }
        }
    }

    // MARK: iCloud Sync

    /// Merges To-Do records from iCloud key-value storage into this device's copy, then pushes
    /// back any newer local changes so the Mac and iPhone stay in sync.
    func mergeFromCloud() {
        let remote = CloudStore.actionRecords()
        guard let remote else {
            let syncable = syncableRecords()
            if !syncable.isEmpty {
                CloudStore.setActionRecords(syncable)
            }
            return
        }

        var didChangeLocal = false
        var shouldSyncEventKit = false
        for (threadID, remoteRecord) in remote {
            if let localRecord = records[threadID] {
                let merged = localRecord.merged(with: remoteRecord)
                if merged != localRecord {
                    if merged.reminderID != localRecord.reminderID || merged.eventID != localRecord.eventID {
                        shouldSyncEventKit = true
                    }
                    records[threadID] = merged
                    didChangeLocal = true
                }
            } else {
                if remoteRecord.reminderID != nil || remoteRecord.eventID != nil {
                    shouldSyncEventKit = true
                }
                records[threadID] = remoteRecord
                didChangeLocal = true
            }
        }

        if didChangeLocal {
            saveLocal()
        }
        let syncable = syncableRecords()
        if syncable != remote {
            CloudStore.setActionRecords(syncable)
        }
        if shouldSyncEventKit {
            Task { await syncReminders(force: true) }
        }
    }

    private func syncableRecords() -> [String: ActionRecord] {
        records.filter { $0.value.isWorthSyncing }
    }

    // MARK: Storage

    nonisolated private static let writer = DispatchQueue(label: "stacks.actions.writer", qos: .utility)

    nonisolated private static var fileURL: URL {
        URL.applicationSupportDirectory.appending(path: "Stacks/actions.json")
    }

    private func save() {
        saveLocal()
        CloudStore.setActionRecords(syncableRecords())
    }

    private func saveLocal() {
        if records.count > Self.maxRecords {
            let oldest = records.sorted { $0.value.threadStamp < $1.value.threadStamp }.prefix(records.count - Self.maxRecords)
            for (id, _) in oldest { records[id] = nil }
        }
        let snapshot = records
        Self.writer.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: Self.fileURL, options: .atomic)
        }
    }
}
