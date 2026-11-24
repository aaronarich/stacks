import SwiftUI

/// Every note you've written in this inbox, newest first, each with the email it's on.
/// Click one to open that email (the note is in its notes panel).
struct NotesList: View {
    @Environment(AppModel.self) private var model
    @Binding var selectedThreadID: String?

    var body: some View {
        let notes = model.annotations.notes.sorted { $0.modifiedAt > $1.modifiedAt }

        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "note.text").foregroundStyle(.secondary)
                Text("Notes").font(.system(.title2, design: .rounded, weight: .bold))
                if !notes.isEmpty {
                    Text("\(notes.count)")
                        .font(.system(.subheadline, design: .rounded, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Divider()

            if notes.isEmpty {
                QuietEmptyState(
                    title: "No notes yet",
                    detail: "Notes you add to an email (the note button in the reader, or ⌘K → Add Note) are collected here.",
                    systemImage: "note.text"
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(notes) { note in
                            row(note)
                                .onTapGesture { selectedThreadID = note.threadID }
                                .transition(.blurReplace.combined(with: .scale(0.97)))
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
                    .animation(.smooth(duration: 0.3), value: notes.map(\.id))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.canvasBackground)
    }

    private func row(_ note: ThreadNote) -> some View {
        let thread = model.thread(note.threadID)
        let isOpen = selectedThreadID.map { model.members(of: $0).contains(note.threadID) } ?? false

        return VStack(alignment: .leading, spacing: 8) {
            if !note.text.isEmpty {
                Text(NoteText.linkified(note.text))
                    .font(.callout)
                    .lineLimit(6)
                    .multilineTextAlignment(.leading)
            }
            if !note.attachments.isEmpty {
                Label(note.attachments.map(\.filename).joined(separator: ", "), systemImage: "paperclip")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            HStack(spacing: 6) {
                Image(systemName: "envelope")
                // Mail that has left the board and isn't loaded has no subject to show here.
                Text(thread.map { "\(model.senderName(of: $0)) · \($0.subject?.isEmpty == false ? $0.subject! : "(no subject)")" } ?? "An email that's no longer on the board")
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(note.modifiedAt.mailboxStyle).monospacedDigit()
            }
            .font(.system(.caption, design: .rounded))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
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
