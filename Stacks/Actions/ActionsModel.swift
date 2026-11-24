import EventKit
import Foundation
import Observation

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
    /// A thread a deep link asked to show (used where there's no pop-out window, i.e. iOS).
    var requestedThread: ThreadRef?

    @ObservationIgnored private let bridge = CalendarBridge()
    @ObservationIgnored private var isScanning = false
    @ObservationIgnored private var isSyncing = false
    /// Automatic adds that failed this session (e.g. permission denied); not retried until relaunch.
    @ObservationIgnored private var autoFailed: Set<String> = []

    init() {
        autoLanes = Set(UserDefaults.standard.stringArray(forKey: Self.autoLanesKey) ?? [])
        if let data = try? Data(contentsOf: Self.fileURL),
           let saved = try? JSONDecoder().decode([String: ActionRecord].self, from: data) {
            records = saved
        }
        // The Reminders app (or another device, through iCloud) changed something: catch up.
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.syncReminders() }
        }
    }

    func record(for threadID: String) -> ActionRecord? { records[threadID] }

    // MARK: Automatic lanes

    func isAutomatic(laneID: String) -> Bool { autoLanes.contains(laneID) }

    func setAutomatic(_ on: Bool, laneID: String) {
        if on { autoLanes.insert(laneID) } else { autoLanes.remove(laneID) }
        UserDefaults.standard.set(Array(autoLanes), forKey: Self.autoLanesKey)
    }

    // MARK: Reading mail

    /// Reads recent threads that haven't been read since their last message, one at a time,
    /// pausing while sorting runs (both use the on-device model). Then applies automatic lanes.
    func scan(app: AppModel) async {
        await syncReminders()
        guard !isScanning, let active = app.selectedInboxID else { return }
        isScanning = true
        defer { isScanning = false }

        let cutoff = Date.now.addingTimeInterval(-Self.recentWindow)
        let pending = app.threads.filter { $0.receivedAt >= cutoff && needsReading($0) }
        for thread in pending {
            while app.sortProgress != nil, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
            }
            guard !Task.isCancelled, active == app.selectedInboxID else { return }
            guard let owner = app.inboxID(for: thread.id) else { continue }
            await read(thread, inboxID: owner, app: app)
        }
        await applyAutomatic(app: app)
    }

    func needsReading(_ thread: ThreadSummary) -> Bool {
        guard let record = records[thread.id] else { return true }
        return !record.isAdded && record.threadStamp < thread.receivedAt
    }

    /// Reads one thread for a dated action. Also runs when you open a thread that hasn't been read.
    func read(_ thread: ThreadSummary, inboxID: String, app: AppModel) async {
        guard !working.contains(thread.id) else { return }
        working.insert(thread.id)
        defer { working.remove(thread.id) }

        do {
            let emails = try await app.emails(in: thread.id, inboxID: inboxID)
            guard let email = emails.last(where: { $0.direction == "inbound" }) ?? emails.last else { return }
            let extractor = ActionExtractor(claudeAPIKey: Keychain.read(.anthropicAPIKey))
            let suggestion = try await extractor.extract(.init(
                sender: email.from,
                subject: email.subject ?? thread.subject ?? "",
                body: EmailText.plain(email),
                receivedAt: email.receivedAt
            ))

            var record = records[thread.id] ?? ActionRecord(threadStamp: thread.receivedAt)
            guard !record.isAdded else { return }
            record.suggestion = suggestion
            record.dismissed = false
            record.threadStamp = thread.receivedAt
            record.inboxID = inboxID
            record.subject = thread.subject
            record.sender = app.senderName(of: thread)
            records[thread.id] = record
            save()
        } catch {
            // Left unread, so the next pass tries again.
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
        records[threadID] = record
        save()
    }

    // MARK: The To-Dos tab

    /// The cards for one stack of the To-Dos tab. Open ones are soonest first; completed ones
    /// are most recently finished first, capped so years of history don't pile up.
    func items(in stage: ActionStage, inboxID: String?) -> [ActionItem] {
        let found = records.compactMap { threadID, record -> ActionItem? in
            guard record.stage == stage, let suggestion = record.suggestion else { return nil }
            // `inboxID == nil` (unified mode) shows items from all inboxes; legacy records with no inbox show everywhere.
            guard inboxID == nil || record.inboxID == nil || record.inboxID == inboxID else { return nil }
            return ActionItem(id: threadID, record: record, suggestion: suggestion)
        }
        if stage == .completed {
            let finished: (ActionItem) -> Date = { $0.record.completedAt ?? $0.suggestion.start }
            return Array(found.sorted { (finished($0), $0.id) > (finished($1), $1.id) }.prefix(60))
        }
        return found.sorted { ($0.suggestion.start, $0.id) < ($1.suggestion.start, $1.id) }
    }

    /// Brings each to-do in line with the Reminders app: done there is done here, un-done
    /// there is open again here, deleted there drops out of the tab. Does nothing (and never
    /// prompts) if Stacks has no reminders or no access to Reminders.
    func syncReminders() async {
        guard !isSyncing, records.values.contains(where: { $0.reminderID != nil }) else { return }
        isSyncing = true
        defer { isSyncing = false }
        guard let states = await CalendarBridge.reminderStates() else { return }

        let byID = Dictionary(states.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let byThread = Dictionary(states.compactMap { state in state.threadID.map { ($0, state) } }, uniquingKeysWith: { first, _ in first })

        var changed = false
        for (threadID, old) in records {
            guard let reminderID = old.reminderID else { continue }
            var record = old
            if let state = byID[reminderID] ?? byThread[threadID] {
                record.reminderID = state.id
                record.reminderGone = nil
                record.completedAt = state.isCompleted ? (state.completedAt ?? old.completedAt ?? .now) : nil
            } else {
                record.reminderGone = true
            }
            if record != old {
                records[threadID] = record
                changed = true
            }
        }
        if changed { save() }
    }

    /// Ticks a to-do off (or back on) from Stacks, in the Reminders app too.
    func setCompleted(_ done: Bool, threadID: String) {
        guard var record = records[threadID], let reminderID = record.reminderID else { return }
        do {
            try bridge.setReminder(id: reminderID, completed: done)
            record.completedAt = done ? .now : nil
            records[threadID] = record
            save()
        } catch {
            errorMessage = error.localizedDescription
            Task { await syncReminders() }
        }
    }

    // MARK: Storage

    nonisolated private static var fileURL: URL {
        URL.applicationSupportDirectory.appending(path: "Stacks/actions.json")
    }

    private func save() {
        if records.count > Self.maxRecords {
            let oldest = records.sorted { $0.value.threadStamp < $1.value.threadStamp }.prefix(records.count - Self.maxRecords)
            for (id, _) in oldest { records[id] = nil }
        }
        let snapshot = records
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: Self.fileURL, options: .atomic)
        }
    }
}
