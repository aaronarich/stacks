import SwiftUI

/// Every note you've written in this inbox, newest first, each with the email it's on.
/// Click one to open that email (the note is in its notes panel). Notes stay linked to archived
/// emails (with a distinct Archived treatment) and are removed if the underlying email is deleted.
struct NotesList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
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
                                .contextMenu {
                                    Button("Open Email", systemImage: "envelope.open") {
                                        selectedThreadID = note.threadID
                                    }
                                    if let thread = model.thread(note.threadID), thread.folder == .archive {
                                        Button("Move Email to Inbox", systemImage: "tray.and.arrow.down") {
                                            Task { await model.unarchive(thread) }
                                        }
                                    }
                                    Divider()
                                    Button("Delete Note", systemImage: "trash", role: .destructive) {
                                        model.deleteNote(note)
                                    }
                                }
                                .transition(.blurReplace.combined(with: .scale(0.97)))
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
                    .animation(.smooth(duration: 0.3), value: notes.map(\.id))
                }
                .refreshable { await model.ensureNoteThreadsLoaded(forceRefresh: true) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.canvasBackground)
        .task(id: model.selectedInboxID) {
            await model.ensureNoteThreadsLoaded()
        }
    }

    private func row(_ note: ThreadNote) -> some View {
        let thread = model.thread(note.threadID)
        let isOpen = selectedThreadID.map { model.members(of: $0).contains(note.threadID) } ?? false
        let isArchived = thread?.folder == .archive
        let sender = thread.map(model.senderName(of:)) ?? note.sender
        let subject = (thread?.subject?.isEmpty == false ? thread?.subject : nil)
            ?? (note.subject?.isEmpty == false ? note.subject : nil)
        let emailSummary: String = {
            switch (sender, subject) {
            case let (s?, subj?) where !s.isEmpty:
                return "\(s) · \(subj)"
            case let (s?, nil) where !s.isEmpty:
                return "\(s) · (no subject)"
            case let (nil, subj?):
                return subj
            default:
                return model.loadingFolders.contains(.archive) ? "Loading archived email…" : "Archived email"
            }
        }()

        return HStack(spacing: 0) {
            if isArchived {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.indigo.opacity(colorScheme == .dark ? 0.7 : 0.6))
                    .frame(width: 3)
                    .padding(.vertical, 10)
                    .padding(.leading, 6)
            }

            VStack(alignment: .leading, spacing: 8) {
                if !note.text.isEmpty {
                    Text(NoteText.linkified(note.text))
                        .font(.callout)
                        .foregroundStyle(Color.primary.opacity(isArchived ? 0.88 : 1))
                        .lineLimit(6)
                        .multilineTextAlignment(.leading)
                }
                if !note.attachments.isEmpty {
                    Label(note.attachments.map(\.filename).joined(separator: ", "), systemImage: "paperclip")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                HStack(spacing: 7) {
                    Image(systemName: isArchived ? "archivebox" : "envelope")
                        .foregroundStyle(isArchived ? AnyShapeStyle(.indigo) : AnyShapeStyle(.secondary))
                    Text(emailSummary)
                        .lineLimit(1)
                    if isArchived {
                        Text("Archived")
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(.indigo)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.indigo.opacity(colorScheme == .dark ? 0.2 : 0.14), in: Capsule())
                            .overlay {
                                Capsule().strokeBorder(Color.indigo.opacity(0.32), lineWidth: 0.75)
                            }
                            .fixedSize()
                    }
                    Spacer(minLength: 8)
                    Text(note.modifiedAt.mailboxStyle).monospacedDigit()
                }
                .font(.system(.caption, design: .rounded))
                .foregroundStyle(.secondary)
            }
            .padding(.leading, isArchived ? 11 : 14)
            .padding(.trailing, 14)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.cardBackground.opacity(isArchived ? 0.72 : 1),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    isOpen
                        ? AnyShapeStyle(.tint.opacity(0.9))
                        : isArchived
                            ? AnyShapeStyle(Color.indigo.opacity(colorScheme == .dark ? 0.26 : 0.22))
                            : AnyShapeStyle(.separator.opacity(0.5)),
                    lineWidth: isOpen ? 1.5 : 0.75
                )
        }
        .softGlow(isArchived ? .indigo : .accentColor, opacity: isOpen ? 0.4 : 0)
        .liftsOnHover()
        .animation(.smooth(duration: 0.3), value: isOpen)
        .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}
