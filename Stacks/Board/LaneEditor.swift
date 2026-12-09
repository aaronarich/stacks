import SwiftUI

extension FocusedValues {
    /// The frontmost board window's lane editor sheet (set by `BoardView`), so the menu bar can open it.
    @Entry var laneEditor: Binding<LaneEditor.Mode?>?
}

/// File → New Lane… (⇧⌘N). Disabled when the front window isn't a board (e.g. a popped-out email).
struct LaneCommands: Commands {
    @FocusedValue(\.laneEditor) private var editor

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Lane…") { editor?.wrappedValue = .create }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(editor == nil)
        }
    }
}

struct LaneEditor: View {
    enum Mode: Identifiable, Hashable {
        case create
        case edit(Lane)

        var id: String {
            switch self {
            case .create: "create"
            case .edit(let lane): lane.id
            }
        }
    }

    @Environment(AppModel.self) private var model
    @Environment(ActionsModel.self) private var actions
    @Environment(\.dismiss) private var dismiss
    let mode: Mode

    @State private var name = ""
    @State private var colorHex = LanePalette.colors[5]
    @State private var description = ""
    @State private var isSaving = false
    @State private var automaticActions = false
    @State private var isSuggesting = false
    /// What the description said before a suggestion replaced it, for Undo.
    @State private var descriptionBeforeSuggestion: String?
    @State private var suggestionProblem: String?
    /// 0 means never.
    @State private var expiryDays = 0
    @State private var expiryUnreadOnly = false
    @State private var notifies = false

    var body: some View {
        NavigationStack {
            Form {
                // On the Mac a form puts a field's label on the left and pushes its text to the
                // right edge. The section headers already name these fields, so the labels are
                // hidden and the text starts at the left.
                Section("Name") {
                    TextField("Name", text: $name, prompt: Text("Bills"))
                        .labelsHidden()
                        .multilineTextAlignment(.leading)
                }

                Section("Color") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 12) {
                        ForEach(LanePalette.colors, id: \.self) { hex in
                            Circle()
                                .fill(Color(hex: hex))
                                .frame(width: 28, height: 28)
                                .overlay {
                                    if hex == colorHex {
                                        Image(systemName: "checkmark")
                                            .font(.caption.bold())
                                            .foregroundStyle(.white)
                                    }
                                }
                                .onTapGesture { colorHex = hex }
                                .accessibilityAddTraits(hex == colorHex ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section {
                    TextField(
                        "What belongs here?",
                        text: $description,
                        prompt: Text("Statements, invoices, and anything I need to pay"),
                        axis: .vertical
                    )
                    .lineLimit(3...6)
                    .labelsHidden()
                    .multilineTextAlignment(.leading)

                    if case .edit(let lane) = mode {
                        HStack(spacing: 12) {
                            Button {
                                suggest(for: lane)
                            } label: {
                                Label(isSuggesting ? "Reading this lane's mail…" : "Suggest from This Lane's Mail", systemImage: "sparkles")
                                    .shimmers(isSuggesting)
                            }
                            .disabled(isSuggesting)
                            if let previous = descriptionBeforeSuggestion, !isSuggesting {
                                Button("Undo") {
                                    description = previous
                                    descriptionBeforeSuggestion = nil
                                }
                                .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .buttonStyle(.borderless)
                        if let suggestionProblem {
                            Text(suggestionProblem).font(.caption).foregroundStyle(.red)
                        }
                    }
                } header: {
                    Text("Description")
                } footer: {
                    Text(isCreating
                         ? "Stacks uses this to decide which mail lands in this lane."
                         : "Stacks uses this to decide which mail lands in this lane. Suggest writes one from the mail you've filed here; it isn't kept until you save.")
                }

                Section {
                    Picker("Delete mail older than", selection: $expiryDays) {
                        Text("Never").tag(0)
                        ForEach(LaneExpiry.choices, id: \.self) { days in
                            Text("\(days) days").tag(days)
                        }
                    }
                    if expiryDays > 0 {
                        Toggle("Only mail I haven't read", isOn: $expiryUnreadOnly)
                    }
                } header: {
                    Text("Clean Up")
                } footer: {
                    Text(expiryFooter)
                }

                Section {
                    Toggle("Notify for new mail in this stack", isOn: $notifies)
                } header: {
                    Text("Notifications")
                } footer: {
                    Text("Send a notification when incoming mail is sorted into this stack. Synced across your devices via iCloud.")
                }

                Section {
                    Toggle("Add due dates and events automatically", isOn: $automaticActions)
                } footer: {
                    Text("When Stacks finds a due date or event in mail here, add it to Reminders or Calendar without asking. Otherwise you get a one-click button on the card.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isCreating ? "New Lane" : "Edit Lane")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(isCreating ? "Create" : "Save", action: save)
                            .disabled(trimmedName.isEmpty)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 420)
        #endif
        .onAppear {
            if case .edit(let lane) = mode {
                name = lane.name
                colorHex = lane.colorHex.uppercased()
                description = lane.description
                automaticActions = actions.isAutomatic(laneID: lane.id)
                notifies = model.notifies(forLane: lane.id)
                if let rule = model.expiry(forLane: lane.id) {
                    expiryDays = rule.days
                    expiryUnreadOnly = rule.unreadOnly
                }
            }
        }
    }

    private var isCreating: Bool { mode == .create }

    private var expiryRule: LaneExpiry? {
        expiryDays > 0 ? LaneExpiry(days: expiryDays, unreadOnly: expiryUnreadOnly) : nil
    }

    /// Says what the rule does, and how much mail it will clear the moment it's saved.
    private var expiryFooter: String {
        guard let rule = expiryRule else { return "Mail stays in this lane until you move it." }
        var text = "Mail that has sat here more than \(rule.days) days\(rule.unreadOnly ? " without being opened" : "") moves to Trash, where it's kept for 30 days. Mail with a note is never cleared."
        if case .edit(let lane) = mode {
            let count = model.expiring(inLane: lane.id, rule: rule).count
            if count > 0 { text += " Saving will move \(count) email\(count == 1 ? "" : "s") to Trash now." }
        }
        return text
    }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func suggest(for lane: Lane) {
        isSuggesting = true
        suggestionProblem = nil
        Task {
            defer { isSuggesting = false }
            do {
                let suggestion = try await model.suggestDescription(for: lane)
                guard !suggestion.isEmpty else { return }
                // The first description (yours) is the one Undo goes back to, however many tries.
                if descriptionBeforeSuggestion == nil { descriptionBeforeSuggestion = description }
                description = suggestion
            } catch {
                suggestionProblem = "Couldn't suggest a description. \(error.localizedDescription)"
            }
        }
    }

    private func save() {
        isSaving = true
        Task {
            let trimmedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)
            let ok: Bool
            switch mode {
            case .create:
                ok = await model.createLane(name: trimmedName, colorHex: colorHex, description: trimmedDescription)
                if ok, let created = model.lanes.first(where: { $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame }) {
                    actions.setAutomatic(automaticActions, laneID: created.id)
                    await model.setExpiry(expiryRule, laneID: created.id)
                    model.setNotifies(notifies, forLane: created.id)
                }
            case .edit(let lane):
                ok = await model.editLane(lane, name: trimmedName, colorHex: colorHex, description: trimmedDescription, expiry: expiryRule, notifies: notifies)
                if ok { actions.setAutomatic(automaticActions, laneID: lane.id) }
            }
            if ok { await actions.applyAutomatic(app: model) }
            isSaving = false
            if ok { dismiss() }
        }
    }
}
