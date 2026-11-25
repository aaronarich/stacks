import SwiftUI

/// Toolbar drop-down (or floating bottom-left button on iPhone) for switching between Resend inboxes.
struct InboxPicker: View {
    @Environment(AppModel.self) private var model
    var isFloating = false

    private var currentTitle: String {
        model.isUnified ? "All Inboxes" : (model.selectedInbox?.displayName ?? "Inbox")
    }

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
            if isFloating {
                floatingLabel
            } else {
                Label(currentTitle, systemImage: "tray.2")
                    .labelStyle(.titleAndIcon)
            }
        }
        .tint(isFloating ? Color.primary : nil)
        .help("Switch inbox (⌥⌘0, ⌘1–⌘9)")
        .accessibilityLabel(currentTitle)
    }

    private var floatingLabel: some View {
        ZStack(alignment: .topTrailing) {
            Image(systemName: model.isUnified ? "tray.2" : "tray")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                #if os(iOS)
                .glassEffect(.regular.interactive(), in: .circle)
                #endif
            // Subtle dot when narrowed to a single inbox instead of All Inboxes.
            if !model.isUnified {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 8, height: 8)
                    .offset(x: -4, y: 4)
            }
        }
        .contentShape(Circle())
    }

    private func title(for inbox: Inbox) -> String {
        var title = inbox.displayName
        if inbox.displayName != inbox.emailAddress { title += " · \(inbox.emailAddress)" }
        if inbox.unread > 0 { title += " (\(inbox.unread))" }
        return title
    }
}
