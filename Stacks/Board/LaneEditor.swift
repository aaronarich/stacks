import SwiftUI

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
                } header: {
                    Text("Description")
                } footer: {
                    Text("Stacks uses this to decide which mail lands in this lane.")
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
            }
        }
    }

    private var isCreating: Bool { mode == .create }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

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
                }
            case .edit(let lane):
                ok = await model.updateLane(lane, name: trimmedName, colorHex: colorHex, description: trimmedDescription)
                if ok { actions.setAutomatic(automaticActions, laneID: lane.id) }
            }
            if ok { await actions.applyAutomatic(app: model) }
            isSaving = false
            if ok { dismiss() }
        }
    }
}
