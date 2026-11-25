import SwiftUI

/// Archive, Spam or Trash as a list, newest first, in the same light as the New tab: each email
/// carries its lane's color, and the chips above narrow the list to one lane. The board is for
/// mail you're working through; this is for finding something that already left it, and for
/// rescuing mail from Spam.
struct FolderList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    let folder: Folder
    @Binding var selectedThreadID: String?
    /// Words typed into the filter field.
    @State private var filter = ""
    /// The lane picked from the chips, if any.
    @State private var lane: Column?
    /// True while the list is new (just opened, just loaded, another lane picked), so its rows deal in.
    @State private var dealing = true

    private var isCompact: Bool {
        #if os(iOS)
        sizeClass == .compact
        #else
        false
        #endif
    }

    /// The folder's mail that matches the words typed.
    private var matching: [ThreadSummary] {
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
        let matching = matching
        let shown = lane.map { picked in matching.filter { model.column(of: $0) == picked } } ?? matching
        // Only real lanes get a chip: mail with no lane that has left the board isn't "in Inbox".
        let chips = model.lanes.compactMap { item -> LaneChip? in
            let column = Column.lane(item.id)
            let count = matching.count { model.column(of: $0) == column }
            guard count > 0 || column == lane else { return nil }
            return LaneChip(column: column, info: ColumnInfo(column: column, model: model), count: count)
        }

        VStack(spacing: 0) {
            header(count: loaded?.count)
            if !chips.isEmpty {
                LaneChips(chips: chips, filter: $lane, noun: noun)
            }
            Divider()

            if loaded == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if shown.isEmpty {
                QuietEmptyState(
                    title: filter.isEmpty && lane == nil ? emptyTitle : "No matches",
                    detail: filter.isEmpty && lane == nil ? emptyDetail : "Nothing loaded here matches. Press ⌘K to search the full text of all mail, \(folder.title) included.",
                    systemImage: filter.isEmpty && lane == nil ? folder.systemImage : "magnifyingglass"
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(Array(shown.enumerated()), id: \.element.id) { index, thread in
                            row(thread)
                                .dealsIn(index: index, isActive: dealing)
                                // Mail sent back to Inbox dissolves into light, like mail filed on the board.
                                .transition(reduceMotion ? .opacity : .filed(delayed: false))
                        }
                    }
                    .padding(.horizontal, isCompact ? 12 : 16)
                    .padding(.vertical, isCompact ? 8 : 16)
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
                    .animation(.spring(duration: 0.5, bounce: 0.28), value: shown.map(\.id))
                    // Another folder or lane is another list: its rows are made afresh, so they deal in.
                    .id("\(folder.rawValue) \(lane?.id ?? "")")
                }
                .refreshable { await model.loadFolder(folder) }
            }
        }
        // The header stays at the top whatever is (or isn't) below it.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.canvasBackground)
        // Reloads each time the folder is shown, so it reflects what just happened on the board.
        .task(id: "\(folder.rawValue) \(model.selectedInboxID ?? "")") { await model.loadFolder(folder) }
        .onChange(of: folder) { lane = nil }
        .task(id: "\(folder.rawValue) \(lane?.id ?? "") \(loaded != nil)") {
            dealing = true
            // Nothing to deal until the folder has loaded; stay ready for when it does.
            guard loaded != nil else { return }
            try? await Task.sleep(for: .seconds(0.9))
            dealing = false
        }
    }

    private var noun: String {
        switch folder {
        case .sent: "sent mail"
        case .spam: "spam"
        case .trash: "mail in Trash"
        default: "archived mail"
        }
    }

    private var emptyTitle: String {
        switch folder {
        case .sent: "No sent mail yet"
        case .spam: "No spam"
        case .trash: "Trash is empty"
        default: "Nothing archived yet"
        }
    }

    private var emptyDetail: String {
        switch folder {
        case .sent: "Press ⌘N to write a new message, or R to reply to an open email."
        case .spam: "Mail that Resend or the sorter marks as spam lands here."
        case .trash: "Mail you delete stays here for 30 days."
        default: "Press E on an open email to archive it."
        }
    }

    private func header(count: Int?) -> some View {
        VStack(spacing: 8) {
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
                if !isCompact, (count ?? 0) > 0 || !filter.isEmpty {
                    filterField
                        .frame(maxWidth: 280)
                }
            }
            if isCompact, (count ?? 0) > 0 || !filter.isEmpty {
                filterField
            }
        }
        .padding(.horizontal, isCompact ? 16 : 20)
        .padding(.vertical, 12)
    }

    private var filterField: some View {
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
    }

    private func row(_ thread: ThreadSummary) -> some View {
        let isOpen = selectedThreadID.map { model.members(of: $0).contains(thread.id) } ?? false
        let info = ColumnInfo(column: model.column(of: thread), model: model)
        let sortedOut = folder == .spam && model.decisions[thread.id]?.isSpam == true

        return MailRow(
            thread: thread,
            info: info,
            isOpen: isOpen,
            isCompact: isCompact,
            showsLane: info.lane != nil,
            note: sortedOut ? "Moved by the sorter" : (folder == .sent && !thread.to.isEmpty ? "To \(thread.to.joined(separator: ", "))" : nil),
            noteHelp: sortedOut ? model.decisions[thread.id]?.reason ?? "" : ""
        ) {
            if folder != .sent {
                Button(folder == .spam ? "Not Spam" : "Move to Inbox") {
                    if isOpen { selectedThreadID = nil }
                    Task { await model.unarchive(thread) }
                }
                .controlSize(.small)
                .fixedSize()
            }
        }
        .onTapGesture { selectedThreadID = thread.id }
        .contextMenu { ThreadMenu(thread: thread, source: "folder-\(folder.rawValue)") }
    }
}
