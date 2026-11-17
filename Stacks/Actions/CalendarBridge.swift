import EventKit
import Foundation

/// Writes to the Reminders and Calendar apps through EventKit. Everything syncs to your other
/// devices through iCloud, with Apple's own notifications.
final class CalendarBridge {
    enum BridgeError: LocalizedError {
        case remindersDenied, calendarDenied, noCalendar

        var errorDescription: String? {
            switch self {
            case .remindersDenied: "Stacks doesn't have access to Reminders. Allow it in System Settings → Privacy & Security → Reminders."
            case .calendarDenied: "Stacks can't add to Calendar. Allow it in System Settings → Privacy & Security → Calendars."
            case .noCalendar: "There's no default calendar to add events to."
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

    /// Adds an event to your default calendar. Only asks to add events, not to read your calendar.
    func addEvent(_ suggestion: ActionSuggestion, notes: String, link: URL) async throws -> String {
        guard try await store.requestWriteOnlyAccessToEvents() else { throw BridgeError.calendarDenied }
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
