import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Your private notes on a thread, with a composer. Hidden entirely until there's a note or
/// you ask to add one, so it doesn't crowd the email.
struct NotesPanel: View {
    @Environment(AppModel.self) private var model
    let threadID: String
    @Binding var isAdding: Bool

    @State private var draft = ""
    @State private var pendingFiles: [URL] = []
    @State private var pickingFiles = false
    @State private var isSaving = false
    @State private var preview: URL?
    @FocusState private var draftFocused: Bool

    var body: some View {
        let notes = model.notes(for: threadID)

        if !notes.isEmpty || isAdding {
            VStack(alignment: .leading, spacing: 8) {
                if !notes.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(notes) { note in
                                noteRow(note)
                            }
                        }
                    }
                    .frame(maxHeight: 170)
                    .fixedSize(horizontal: false, vertical: notes.count <= 2)
                }

                if isAdding {
                    composer
                } else {
                    Button("Add Note", systemImage: "plus") { isAdding = true }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
            }
            #if os(macOS)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            #else
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            #endif
            .background(Color.yellow.opacity(0.08))
            .quickLookPreview($preview)
            .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { pendingFiles += urls.filter { !pendingFiles.contains($0) } }
            }
            .onChange(of: isAdding) { _, adding in
                if adding { draftFocused = true }
            }
            .onAppear {
                if isAdding { draftFocused = true }
            }

            Divider()
        }
    }

    private func noteRow(_ note: ThreadNote) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: "note.text").foregroundStyle(.secondary)
                if !note.text.isEmpty {
                    Text(NoteText.linkified(note.text))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Spacer()
                }
                Text(note.createdAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Delete Note", systemImage: "trash", role: .destructive) {
                    model.deleteNote(note)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Delete this note and its attachments")
            }
            if !note.attachments.isEmpty {
                FlowRow {
                    ForEach(note.attachments) { attachment in
                        Button {
                            preview = NoteFiles.url(for: attachment)
                        } label: {
                            Label(attachment.filename, systemImage: "paperclip")
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("\(attachment.filename) · \(Int64(attachment.size).formatted(.byteCount(style: .file)))")
                    }
                }
                .padding(.leading, 24)
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Write a note. Only you can see it.", text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .textFieldStyle(.roundedBorder)
                .focused($draftFocused)

            if !pendingFiles.isEmpty {
                FlowRow {
                    ForEach(pendingFiles, id: \.self) { file in
                        Button {
                            pendingFiles.removeAll { $0 == file }
                        } label: {
                            Label(file.lastPathComponent, systemImage: "xmark.circle.fill").lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Remove \(file.lastPathComponent)")
                    }
                }
            }

            HStack {
                Button("Attach Files…", systemImage: "paperclip") { pickingFiles = true }
                Spacer()
                Button("Cancel", role: .cancel) { reset() }
                Button("Save Note") {
                    isSaving = true
                    Task {
                        await model.addNote(threadID: threadID, text: draft, files: pendingFiles)
                        isSaving = false
                        reset()
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(isSaving || (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pendingFiles.isEmpty))
            }
            .controlSize(.small)
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            pendingFiles += files.filter { !pendingFiles.contains($0) }
            return !files.isEmpty
        }
    }

    private func reset() {
        draft = ""
        pendingFiles = []
        isAdding = false
    }
}

/// Turns http(s) and mailto URLs inside plain note text into clickable links.
nonisolated enum NoteText {
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func linkified(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        guard let detector = linkDetector else { return result }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in detector.matches(in: text, range: nsRange) {
            guard let url = match.url,
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https", "mailto"].contains(scheme),
                  let stringRange = Range(match.range, in: text),
                  let attributedRange = Range(stringRange, in: result) else { continue }
            result[attributedRange].link = url
            result[attributedRange].underlineStyle = .single
        }
        return result
    }
}

/// Lays chips out left to right, wrapping onto new lines.
private struct FlowRow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: proposal.width ?? rows.width, height: rows.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(subviews, width: bounds.width)
        for (subview, origin) in zip(subviews, rows.origins) {
            subview.place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                proposal: ProposedViewSize(width: min(subview.sizeThatFits(.unspecified).width, bounds.width), height: nil)
            )
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (origins: [CGPoint], width: CGFloat, height: CGFloat) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            size.width = min(size.width, width)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (origins, widest, y + rowHeight)
    }
}
