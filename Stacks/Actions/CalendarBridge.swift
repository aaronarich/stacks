import EventKit
import Foundation

/// Writes to the Reminders and Calendar apps through EventKit. Everything syncs to your other
/// devices through iCloud, with Apple's own notifications.
final class CalendarBridge {
    enum BridgeError: LocalizedError {
        case remindersDenied, calendarDenied, noCalendar, reminderMissing

        var errorDescription: String? {
            switch self {
            case .remindersDenied: "Stacks doesn't have access to Reminders. Allow it in System Settings → Privacy & Security → Reminders."
            case .calendarDenied: "Stacks can't add to Calendar. Allow it in System Settings → Privacy & Security → Calendars."
            case .noCalendar: "There's no default calendar to add events to."
            case .reminderMissing: "That reminder isn't in the Reminders app any more."
            }
        }
    }

    static let listName = "Stacks"
    private let store = EKEventStore()

    /// Adds a reminder in the "Stacks" list. Payments get a heads-up two days early as well.
    func addReminder(_ suggestion: ActionSuggestion, notes: String, link: URL) async throws -> String {
        guard try await store.requestFullAccessToReminders() else { throw BridgeError.remindersDenied }

        let reminder = EKReminder(eventStore: store)
        reminder.calendar = try stacksList()
        reminder.title = suggestion.title
        reminder.notes = notes
        reminder.url = link

        var fields: Set<Calendar.Component> = [.year, .month, .day]
        if suggestion.hasTime { fields.formUnion([.hour, .minute]) }
        reminder.dueDateComponents = Calendar.current.dateComponents(fields, from: suggestion.start)

        let calendar = Calendar.current
        let onTheDay = suggestion.hasTime
            ? suggestion.start
            : calendar.date(bySettingHour: 9, minute: 0, second: 0, of: suggestion.start) ?? suggestion.start
        reminder.addAlarm(EKAlarm(absoluteDate: onTheDay))
        if suggestion.kind == .payment, let early = calendar.date(byAdding: .day, value: -2, to: onTheDay), early > .now {
            reminder.addAlarm(EKAlarm(absoluteDate: early))
        }

        try store.save(reminder, commit: true)
        return reminder.calendarItemIdentifier
    }

    /// Adds an event to your default calendar. Requests full access so Stacks can also sync edits
    /// or deletions made in Apple Calendar, falling back to write-only if needed.
    func addEvent(_ suggestion: ActionSuggestion, notes: String, link: URL) async throws -> String {
        let granted: Bool
        if EKEventStore.authorizationStatus(for: .event) == .fullAccess {
            granted = true
        } else if (try? await store.requestFullAccessToEvents()) == true {
            granted = true
        } else {
            granted = try await store.requestWriteOnlyAccessToEvents()
        }
        guard granted else { throw BridgeError.calendarDenied }
        guard let calendar = store.defaultCalendarForNewEvents else { throw BridgeError.noCalendar }

        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = suggestion.title
        event.notes = notes
        event.url = link
        event.location = suggestion.location
        if suggestion.hasTime {
            event.startDate = suggestion.start
            event.endDate = suggestion.end ?? suggestion.start.addingTimeInterval(3_600)
            event.addAlarm(EKAlarm(relativeOffset: -3_600))
        } else {
            event.isAllDay = true
            event.startDate = Calendar.current.startOfDay(for: suggestion.start)
            event.endDate = event.startDate
        }

        try store.save(event, span: .thisEvent, commit: true)
        return event.eventIdentifier ?? event.calendarItemIdentifier
    }

    /// A reminder as the Reminders app has it now.
    nonisolated struct ReminderState: Sendable {
        let id: String
        /// The thread its "Open in Stacks" link points at, which survives the reminder being
        /// moved to another list or given a new identifier by a sync.
        let threadID: String?
        let title: String?
        let dueDate: Date?
        let isCompleted: Bool
        let completedAt: Date?
    }

    /// A calendar event as Apple Calendar has it now.
    nonisolated struct EventState: Sendable {
        let id: String
        let calendarItemID: String
        let threadID: String?
        let title: String?
        let startDate: Date
        let endDate: Date?
        let isAllDay: Bool
        let location: String?
    }

    /// Every reminder's state, or `nil` if Stacks hasn't been given access to Reminders (this
    /// never asks; access is requested the first time you add a reminder).
    nonisolated static func reminderStates() async -> [ReminderState]? {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return nil }
        let store = EKEventStore()
        store.refreshSourcesIfNecessary()
        let predicate = store.predicateForReminders(in: nil)
        return await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { reminders in
                continuation.resume(returning: reminders?.map { reminder in
                    ReminderState(
                        id: reminder.calendarItemIdentifier,
                        threadID: reminder.url.flatMap(DeepLink.parse)?.threadID,
                        title: reminder.title,
                        dueDate: reminder.dueDateComponents.flatMap(Calendar.current.date(from:)),
                        isCompleted: reminder.isCompleted,
                        completedAt: reminder.completionDate
                    )
                })
            }
        }
    }

    /// Every Stacks-linked or tracked event in Calendar within a 3-year window, or `nil` if Stacks
    /// doesn't have full Calendar access (never prompts unasked).
    nonisolated static func eventStates() async -> [EventState]? {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        let store = EKEventStore()
        store.refreshSourcesIfNecessary()
        let now = Date.now
        let start = now.addingTimeInterval(-365 * 86_400)
        let end = now.addingTimeInterval(2 * 365 * 86_400)
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate).compactMap { event in
            let threadID = event.url.flatMap(DeepLink.parse)?.threadID
            guard let id = event.eventIdentifier else { return nil }
            return EventState(
                id: id,
                calendarItemID: event.calendarItemIdentifier,
                threadID: threadID,
                title: event.title,
                startDate: event.startDate,
                endDate: event.endDate,
                isAllDay: event.isAllDay,
                location: event.location
            )
        }
    }

    /// Ticks a reminder off (or back on) in the Reminders app.
    func setReminder(id: String, completed: Bool) throws {
        store.refreshSourcesIfNecessary()
        guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else { throw BridgeError.reminderMissing }
        reminder.isCompleted = completed
        try store.save(reminder, commit: true)
    }

    /// The "Stacks" list in Reminders, created next to your default list the first time.
    private func stacksList() throws -> EKCalendar {
        if let existing = store.calendars(for: .reminder).first(where: { $0.title == Self.listName }) {
            return existing
        }
        let list = EKCalendar(for: .reminder, eventStore: store)
        list.title = Self.listName
        guard let source = store.defaultCalendarForNewReminders()?.source
                ?? store.sources.first(where: { $0.sourceType == .calDAV || $0.sourceType == .local }) else {
            throw BridgeError.noCalendar
        }
        list.source = source
        try store.saveCalendar(list, commit: true)
        return list
    }
}
