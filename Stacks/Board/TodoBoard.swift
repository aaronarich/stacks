import SwiftUI

/// Mail with something to do attached, laid out as stacks by where it is in its life:
/// suggested (found in the email, not added yet), to-dos (in Reminders, not done), events
/// (in Calendar, still ahead), and completed.
///
/// Reminders are the source of truth for "done": ticking one off in the Reminders app moves
/// it to Completed here, and ticking it here completes it there (`ActionsModel.syncReminders`).
/// Calendar access is add-only, so an event simply counts as completed once its date passes.
struct TodoBoard: View {
    @Environment(ActionsModel.self) private var actions
    @Environment(AppModel.self) private var model
    @Environment(\.boardTextScale) private var scale
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var currentStage: ActionStage = .suggested
    #endif
    @Binding var selectedThreadID: String?

    var body: some View {
        let inboxID = model.isUnified ? nil : model.selectedInboxID
        let liveIDs: Set<String>? = (model.lastRefreshed != nil || !model.threads.isEmpty)
            ? Set(model.threads.map(\.id))
            : nil
        let itemsByStage: [ActionStage: [ActionItem]] = Dictionary(
            uniqueKeysWithValues: ActionStage.allCases.map { ($0, actions.items(in: $0, inboxID: inboxID, liveThreadIDs: liveIDs)) }
        )

        Group {
            #if os(iOS)
            if sizeClass == .compact {
                compactTodoPager(itemsByStage: itemsByStage, inboxID: inboxID)
            } else {
                wideColumns(itemsByStage: itemsByStage, inboxID: inboxID)
            }
            #else
            wideColumns(itemsByStage: itemsByStage, inboxID: inboxID)
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.canvasBackground)
        // Catch up with Reminders and drop expired or deleted-email suggestions whenever this tab opens.
        .task {
            actions.pruneStaleSuggestions(app: model)
            await actions.syncReminders()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                actions.pruneStaleSuggestions(app: model)
                Task { await actions.syncReminders() }
            }
        }
        .onChange(of: model.threads) {
            actions.pruneStaleSuggestions(app: model)
        }
    }

    private func wideColumns(itemsByStage: [ActionStage: [ActionItem]], inboxID: String?) -> some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(ActionStage.allCases, id: \.self) { stage in
                    column(stage, items: itemsByStage[stage] ?? [], inboxID: inboxID)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 16)
        }
    }

    #if os(iOS)
    private func compactTodoPager(itemsByStage: [ActionStage: [ActionItem]], inboxID: String?) -> some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(ActionStage.allCases, id: \.self) { stage in
                            let count = itemsByStage[stage]?.count ?? 0
                            let isSelected = stage == currentStage
                            Button {
                                withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) { currentStage = stage }
                            } label: {
                                HStack(spacing: 6) {
                                    Circle().fill(stage.color).frame(width: 8, height: 8)
                                    Text(stage.title)
                                    if count > 0 {
                                        Text("\(count)")
                                            .fontWeight(.bold)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .font(.system(.subheadline, design: .rounded, weight: isSelected ? .bold : .medium))
                                .monospacedDigit()
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(isSelected ? AnyShapeStyle(stage.color.opacity(0.24)) : AnyShapeStyle(.fill.tertiary), in: Capsule())
                                .overlay { Capsule().strokeBorder(stage.color.opacity(isSelected ? 0.6 : 0), lineWidth: 1) }
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                if stage == .completed && count > 0 {
                                    Button("Clear Completed", systemImage: "trash", role: .destructive) {
                                        actions.clearAllCompleted(inboxID: inboxID)
                                    }
                                }
                            }
                            .id(stage)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
                .onChange(of: currentStage) { _, stage in
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
                        proxy.scrollTo(stage, anchor: .center)
                    }
                }
            }

            TabView(selection: $currentStage) {
                ForEach(ActionStage.allCases, id: \.self) { stage in
                    let stageItems = itemsByStage[stage] ?? []
                    List {
                        if stage == .completed && !stageItems.isEmpty {
                            HStack {
                                Text("Completed items clear automatically after 30 days.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 8)
                                Button("Clear All", role: .destructive) {
                                    actions.clearAllCompleted(inboxID: inboxID)
                                }
                                .font(.system(.subheadline, design: .rounded, weight: .semibold))
                                .buttonStyle(.borderless)
                            }
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                        }

                        ForEach(stageItems) { item in
                            card(item, stage: stage)
                                .onTapGesture { selectedThreadID = item.id }
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    if stage == .suggested || stage == .event {
                                        Button("Dismiss", systemImage: "xmark", role: .destructive) {
                                            if selectedThreadID == item.id { selectedThreadID = nil }
                                            actions.dismiss(threadID: item.id)
                                        }
                                    } else if stage == .completed {
                                        Button("Clear", systemImage: "trash", role: .destructive) {
                                            if selectedThreadID == item.id { selectedThreadID = nil }
                                            actions.clearCompleted(threadID: item.id)
                                        }
                                        if item.record.reminderID != nil {
                                            Button("Undo", systemImage: "arrow.uturn.backward") {
                                                actions.setCompleted(false, threadID: item.id)
                                            }
                                            .tint(.orange)
                                        }
                                    } else if item.record.reminderID != nil {
                                        Button("Done", systemImage: "checkmark") {
                                            actions.setCompleted(true, threadID: item.id)
                                        }
                                        .tint(.green)
                                    }
                                }
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                                .listRowInsets(EdgeInsets(top: 5, leading: 14, bottom: 5, trailing: 14))
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .overlay {
                        if stageItems.isEmpty {
                            Text(stage.emptyText)
                                .font(.scaled(.callout, scale, design: .rounded))
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                                .padding(28)
                                .allowsHitTesting(false)
                        }
                    }
                    .refreshable {
                        await model.refresh()
                        actions.pruneStaleSuggestions(app: model)
                        await actions.syncReminders(force: true)
                    }
                    .tag(stage)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        }
        .sensoryFeedback(.selection, trigger: currentStage)
    }
    #endif

    private func column(_ stage: ActionStage, items: [ActionItem], inboxID: String?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(stage.color).frame(width: 10, height: 10)
                Text(stage.title).font(.scaled(.title3, scale, weight: .bold, design: .rounded))
                Text("\(items.count)")
                    .font(.scaled(.subheadline, scale, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText(value: Double(items.count)))
                    .animation(.snappy, value: items.count)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
            .contextMenu {
                if stage == .completed && !items.isEmpty {
                    Button("Clear Completed", systemImage: "trash", role: .destructive) {
                        actions.clearAllCompleted(inboxID: inboxID)
                    }
                }
            }

            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(items) { item in
                        card(item, stage: stage)
                            .onTapGesture { selectedThreadID = item.id }
                            .contextMenu {
                                Button("Open Email", systemImage: "envelope.open") {
                                    selectedThreadID = item.id
                                }
                                switch stage {
                                case .suggested:
                                    if let owner = model.inboxID(for: item.id) ?? item.record.inboxID {
                                        Button(item.suggestion.kind.goesToCalendar ? "Add to Calendar" : "Remind Me", systemImage: item.suggestion.kind.symbol) {
                                            Task { await actions.add(threadID: item.id, inboxID: owner, app: model) }
                                        }
                                    }
                                    Button(item.suggestion.kind.goesToCalendar ? "Dismiss Event" : "Dismiss Suggestion", systemImage: "xmark", role: .destructive) {
                                        if selectedThreadID == item.id { selectedThreadID = nil }
                                        actions.dismiss(threadID: item.id)
                                    }
                                case .todo:
                                    if item.record.reminderID != nil {
                                        Button("Mark as Done", systemImage: "checkmark.circle") {
                                            actions.setCompleted(true, threadID: item.id)
                                        }
                                    }
                                case .event:
                                    Button("Dismiss Event", systemImage: "xmark", role: .destructive) {
                                        if selectedThreadID == item.id { selectedThreadID = nil }
                                        actions.dismiss(threadID: item.id)
                                    }
                                case .completed:
                                    if item.record.reminderID != nil {
                                        Button("Mark as Not Done", systemImage: "arrow.uturn.backward") {
                                            actions.setCompleted(false, threadID: item.id)
                                        }
                                    }
                                    Button("Clear", systemImage: "trash", role: .destructive) {
                                        if selectedThreadID == item.id { selectedThreadID = nil }
                                        actions.clearCompleted(threadID: item.id)
                                    }
                                }
                            }
                            .transition(.blurReplace.combined(with: .scale(0.94)))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 2)
                .padding(.bottom, 10)
                .animation(.spring(duration: 0.4, bounce: 0.22), value: items.map(\.id))
            }
            #if os(iOS)
            .scrollBounceBehavior(.always)
            .refreshable {
                await model.refresh()
                actions.pruneStaleSuggestions(app: model)
                await actions.syncReminders(force: true)
            }
            #endif
            .overlay {
                if items.isEmpty {
                    Text(stage.emptyText)
                        .font(.scaled(.callout, scale, design: .rounded))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(20)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(width: 250 + 60 * scale)
        .frame(maxHeight: .infinity, alignment: .top)
        .background {
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.columnBackground)
                .overlay {
                    LinearGradient(colors: [stage.color.opacity(0.14), stage.color.opacity(0)], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.22))
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.06 : 0), lineWidth: 1)
                }
        }
        .contextMenu {
            if stage == .completed && !items.isEmpty {
                Button("Clear Completed", systemImage: "trash", role: .destructive) {
                    actions.clearAllCompleted(inboxID: inboxID)
                }
            }
        }
    }

    private func card(_ item: ActionItem, stage: ActionStage) -> some View {
        let suggestion = item.suggestion
        let thread = model.thread(item.id)
        let isOpen = selectedThreadID.map { model.members(of: $0).contains(item.id) } ?? false
        let done = stage == .completed
        let overdue = !done && suggestion.isPast
        let from = [thread.map(model.senderName(of:)) ?? item.record.sender, thread?.subject ?? item.record.subject]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")

        return HStack(alignment: .top, spacing: 10) {
            if item.record.reminderID != nil {
                // Ticks it off in the Reminders app too (and un-ticks it).
                Button {
                    actions.setCompleted(!done, threadID: item.id)
                } label: {
                    Image(systemName: done ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 17))
                        .foregroundStyle(done ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .help(done ? "Mark as not done (in Reminders too)" : "Mark as done (in Reminders too)")
            } else {
                Image(systemName: suggestion.kind.symbol)
                    .font(.system(size: 15))
                    .foregroundStyle(done ? AnyShapeStyle(.secondary) : AnyShapeStyle(stage.color))
                    .frame(width: 18)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(suggestion.title)
                    .font(.scaled(.callout, scale, weight: .semibold))
                    .strikethrough(done && item.record.reminderID != nil)
                    .foregroundStyle(done ? .secondary : .primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(suggestion.shortDescription + (overdue ? " · overdue" : ""))
                    .font(.scaled(.caption, scale, weight: .medium, design: .rounded))
                    .foregroundStyle(done ? AnyShapeStyle(.secondary) : overdue ? AnyShapeStyle(.red) : AnyShapeStyle(stage.color))
                if !from.isEmpty {
                    Text(from)
                        .font(.scaled(.caption, scale))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if stage == .suggested, let inboxID = model.inboxID(for: item.id) ?? item.record.inboxID {
                    HStack(spacing: 12) {
                        if actions.working.contains(item.id) {
                            ProgressView().controlSize(.mini)
                        } else {
                            Button(suggestion.kind.goesToCalendar ? "Add to Calendar" : "Remind Me") {
                                Task { await actions.add(threadID: item.id, inboxID: inboxID, app: model) }
                            }
                            .fontWeight(.semibold)
                            Button("Dismiss") { actions.dismiss(threadID: item.id) }
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.scaled(.caption, scale))
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)

            if stage == .event {
                Button {
                    if selectedThreadID == item.id { selectedThreadID = nil }
                    actions.dismiss(threadID: item.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Dismiss event from To-Dos")
                .accessibilityLabel("Dismiss event")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isOpen ? AnyShapeStyle(.tint.opacity(0.9)) : AnyShapeStyle(.separator.opacity(0.5)), lineWidth: isOpen ? 1.5 : 0.5)
        }
        .softGlow(.accentColor, opacity: isOpen ? 0.4 : 0)
        .liftsOnHover()
        .animation(.smooth(duration: 0.3), value: isOpen)
        .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}

private extension ActionStage {
    var title: String {
        switch self {
        case .suggested: "Suggested"
        case .todo: "To-Dos"
        case .event: "Events"
        case .completed: "Completed"
        }
    }

    var color: Color {
        switch self {
        case .suggested: .purple
        case .todo: .orange
        case .event: .blue
        case .completed: .green
        }
    }

    var emptyText: String {
        switch self {
        case .suggested: "Due dates and events Stacks finds in your mail wait here until you add them."
        case .todo: "Reminders you add from mail show up here until they're done."
        case .event: "Events you add to Calendar show up here until they've happened."
        case .completed: "Done reminders and past events land here, then clear automatically after 30 days."
        }
    }
}
