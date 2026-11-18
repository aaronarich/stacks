import SwiftUI

/// Archive, Spam or Trash as a plain list, newest first. The board is for mail you're working
/// through; this is for finding something that already left it, and for rescuing mail from Spam.
struct FolderList: View {
    @Environment(AppModel.self) private var model
    let folder: Folder
    @Binding var selectedThreadID: String?
    @State private var filter = ""

    private var shown: [ThreadSummary] {
        let all = model.folderThreads[folder] ?? []
        let words = filter.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return all }
        return all.filter { thread in
            let text = "\(thread.subject ?? "") \(thread.from ?? "") \(model.senderName(of: thread))".lowercased()
            return words.allSatisfy(text.contains)
        }
    }

    var body: some View {
        let loaded = model.folderThreads[folder]
        let shown = shown

        VStack(spacing: 0) {
            header(count: loaded?.count)
            Divider()

            if loaded == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if shown.isEmpty {
                emptyState(
                    title: filter.isEmpty ? emptyTitle : "No matches",
                    detail: filter.isEmpty ? emptyDetail : "Nothing loaded here matches. Press ⌘K to search the full text of all mail, \(folder.title) included.",
                    systemImage: filter.isEmpty ? folder.systemImage : "magnifyingglass"
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(shown) { thread in
                            row(thread)
                                .transition(.blurReplace.combined(with: .scale(0.97)))
                            Divider().padding(.leading, 30)
                        }
                    }
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
                    .animation(.smooth(duration: 0.3), value: shown.map(\.id))
                }
            }
        }
        // The header stays at the top whatever is (or isn't) below it.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.columnBackground.opacity(0.4))
        // Reloads each time the folder is shown, so it reflects what just happened on the board.
        .task(id: "\(folder.rawValue) \(model.selectedInboxID ?? "")") { await model.loadFolder(folder) }
    }

    private var emptyTitle: String {
        switch folder {
        case .spam: "No spam"
        case .trash: "Trash is empty"
        default: "Nothing archived yet"
        }
    }

    private var emptyDetail: String {
        switch folder {
        case .spam: "Mail that Resend or the sorter marks as spam lands here."
        case .trash: "Mail you delete stays here for 30 days."
        default: "Press E on an open email to archive it."
        }
    }

    /// Fills the space under the header, with the message sitting a little above the middle
    /// (dead centre reads as low in a tall window).
    private func emptyState(title: String, detail: String, systemImage: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 64, height: 64)
                .background(.fill.quaternary, in: Circle())
                .padding(.bottom, 4)
            Text(title)
                .font(.system(.title3, design: .rounded, weight: .semibold))
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .offset(y: -40)
    }

    private func header(count: Int?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: folder.systemImage).foregroundStyle(.secondary)
            Text(folder.title).font(.system(.title2, design: .rounded, weight: .bold))
            if let count, count > 0 {
                Text(count >= 200 ? "200+" : "\(count)")
                    .font(.system(.subheadline, design: .rounded, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            if model.loadingFolders.contains(folder), count != nil { ProgressView().controlSize(.small) }
            Spacer()
            // Nothing to filter in an empty folder.
            if (count ?? 0) > 0 || !filter.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary)
                TextField("Filter by sender or subject", text: $filter)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                if !filter.isEmpty {
                    Button("Clear", systemImage: "xmark.circle.fill") { filter = "" }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.fill.tertiary, in: Capsule())
            .frame(maxWidth: 280)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func row(_ thread: ThreadSummary) -> some View {
        let isSelected = thread.id == selectedThreadID
        let lane = ColumnInfo(column: model.column(of: thread), model: model)

        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle()
                .fill(.tint)
                .frame(width: 7, height: 7)
                .opacity(thread.read ? 0 : 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(model.senderName(of: thread))
                        .font(.subheadline.weight(thread.read ? .medium : .bold))
                        .lineLimit(1)
                    if lane.lane != nil {
                        Text(lane.title)
                            .font(.system(.caption2, design: .rounded, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(lane.color.opacity(0.22), in: Capsule())
                    }
                    if folder == .spam, model.decisions[thread.id]?.isSpam == true {
                        Label("Moved by the sorter", systemImage: "wand.and.sparkles")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .help(model.decisions[thread.id]?.reason ?? "")
                    }
                    Spacer(minLength: 8)
                    Text(thread.receivedAt.mailboxStyle)
                        .font(.system(.caption, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Text(thread.subject?.isEmpty == false ? thread.subject! : "(no subject)")
                    .font(.callout)
                    .foregroundStyle(thread.read ? .secondary : .primary)
                    .lineLimit(1)
            }

            Button(folder == .spam ? "Not Spam" : "Move to Inbox") {
                if isSelected { selectedThreadID = nil }
                Task { await model.unarchive(thread) }
            }
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(isSelected ? AnyShapeStyle(.tint.opacity(0.16)) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture { selectedThreadID = thread.id }
        .contextMenu { ThreadMenu(thread: thread) }
    }
}
