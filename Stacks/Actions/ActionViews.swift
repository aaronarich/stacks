import SwiftUI

private extension ActionSuggestion {
    var tint: Color {
        switch kind {
        case .payment: .orange
        case .event: .blue
        case .deadline: .purple
        }
    }
}

/// The due-date / event line on a board card, with a one-click add.
struct ActionChip: View {
    @Environment(ActionsModel.self) private var actions
    @Environment(AppModel.self) private var model
    @Environment(\.boardTextScale) private var scale
    let thread: ThreadSummary

    var body: some View {
        if let record = actions.record(for: thread.id),
           let suggestion = record.suggestion,
           !record.dismissed,
           record.isAdded || (record.isPending && !suggestion.isPast) {
            // Done (ticked off here or in Reminders) goes quiet; added-but-open stays green.
            let done = record.stage == .completed
            let tint: Color = done ? .secondary : record.isAdded ? .green : suggestion.isPast ? .red : suggestion.tint
            HStack(spacing: 6) {
                Image(systemName: done ? "checkmark.circle.fill" : record.isAdded ? "checkmark.circle" : suggestion.kind.symbol)
                Text(suggestion.shortDescription)
                    .strikethrough(done && record.reminderID != nil)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !record.isAdded {
                    if actions.working.contains(thread.id) {
                        ProgressView().controlSize(.mini)
                    } else if let inboxID = model.inboxID(for: thread.id) {
                        Button(suggestion.kind.goesToCalendar ? "Add to Calendar" : "Remind Me") {
                            Task { await actions.add(threadID: thread.id, inboxID: inboxID, app: model) }
                        }
                        .buttonStyle(.borderless)
                        .fontWeight(.semibold)
                    }
                }
            }
            .font(.scaled(.caption, scale))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            .help(done ? "Done: \(suggestion.title)" : record.isAdded
                  ? "Added to \(suggestion.kind.goesToCalendar ? "Calendar" : "Reminders"): \(suggestion.title)"
                  : "\(suggestion.title). Found by \(suggestion.source).")
        }
    }
}

/// The action bar at the top of an open email: review, edit, add, or set a reminder by hand.
struct ActionPanel: View {
    @Environment(ActionsModel.self) private var actions
    @Environment(AppModel.self) private var model
    let threadID: String
    let inboxID: String
    /// False while peeking as a neighbor page in `ThreadPager`; defer extraction until landed on.
    var isActive = true
    /// Set by the reader's "Add Reminder" button to open the editor.
    @Binding var isAdding: Bool

    @State private var draft: ActionSuggestion?

    /// With nothing found and nothing being added, the panel takes no space at all.
    private var hasContent: Bool {
        if draft != nil || actions.working.contains(threadID) { return true }
        guard let record = actions.record(for: threadID), let suggestion = record.suggestion, !record.dismissed else { return false }
        return record.isAdded || (record.isPending && !suggestion.isPast)
    }

    var body: some View {
        Group {
            if hasContent {
                content
                Divider()
            }
        }
        .task(id: isActive ? threadID : nil) {
            guard isActive else { return }
            if actions.record(for: threadID) == nil,
               (inboxID == model.selectedInboxID || model.isUnified),
               let thread = model.thread(threadID) {
                await actions.read(thread, inboxID: inboxID, app: model)
            }
        }
        .onChange(of: threadID) { draft = nil }
        .onChange(of: isAdding) { _, adding in
            guard adding else { return }
            isAdding = false
            draft = actions.record(for: threadID)?.suggestion ?? ActionSuggestion(
                kind: .deadline,
                title: model.thread(threadID)?.subject ?? "Follow up",
                start: Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: .now)) ?? .now,
                hasTime: false,
                source: "You"
            )
        }
    }

    private var content: some View {
        let record = actions.record(for: threadID)

        return VStack(alignment: .leading, spacing: 10) {
            if let draft {
                editor(draft)
            } else if let record, let suggestion = record.suggestion, record.isAdded {
                Label(
                    "In \(suggestion.kind.goesToCalendar ? "Calendar" : "Reminders"): \(suggestion.title) · \(suggestion.shortDescription)",
                    systemImage: "checkmark.circle.fill"
                )
                .foregroundStyle(.green)
            } else if let record, let suggestion = record.suggestion, !record.dismissed {
                let summary = HStack(spacing: 8) {
                    Image(systemName: suggestion.kind.symbol).foregroundStyle(suggestion.tint)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(suggestion.title).fontWeight(.medium).lineLimit(2)
                        Text(suggestion.shortDescription + (suggestion.location.map { " · \($0)" } ?? ""))
                            .foregroundStyle(suggestion.isPast ? .red : .secondary)
                    }
                    Spacer(minLength: 0)
                }
                #if os(iOS)
                // A phone can't fit the text and three buttons side by side: buttons go underneath.
                VStack(alignment: .leading, spacing: 8) {
                    summary
                    HStack(spacing: 16) {
                        addButton(suggestion).controlSize(.small)
                        Button("Edit…") { self.draft = suggestion }
                        Button("Dismiss") { actions.dismiss(threadID: threadID) }.foregroundStyle(.secondary)
                    }
                }
                #else
                HStack(spacing: 8) {
                    summary
                    Button("Edit…") { self.draft = suggestion }
                    Button("Dismiss") { actions.dismiss(threadID: threadID) }
                    addButton(suggestion)
                }
                #endif
            } else if actions.working.contains(threadID) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Looking for dates…").foregroundStyle(.secondary)
                }
            }
        }
        #if os(iOS)
        .font(.subheadline)
        #else
        .font(.callout)
        #endif
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func addButton(_ suggestion: ActionSuggestion) -> some View {
        Button(suggestion.kind.goesToCalendar ? "Add to Calendar" : "Add to Reminders") {
            Task { await actions.add(threadID: threadID, inboxID: inboxID, app: model, suggestion: suggestion) }
        }
        .buttonStyle(.borderedProminent)
        .disabled(actions.working.contains(threadID))
    }

    private func editor(_ value: ActionSuggestion) -> some View {
        let binding = Binding<ActionSuggestion>(get: { draft ?? value }, set: { draft = $0 })
        return VStack(alignment: .leading, spacing: 8) {
            Picker("Type", selection: binding.kind) {
                Text("Bill").tag(ActionSuggestion.Kind.payment)
                Text("To-do").tag(ActionSuggestion.Kind.deadline)
                Text("Event").tag(ActionSuggestion.Kind.event)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            TextField("Title", text: binding.title)
                .textFieldStyle(.roundedBorder)

            let when = Group {
                DatePicker(
                    "Date",
                    selection: binding.start,
                    displayedComponents: binding.wrappedValue.hasTime ? [.date, .hourAndMinute] : [.date]
                )
                .labelsHidden()
                Toggle("Time", isOn: binding.hasTime).fixedSize()
            }
            let buttons = Group {
                Button("Cancel") { draft = nil }
                Button(binding.wrappedValue.kind.goesToCalendar ? "Add to Calendar" : "Add to Reminders") {
                    let final = binding.wrappedValue
                    draft = nil
                    Task { await actions.add(threadID: threadID, inboxID: inboxID, app: model, suggestion: final) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(binding.wrappedValue.title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            #if os(iOS)
            // The date and the buttons each get a row; side by side they don't fit a phone.
            HStack(spacing: 12) {
                when
                Spacer(minLength: 0)
            }
            HStack(spacing: 16) {
                Spacer(minLength: 0)
                buttons
            }
            #else
            HStack {
                when
                Spacer()
                buttons
            }
            #endif
        }
    }
}
