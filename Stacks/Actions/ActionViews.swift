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

private extension ActionSuggestion.Kind {
    var label: String {
        switch self {
        case .deadline: "To-do"
        case .payment: "Bill"
        case .event: "Event"
        }
    }

    var composerHeading: String {
        switch self {
        case .deadline: "New to-do"
        case .payment: "New bill"
        case .event: "New event"
        }
    }

    var destinationName: String {
        goesToCalendar ? "Apple Calendar" : "Apple Reminders"
    }

    var tint: Color {
        switch self {
        case .payment: .orange
        case .event: .blue
        case .deadline: .purple
        }
    }
}

/// A round checkbox that ticks a Stacks to-do off in Apple Reminders too (and reopens it).
/// The hit area extends past the drawn circle so small sizes stay easy to tap.
struct ReminderCheckbox: View {
    let isDone: Bool
    var tint: Color = .purple
    var diameter: CGFloat = 20
    var hitPadding: CGFloat = 5
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(isDone ? Color.green : tint.opacity(hovering ? 0.14 : 0))
                Circle()
                    .strokeBorder(isDone ? Color.green : tint.opacity(hovering ? 1 : 0.75), lineWidth: diameter >= 18 ? 2 : 1.6)
                Image(systemName: "checkmark")
                    .font(.system(size: diameter * 0.5, weight: .heavy))
                    .foregroundStyle(.white)
                    .scaleEffect(isDone ? 1 : 0.4)
                    .opacity(isDone ? 1 : 0)
            }
            .frame(width: diameter, height: diameter)
            .shadow(color: isDone ? Color.green.opacity(0.35) : .clear, radius: 4)
            .scaleEffect(hovering ? 1.08 : 1)
            .padding(hitPadding)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .padding(-hitPadding)
        .onHover { hovering = $0 }
        .animation(.spring(duration: 0.3, bounce: 0.45), value: isDone)
        .animation(.smooth(duration: 0.15), value: hovering)
        .sensoryFeedback(.success, trigger: isDone) { old, new in new && !old }
        .help(isDone ? "Mark as not done (in Reminders too)" : "Mark as done (in Reminders too)")
        .accessibilityLabel(isDone ? "Mark as not done" : "Mark as done")
    }
}

/// The due-date / event line on a board card, with a one-click add. Once it's in Reminders,
/// the leading circle ticks it off there too.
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
            let checkable = record.reminderID != nil && record.reminderGone != true
            let tint: Color = done ? .secondary : record.isAdded ? .green : suggestion.isPast ? .red : suggestion.tint
            HStack(spacing: 6) {
                if checkable {
                    ReminderCheckbox(isDone: done, tint: .green, diameter: 14 * CGFloat(scale), hitPadding: 6) {
                        actions.setCompleted(!done, threadID: thread.id)
                    }
                } else {
                    Image(systemName: done ? "checkmark.circle.fill" : record.isAdded ? "checkmark.circle" : suggestion.kind.symbol)
                }
                Text(suggestion.shortDescription)
                    .strikethrough(done && record.reminderID != nil)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if checkable {
                    Text(done ? "Done" : "In Reminders")
                        .opacity(0.8)
                        .lineLimit(1)
                        .contentTransition(.opacity)
                } else if !record.isAdded {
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
            .opacity(done ? 0.75 : 1)
            .animation(.smooth(duration: 0.25), value: done)
            .help(done ? "Done: \(suggestion.title)" : record.isAdded
                  ? "Added to \(suggestion.kind.goesToCalendar ? "Calendar" : "Reminders"): \(suggestion.title)"
                  : "\(suggestion.title). Found by \(suggestion.source).")
        }
    }
}

/// The action card at the top of an open email: review, edit, add, or set a to-do/event by hand.
struct ActionPanel: View {
    @Environment(ActionsModel.self) private var actions
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let threadID: String
    let inboxID: String
    /// False while peeking as a neighbor page in `ThreadPager`; defer extraction until landed on.
    var isActive = true
    /// Two-way binding controlling whether the composer is open; toggling off dismisses the editor.
    @Binding var isAdding: Bool

    @State private var draft: ActionSuggestion?
    @FocusState private var titleFocused: Bool

    private var activeDraft: ActionSuggestion? {
        isAdding ? (draft ?? defaultSuggestion()) : nil
    }

    /// With nothing found and nothing being added, the panel takes no space at all.
    private var hasContent: Bool {
        if isAdding || actions.working.contains(threadID) { return true }
        guard let record = actions.record(for: threadID), let suggestion = record.suggestion, !record.dismissed else { return false }
        return record.isAdded || (record.isPending && !suggestion.isPast)
    }

    private var cardAccent: Color {
        if let activeDraft { return activeDraft.tint }
        if let record = actions.record(for: threadID), let suggestion = record.suggestion, !record.dismissed {
            if record.reminderID != nil, record.reminderGone != true {
                return record.stage == .completed ? .green : suggestion.tint
            }
            return record.isAdded ? .green : suggestion.tint
        }
        return .purple
    }

    var body: some View {
        Group {
            if hasContent {
                content
                    .background {
                        ZStack {
                            Color.cardBackground
                            cardAccent.opacity(colorScheme == .dark ? 0.055 : 0.04)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(
                                cardAccent.opacity(isAdding ? (colorScheme == .dark ? 0.42 : 0.38) : (colorScheme == .dark ? 0.22 : 0.2)),
                                lineWidth: 1
                            )
                    }
                    .shadow(
                        color: isAdding ? cardAccent.opacity(colorScheme == .dark ? 0.1 : 0.07) : .clear,
                        radius: 12,
                        y: 3
                    )
                    #if os(iOS)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    #else
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    #endif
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
        .onChange(of: threadID) {
            draft = nil
            titleFocused = false
        }
        .onChange(of: isAdding, initial: true) { _, adding in
            if adding {
                if draft == nil {
                    draft = defaultSuggestion()
                }
                titleFocused = true
            } else {
                draft = nil
                titleFocused = false
            }
        }
    }

    private func defaultSuggestion() -> ActionSuggestion {
        actions.record(for: threadID)?.suggestion ?? ActionSuggestion(
            kind: .deadline,
            title: model.thread(threadID)?.subject ?? "Follow up",
            start: Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: .now)) ?? .now,
            hasTime: false,
            source: "You"
        )
    }

    @ViewBuilder
    private var content: some View {
        let record = actions.record(for: threadID)

        if let activeDraft {
            editor(activeDraft)
        } else if let record, let suggestion = record.suggestion, record.isAdded,
                  record.reminderID != nil, record.reminderGone != true {
            reminderRow(record: record, suggestion: suggestion)
        } else if let record, let suggestion = record.suggestion, record.isAdded {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.green)

                VStack(alignment: .leading, spacing: 2) {
                    Text(suggestion.title)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                    Text(suggestion.shortDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                Text(suggestion.kind.goesToCalendar ? "In Calendar" : "In Reminders")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.green.opacity(colorScheme == .dark ? 0.16 : 0.12), in: Capsule())
                    .fixedSize()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
        } else if let record, let suggestion = record.suggestion, !record.dismissed {
            suggestedRow(suggestion)
        } else if actions.working.contains(threadID) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Looking for dates and to-dos…")
                    .font(.system(size: 12.5, design: .rounded))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
        }
    }

    /// A to-do that's in Reminders: tick the circle to complete it there too, tap again to reopen.
    private func reminderRow(record: ActionRecord, suggestion: ActionSuggestion) -> some View {
        let done = record.stage == .completed
        let accent: Color = done ? .green : suggestion.tint
        let subtitle: String = {
            guard done else { return suggestion.shortDescription }
            guard let completedAt = record.completedAt else { return "Completed" }
            if Date.now.timeIntervalSince(completedAt) < 60 { return "Completed just now" }
            return "Completed \(completedAt.formatted(.relative(presentation: .named)))"
        }()

        return HStack(spacing: 12) {
            ReminderCheckbox(isDone: done, tint: suggestion.tint, diameter: 22, hitPadding: 6) {
                actions.setCompleted(!done, threadID: threadID)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(suggestion.title)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .strikethrough(done)
                    .foregroundStyle(done ? .secondary : .primary)
                    .lineLimit(2)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(!done && suggestion.isPast ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .contentTransition(.opacity)
            }

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                Image(systemName: done ? "checkmark" : "checklist")
                    .font(.system(size: 10, weight: .bold))
                Text(done ? "Done" : "In Reminders")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(accent)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(accent.opacity(colorScheme == .dark ? 0.16 : 0.12), in: Capsule())
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .animation(.smooth(duration: 0.25), value: done)
    }

    private func suggestedRow(_ suggestion: ActionSuggestion) -> some View {
        let summary = HStack(spacing: 10) {
            Image(systemName: suggestion.kind.symbol)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(suggestion.tint)
                .frame(width: 28, height: 28)
                .background(suggestion.tint.opacity(colorScheme == .dark ? 0.18 : 0.13), in: Circle())

            VStack(alignment: .leading, spacing: 2) {
                Text(suggestion.title)
                    #if os(iOS)
                    .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                    #else
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    #endif
                    .lineLimit(2)
                Text(suggestion.shortDescription + (suggestion.location.map { " · \($0)" } ?? ""))
                    .font(.caption)
                    .foregroundStyle(suggestion.isPast ? .red : .secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }

        let editButton = Button {
            draft = suggestion
            withAnimation(.spring(duration: 0.28, bounce: 0.08)) { isAdding = true }
        } label: {
            Text("Edit")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 11)
                #if os(iOS)
                .frame(height: 30)
                #else
                .frame(height: 26)
                #endif
                .background(.primary.opacity(colorScheme == .dark ? 0.08 : 0.05), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)

        let dismissButton = Button {
            actions.dismiss(threadID: threadID)
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                #if os(iOS)
                .frame(width: 30, height: 30)
                #else
                .frame(width: 26, height: 26)
                #endif
                .background(.primary.opacity(colorScheme == .dark ? 0.07 : 0.05), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Dismiss suggestion")
        .accessibilityLabel("Dismiss suggestion")

        return Group {
            #if os(iOS)
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    summary
                    dismissButton
                }
                HStack(spacing: 8) {
                    addButton(suggestion)
                    editButton
                    Spacer(minLength: 0)
                }
            }
            #else
            HStack(spacing: 8) {
                summary
                editButton
                addButton(suggestion)
                dismissButton
            }
            #endif
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func addButton(_ suggestion: ActionSuggestion) -> some View {
        Button {
            Task { await actions.add(threadID: threadID, inboxID: inboxID, app: model, suggestion: suggestion) }
        } label: {
            Text(suggestion.kind.goesToCalendar ? "Add to Calendar" : "Add to Reminders")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                #if os(iOS)
                .frame(height: 30)
                #else
                .frame(height: 26)
                #endif
                .background(suggestion.tint, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(actions.working.contains(threadID))
    }

    // MARK: - Composer

    private func editor(_ value: ActionSuggestion) -> some View {
        let binding = Binding<ActionSuggestion>(
            get: { draft ?? value },
            set: { draft = $0 }
        )
        let current = binding.wrappedValue
        let canSubmit = !current.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 11) {
            // Header row: icon + title (+ inline kind pills on macOS) + dismiss X
            HStack(spacing: 8) {
                Image(systemName: current.kind.symbol)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(current.tint)
                    .frame(width: 24, height: 24)
                    .background(current.tint.opacity(colorScheme == .dark ? 0.18 : 0.14), in: Circle())

                Text(current.kind.composerHeading)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))

                Spacer(minLength: 8)

                #if os(macOS)
                kindSelector(selection: binding.kind)
                #endif

                Button {
                    dismissEditor()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(.primary.opacity(colorScheme == .dark ? 0.08 : 0.06), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
                .accessibilityLabel("Dismiss to-do composer")
            }

            #if os(iOS)
            kindSelector(selection: binding.kind)
            #endif

            TextField("What needs to happen?", text: binding.title)
                #if os(iOS)
                .font(.subheadline)
                #else
                .font(.callout)
                #endif
                .textFieldStyle(.plain)
                .focused($titleFocused)
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .background(
                    Color.primary.opacity(colorScheme == .dark ? 0.05 : 0.035),
                    in: RoundedRectangle(cornerRadius: 10)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(
                            titleFocused ? current.tint.opacity(0.45) : Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.08),
                            lineWidth: 1
                        )
                }

            // Schedule row: date picker + sleek Time pill toggle
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "calendar")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(current.tint)
                    DatePicker(
                        "Date",
                        selection: binding.start,
                        displayedComponents: current.hasTime ? [.date, .hourAndMinute] : [.date]
                    )
                    .labelsHidden()
                    .datePickerStyle(.compact)
                }
                .padding(.leading, 10)
                .padding(.trailing, 6)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(colorScheme == .dark ? 0.05 : 0.035), in: RoundedRectangle(cornerRadius: 9))

                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        binding.hasTime.wrappedValue.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: current.hasTime ? "clock.fill" : "clock")
                            .font(.system(size: 11, weight: .medium))
                        Text("Time")
                            .font(.system(size: 12, weight: current.hasTime ? .semibold : .medium, design: .rounded))
                    }
                    .foregroundStyle(current.hasTime ? current.tint : .secondary)
                    .padding(.horizontal, 10)
                    #if os(iOS)
                    .frame(height: 32)
                    #else
                    .frame(height: 28)
                    #endif
                    .background(
                        current.hasTime
                            ? current.tint.opacity(colorScheme == .dark ? 0.18 : 0.13)
                            : Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.045),
                        in: Capsule()
                    )
                    .overlay {
                        Capsule().strokeBorder(
                            current.hasTime ? current.tint.opacity(0.35) : Color.clear,
                            lineWidth: 0.75
                        )
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)
            }

            // Footer row: destination hint + Cancel + primary Add capsule
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: current.kind.goesToCalendar ? "calendar.badge.plus" : "checklist")
                        .font(.system(size: 11))
                    Text(current.kind.destinationName)
                        .font(.system(size: 11.5, design: .rounded))
                }
                .foregroundStyle(.tertiary)
                .lineLimit(1)

                Spacer(minLength: 8)

                Button("Cancel") { dismissEditor() }
                    .font(.system(size: 12.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                    .padding(.horizontal, 8)
                    #if os(iOS)
                    .frame(height: 32)
                    #else
                    .frame(height: 28)
                    #endif

                Button {
                    submit(current)
                } label: {
                    Text(current.kind.goesToCalendar ? "Add to Calendar" : "Add to Reminders")
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(canSubmit ? .white : .secondary)
                        .padding(.horizontal, 14)
                        #if os(iOS)
                        .frame(height: 32)
                        #else
                        .frame(height: 28)
                        #endif
                        .background(
                            canSubmit ? AnyShapeStyle(current.tint) : AnyShapeStyle(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06)),
                            in: Capsule()
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSubmit)
            }
        }
        .padding(14)
    }

    private func kindSelector(selection: Binding<ActionSuggestion.Kind>) -> some View {
        let kinds: [ActionSuggestion.Kind] = [.deadline, .payment, .event]
        return HStack(spacing: 3) {
            ForEach(kinds, id: \.self) { kind in
                let selected = selection.wrappedValue == kind
                Button {
                    withAnimation(.snappy(duration: 0.2)) { selection.wrappedValue = kind }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: kind.symbol)
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(kind.label)
                            .font(.system(size: 11.5, weight: selected ? .semibold : .medium, design: .rounded))
                    }
                    .foregroundStyle(selected ? kind.tint : .secondary)
                    #if os(iOS)
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                    #else
                    .padding(.horizontal, 9)
                    .frame(height: 24)
                    #endif
                    .background(
                        selected ? kind.tint.opacity(colorScheme == .dark ? 0.2 : 0.14) : Color.clear,
                        in: Capsule()
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.045), in: Capsule())
    }

    private func submit(_ suggestion: ActionSuggestion) {
        guard !suggestion.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        dismissEditor()
        Task { await actions.add(threadID: threadID, inboxID: inboxID, app: model, suggestion: suggestion) }
    }

    private func dismissEditor() {
        titleFocused = false
        draft = nil
        withAnimation(.spring(duration: 0.25, bounce: 0.05)) {
            isAdding = false
        }
    }
}
