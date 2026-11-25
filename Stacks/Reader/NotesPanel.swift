import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Your private notes on a thread, with an inline composer. Hidden entirely until there's a note
/// or you ask to add one, so it doesn't crowd the email.
struct NotesPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let threadID: String
    @Binding var isAdding: Bool

    @State private var draft = ""
    @State private var pendingFiles: [URL] = []
    @State private var pickingFiles = false
    @State private var isSaving = false
    @State private var preview: URL?
    @FocusState private var draftFocused: Bool

    private var accent: Color {
        colorScheme == .dark ? Color(hex: "#F5B82E") : Color(hex: "#C77D00")
    }

    private var canSave: Bool {
        !isSaving && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingFiles.isEmpty)
    }

    var body: some View {
        let notes = model.notes(for: threadID)

        if !notes.isEmpty || isAdding {
            VStack(alignment: .leading, spacing: 0) {
                if !notes.isEmpty {
                    existingNotesSection(notes)
                }

                if !notes.isEmpty && isAdding {
                    Rectangle()
                        .fill(accent.opacity(colorScheme == .dark ? 0.16 : 0.14))
                        .frame(height: 1)
                }

                if isAdding {
                    composer
                }
            }
            .background {
                ZStack {
                    Color.cardBackground
                    accent.opacity(colorScheme == .dark ? 0.055 : 0.04)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(
                        accent.opacity(isAdding ? (colorScheme == .dark ? 0.42 : 0.38) : (colorScheme == .dark ? 0.22 : 0.2)),
                        lineWidth: 1
                    )
            }
            .shadow(
                color: isAdding ? accent.opacity(colorScheme == .dark ? 0.1 : 0.07) : .clear,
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
            .quickLookPreview($preview)
            .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result {
                    pendingFiles += urls.filter { !pendingFiles.contains($0) }
                }
            }
            .onChange(of: isAdding) { _, adding in
                draftFocused = adding
            }
            .onChange(of: threadID) {
                draft = ""
                pendingFiles = []
            }
            .onAppear {
                if isAdding { draftFocused = true }
            }
        }
    }

    // MARK: - Existing notes

    private func existingNotesSection(_ notes: [ThreadNote]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "note.text")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(accent)
                Text(notes.count == 1 ? "Private note" : "Private notes (\(notes.count))")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if !isAdding {
                    Button {
                        withAnimation(.spring(duration: 0.28, bounce: 0.08)) { isAdding = true }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 10, weight: .bold))
                            Text("Add")
                                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        }
                        .foregroundStyle(accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(accent.opacity(colorScheme == .dark ? 0.16 : 0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(notes.enumerated()), id: \.element.id) { index, note in
                        if index > 0 {
                            Rectangle()
                                .fill(.primary.opacity(colorScheme == .dark ? 0.06 : 0.06))
                                .frame(height: 1)
                        }
                        noteRow(note)
                    }
                }
            }
            .frame(maxHeight: 170)
            .fixedSize(horizontal: false, vertical: notes.count <= 2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func noteRow(_ note: ThreadNote) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                if !note.text.isEmpty {
                    Text(NoteText.linkified(note.text))
                        #if os(iOS)
                        .font(.subheadline)
                        #else
                        .font(.callout)
                        #endif
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Spacer(minLength: 0)
                }

                HStack(spacing: 6) {
                    Text(note.createdAt.mailboxStyle)
                        .font(.system(.caption2, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                    Button("Delete Note", systemImage: "trash", role: .destructive) {
                        model.deleteNote(note)
                    }
                    .labelStyle(.iconOnly)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                    .help("Delete this note and its attachments")
                }
            }

            if !note.attachments.isEmpty {
                FlowRow {
                    ForEach(note.attachments) { attachment in
                        Button {
                            preview = NoteFiles.url(for: attachment)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "paperclip")
                                    .font(.system(size: 10.5, weight: .medium))
                                Text(attachment.filename)
                                    .lineLimit(1)
                            }
                            .font(.system(size: 11.5, weight: .medium, design: .rounded))
                            .foregroundStyle(.primary.opacity(0.85))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(.primary.opacity(colorScheme == .dark ? 0.07 : 0.05), in: Capsule())
                            .overlay {
                                Capsule().strokeBorder(.primary.opacity(0.09), lineWidth: 0.75)
                            }
                        }
                        .buttonStyle(.plain)
                        .help("\(attachment.filename) · \(Int64(attachment.size).formatted(.byteCount(style: .file)))")
                    }
                }
            }
        }
    }

    // MARK: - Composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "note.text")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 24, height: 24)
                    .background(accent.opacity(colorScheme == .dark ? 0.18 : 0.14), in: Circle())

                VStack(alignment: .leading, spacing: 1) {
                    Text("Private note")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                    Text("Only visible to you")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                Button {
                    dismiss()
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
                .accessibilityLabel("Dismiss note composer")
            }

            TextField("Write a note about this email…", text: $draft, axis: .vertical)
                #if os(iOS)
                .font(.subheadline)
                #else
                .font(.callout)
                #endif
                .lineLimit(2...6)
                .textFieldStyle(.plain)
                .focused($draftFocused)
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .background(
                    Color.primary.opacity(colorScheme == .dark ? 0.05 : 0.035),
                    in: RoundedRectangle(cornerRadius: 10)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(
                            draftFocused ? accent.opacity(0.45) : Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.08),
                            lineWidth: 1
                        )
                }

            if !pendingFiles.isEmpty {
                FlowRow {
                    ForEach(pendingFiles, id: \.self) { file in
                        Button {
                            pendingFiles.removeAll { $0 == file }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "paperclip")
                                    .font(.system(size: 10))
                                Text(file.lastPathComponent)
                                    .lineLimit(1)
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .font(.system(size: 11.5, weight: .medium, design: .rounded))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(.primary.opacity(colorScheme == .dark ? 0.08 : 0.05), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Remove \(file.lastPathComponent)")
                    }
                }
            }

            HStack(spacing: 8) {
                Button {
                    pickingFiles = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "paperclip")
                            .font(.system(size: 11.5, weight: .medium))
                        Text("Attach")
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    #if os(iOS)
                    .frame(height: 32)
                    #else
                    .frame(height: 28)
                    #endif
                    .background(.primary.opacity(colorScheme == .dark ? 0.07 : 0.05), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Attach files to this note")

                Spacer(minLength: 8)

                Button("Cancel") { reset() }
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
                    save()
                } label: {
                    HStack(spacing: 5) {
                        if isSaving {
                            ProgressView().controlSize(.mini)
                        }
                        Text("Save Note")
                            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                    }
                    .foregroundStyle(canSave ? (colorScheme == .dark ? Color.black.opacity(0.9) : Color.white) : .secondary)
                    .padding(.horizontal, 14)
                    #if os(iOS)
                    .frame(height: 32)
                    #else
                    .frame(height: 28)
                    #endif
                    .background(
                        canSave ? AnyShapeStyle(accent) : AnyShapeStyle(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06)),
                        in: Capsule()
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSave)
            }
        }
        .padding(14)
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            pendingFiles += files.filter { !pendingFiles.contains($0) }
            return !files.isEmpty
        }
    }

    private func save() {
        guard canSave else { return }
        isSaving = true
        Task {
            await model.addNote(threadID: threadID, text: draft, files: pendingFiles)
            isSaving = false
            reset()
        }
    }

    private func dismiss() {
        draftFocused = false
        withAnimation(.spring(duration: 0.25, bounce: 0.05)) {
            isAdding = false
        }
    }

    private func reset() {
        draft = ""
        pendingFiles = []
        dismiss()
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
