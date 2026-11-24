import SwiftUI

/// Toolbar drop-down for switching between Resend inboxes.
struct InboxPicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Menu {
            if model.inboxes.count > 1 {
                Button {
                    Task { await model.switchInbox(to: AppModel.allInboxesID) }
                } label: {
                    let unread = model.inboxes.reduce(0) { $0 + $1.unread }
                    let label = unread > 0 ? "All Inboxes (\(unread))" : "All Inboxes"
                    if model.isUnified {
                        Label(label, systemImage: "checkmark")
                    } else {
                        Text(label)
                    }
                }
                Divider()
            }

            ForEach(model.inboxes) { inbox in
                Button {
                    Task { await model.switchInbox(to: inbox.id) }
                } label: {
                    if inbox.id == model.selectedInboxID {
                        Label(title(for: inbox), systemImage: "checkmark")
                    } else {
                        Text(title(for: inbox))
                    }
                }
            }

            if let currentID = model.selectedInboxID {
                let currentName = model.isUnified ? "All Inboxes" : (model.selectedInbox?.displayName ?? "this inbox")
                Divider()
                if model.defaultInboxID == currentID {
                    Button("Stop Opening to \(currentName)") { model.defaultInboxID = nil }
                } else {
                    Button("Always Open to \(currentName)") { model.defaultInboxID = currentID }
                }
            }
        } label: {
            Label(model.isUnified ? "All Inboxes" : (model.selectedInbox?.displayName ?? "Inbox"), systemImage: "tray.2")
                .labelStyle(.titleAndIcon)
        }
        .help("Switch inbox (⌥⌘0, ⌘1–⌘9)")
    }

    private func title(for inbox: Inbox) -> String {
        var title = inbox.displayName
        if inbox.displayName != inbox.emailAddress { title += " · \(inbox.emailAddress)" }
        if inbox.unread > 0 { title += " (\(inbox.unread))" }
        return title
    }
}
