import SwiftUI

/// Toolbar drop-down for switching between Resend inboxes.
struct InboxPicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Menu {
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

            if let current = model.selectedInbox {
                Divider()
                if model.defaultInboxID == current.id {
                    Button("Stop Opening to \(current.displayName)") { model.defaultInboxID = nil }
                } else {
                    Button("Always Open to \(current.displayName)") { model.defaultInboxID = current.id }
                }
            }
        } label: {
            Label(model.selectedInbox?.displayName ?? "Inbox", systemImage: "tray.2")
                .labelStyle(.titleAndIcon)
        }
        .help("Switch inbox (⌘1–⌘9)")
    }

    private func title(for inbox: Inbox) -> String {
        var title = inbox.displayName
        if inbox.displayName != inbox.emailAddress { title += " · \(inbox.emailAddress)" }
        if inbox.unread > 0 { title += " (\(inbox.unread))" }
        return title
    }
}
