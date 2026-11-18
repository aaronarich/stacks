import SwiftUI

struct BoardView: View {
    @Environment(AppModel.self) private var model
    @Environment(ActionsModel.self) private var actions
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    @State private var selectedThreadID: String?
    @State private var laneEditor: LaneEditor.Mode?
    @State private var showingSettings = false
    @State private var showingPalette = false
    @Environment(ArchiveModel.self) private var archive
    /// An archived (iCloud) message open in the reader, instead of a thread.
    @State private var selectedArchiveID: String?
    /// Cards ticked for merging (⌘-click, or "Select to Merge").
    @State private var mergeSelection: Set<String> = []
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    #endif
    @AppStorage("boardTextScale") private var boardTextScale = 1.0

    var body: some View {
        @Bindable var model = model

        NavigationStack {
            content
                .environment(\.boardTextScale, boardTextScale)
                .navigationTitle(model.selectedInbox?.displayName ?? "Stacks")
                #if os(macOS)
                // With several inboxes the picker already names the open one, so the title would
                // repeat it. (The window keeps its title for the Window menu and Mission Control.)
                .navigationSubtitle(model.inboxes.count > 1 ? "" : model.selectedInbox?.emailAddress ?? "")
                .toolbar(removing: model.inboxes.count > 1 ? .title : nil)
                #endif
                .toolbar { toolbar }
                .onChange(of: model.selectedInboxID) {
                    selectedThreadID = nil
                    mergeSelection = []
                }
                .onChange(of: selectedThreadID) { _, id in
                    if id != nil { selectedArchiveID = nil }
                }
                .task { await archive.refreshCount() }
                .mailShortcuts(
                    isEnabled: selectedThreadID != nil && !showingPalette && laneEditor == nil,
                    archive: archiveSelected,
                    trash: trashSelected,
                    next: { step(1) },
                    previous: { step(-1) }
                )
                .safeAreaInset(edge: .bottom) {
                    if !mergeSelection.isEmpty { mergeBar }
                }
                .inspector(isPresented: Binding(
                    get: { selectedThreadID != nil || selectedArchiveID != nil },
                    set: { if !$0 { closeReader() } }
                )) {
                    if let selectedArchiveID {
                        ArchiveMessageView(id: selectedArchiveID) { closeReader() }
                            .inspectorColumnWidth(min: 800, ideal: 860, max: 1400)
                    } else if let selectedThreadID {
                        ThreadDetailView(threadID: selectedThreadID) {
                            self.selectedThreadID = nil
                        }
                        #if os(iOS)
                        // Swipe left for the next email in the stack, right for the previous one,
                        // like turning pages. Mostly-vertical drags are scrolling and are ignored.
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 30).onEnded { drag in
                                let dx = drag.translation.width, dy = drag.translation.height
                                guard abs(dx) > 80, abs(dx) > abs(dy) * 2 else { return }
                                step(dx < 0 ? 1 : -1)
                            }
                        )
                        #endif
                        .inspectorColumnWidth(min: 800, ideal: 860, max: 1400)
                    }
                }
        }
        .overlay {
            if showingPalette {
                CommandPalette(
                    commands: paletteCommands,
                    threads: model.threads.map(paletteItem(for:)),
                    searchMail: { text in
                        // Live mail and the archive together; the archive never fails the search.
                        async let archived = archive.search(text)
                        let live = try await model.searchMail(text).map(paletteItem(for:))
                        return live + (await archived).map(paletteItem(for:))
                    },
                    smartSearch: { description in
                        let result = try await model.smartSearch(description)
                        var archived: [ArchiveHit] = []
                        for keywords in result.plan.keywordSets {
                            let found = await archive.search(keywords, sender: result.plan.sender, startDate: result.plan.startDate, endDate: result.plan.endDate)
                            archived += found.filter { hit in !archived.contains { $0.id == hit.id } }
                        }
                        return (result.threads.map(paletteItem(for:)) + archived.map(paletteItem(for:)), result.note)
                    },
                    onDismiss: { showingPalette = false }
                )
            }
        }
        #if os(macOS)
        .focusedSceneValue(\.showCommandPalette) { showingPalette.toggle() }
        #else
        // No menu bar on iPhone; iPad keyboards still get ⌘K.
        .background {
            Button("Command Palette") { showingPalette.toggle() }
                .keyboardShortcut("k")
                .hidden()
        }
        #endif
        .sheet(item: $laneEditor) { mode in
            LaneEditor(mode: mode)
        }
        #if os(iOS)
        .sheet(isPresented: $showingSettings) {
            NavigationStack {
                SettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showingSettings = false }
                        }
                    }
            }
        }
        #endif
        .task { await model.refresh() }
        // Look for due dates and events in new mail after each refresh (and in the saved board at launch).
        .task(id: model.lastRefreshed) { await actions.scan(app: model) }
        .onChange(of: model.threads) { Task { await actions.applyAutomatic(app: model) } }
        .onChange(of: actions.requestedThread) { _, ref in
            guard let ref else { return }
            actions.requestedThread = nil
            Task {
                if ref.inboxID != model.selectedInboxID { await model.switchInbox(to: ref.inboxID) }
                selectedThreadID = ref.threadID
            }
        }
        .alert("Reminders & Calendar", isPresented: .init(
            get: { actions.errorMessage != nil },
            set: { if !$0 { actions.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actions.errorMessage ?? "")
        }
        .alert("Something went wrong", isPresented: .init(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert("Inbox sorted", isPresented: .init(
            get: { model.sortSummary != nil },
            set: { if !$0 { model.sortSummary = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.sortSummary ?? "")
        }
    }

    @ViewBuilder
    private var content: some View {
        #if os(iOS)
        if sizeClass == .compact {
            CompactBoard(selectedThreadID: $selectedThreadID, laneEditor: $laneEditor, mergeSelection: $mergeSelection)
        } else {
            columns
        }
        #else
        columns
        #endif
    }

    private var columns: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(model.columns) { column in
                    LaneColumn(column: column, selectedThreadID: $selectedThreadID, laneEditor: $laneEditor, mergeSelection: $mergeSelection)
                }
                Button {
                    laneEditor = .create
                } label: {
                    Label("New Lane", systemImage: "plus")
                        .frame(width: 160, height: 44)
                }
                .buttonStyle(.bordered)
            }
            .padding(16)
        }
        .background(Color.columnBackground.opacity(0.4))
        // Clicking empty board space closes the open email. Cards and buttons handle their own clicks.
        .contentShape(Rectangle())
        .onTapGesture { closeReader() }
        .background {
            // Esc closes the open email (the palette handles Esc itself while it's up).
            // It cancels a merge selection first, if there is one.
            Button("Close Email") {
                if mergeSelection.isEmpty { closeReader() } else { mergeSelection = [] }
            }
            .keyboardShortcut(.cancelAction)
            .disabled((selectedThreadID == nil && selectedArchiveID == nil && mergeSelection.isEmpty) || showingPalette)
            .hidden()
        }
        .refreshable { await model.refresh() }
    }

    /// Shown while cards are ticked for merging.
    private var mergeBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.triangle.merge")
            Text(mergeSelection.count == 1 ? "1 thread selected. Pick another to merge with it." : "\(mergeSelection.count) threads selected")
            Spacer()
            Button("Cancel") { mergeSelection = [] }
            Button("Merge") {
                let ids = Array(mergeSelection)
                mergeSelection = []
                Task { await model.merge(threadIDs: ids) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(mergeSelection.count < 2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    // MARK: Command palette

    /// Actions for the open thread first (they're the likeliest reason to press ⌘K), then the board's.
    private var paletteCommands: [PaletteItem] {
        var items: [PaletteItem] = []

        if let thread = selectedThreadID.flatMap(model.thread) {
            let subject = thread.subject?.isEmpty == false ? thread.subject! : "(no subject)"
            let current = model.column(of: thread)
            for column in model.columns where column != current {
                let info = ColumnInfo(column: column, model: model)
                items.append(PaletteItem(id: "move-\(column.id)", title: "Move to \(info.title)", subtitle: subject, systemImage: "arrow.right.square", keywords: "file lane") {
                    Task { await model.move(threadID: thread.id, to: column) }
                })
            }
            if thread.folder == .archive {
                items.append(PaletteItem(id: "unarchive", title: "Move to Inbox", subtitle: subject, systemImage: "tray.and.arrow.down", keywords: "unarchive restore back board") {
                    Task { await model.unarchive(thread) }
                })
            } else {
                items.append(PaletteItem(id: "archive", title: "Archive", subtitle: subject, systemImage: "archivebox", keywords: "done remove e") {
                    archiveSelected()
                })
            }
            items.append(PaletteItem(id: "trash", title: "Move to Trash", subtitle: subject, systemImage: "trash", keywords: "delete remove bin") {
                trashSelected()
            })
            items.append(PaletteItem(id: "read", title: thread.read ? "Mark as Unread" : "Mark as Read", subtitle: subject, systemImage: thread.read ? "envelope.badge" : "envelope.open") {
                Task { await model.setRead(!thread.read, threadID: thread.id) }
            })
            #if os(macOS)
            if let inboxID = model.selectedInboxID {
                items.append(PaletteItem(id: "pop-out", title: "Open in New Window", subtitle: subject, systemImage: "macwindow.on.rectangle", keywords: "pop out popout detach separate") {
                    openWindow(value: ThreadRef(inboxID: inboxID, threadID: thread.id))
                    selectedThreadID = nil
                })
            }
            #endif
            items.append(PaletteItem(id: "note", title: "Add Note", subtitle: subject, systemImage: "note.text.badge.plus", keywords: "comment annotate attach file") {
                model.noteRequest = thread.id
            })
            if model.mergeCount(for: thread.id) > 1 {
                items.append(PaletteItem(id: "unmerge", title: "Unmerge", subtitle: subject, systemImage: "arrow.triangle.branch", keywords: "split separate") {
                    model.unmerge(threadID: thread.id)
                })
            }
            items.append(PaletteItem(id: "close", title: "Close Email", subtitle: subject, systemImage: "sidebar.trailing", keywords: "hide inspector") {
                selectedThreadID = nil
            })
        }

        items.append(PaletteItem(id: "sort", title: "Sort Inbox", systemImage: "wand.and.sparkles", keywords: "triage ai organize") {
            Task { await model.sortInbox() }
        })
        items.append(PaletteItem(id: "refresh", title: "Refresh", systemImage: "arrow.clockwise", keywords: "reload check new mail") {
            Task { await model.refresh() }
        })
        items.append(PaletteItem(id: "new-lane", title: "New Lane…", systemImage: "rectangle.stack.badge.plus", keywords: "create add column") {
            laneEditor = .create
        })
        for lane in model.lanes {
            items.append(PaletteItem(id: "edit-\(lane.id)", title: "Edit Lane: \(lane.name)", systemImage: "pencil", keywords: "rename color description") {
                laneEditor = .edit(lane)
            })
        }
        for inbox in model.inboxes where inbox.id != model.selectedInboxID {
            items.append(PaletteItem(id: "inbox-\(inbox.id)", title: "Switch to \(inbox.displayName)", subtitle: inbox.emailAddress, systemImage: "tray.2", keywords: "inbox account") {
                Task { await model.switchInbox(to: inbox.id) }
            })
        }
        items.append(PaletteItem(id: "settings", title: "Settings…", systemImage: "gearshape", keywords: "preferences api key") {
            #if os(macOS)
            openSettings()
            #else
            showingSettings = true
            #endif
        })
        return items
    }

    /// E. Already-archived mail stays put.
    private func archiveSelected() {
        guard let thread = selectedThreadID.flatMap(model.thread), thread.folder != .archive else { return }
        selectedThreadID = nil
        Task { await model.archive(threadID: thread.id) }
    }

    /// J/K, →/←, or a swipe: opens the card after (or before) the open one in the same lane.
    /// Stops at either end rather than wrapping. Mail opened from search that isn't on the board
    /// has no stack, so it doesn't move.
    private func step(_ offset: Int) {
        guard let thread = selectedThreadID.flatMap(model.thread) else { return }
        let stack = model.threads(in: model.column(of: thread))
        // A merged group shows as one card, which may be a different member than the one open.
        let group = model.members(of: thread.id)
        guard let index = stack.firstIndex(where: { group.contains($0.id) }) else { return }
        let target = index + offset
        guard stack.indices.contains(target) else { return }
        withAnimation(.snappy) { selectedThreadID = stack[target].id }
    }

    /// Delete.
    private func trashSelected() {
        guard let id = selectedThreadID else { return }
        selectedThreadID = nil
        Task { await model.trash(threadID: id) }
    }

    private func closeReader() {
        selectedThreadID = nil
        selectedArchiveID = nil
    }

    /// A row for a message in the iCloud archive.
    private func paletteItem(for hit: ArchiveHit) -> PaletteItem {
        let sender = EmailAddress(parsing: hit.sender).displayName
        return PaletteItem(
            id: "archive-\(hit.id)",
            title: hit.subject.isEmpty ? "(no subject)" : hit.subject,
            subtitle: "\(sender.isEmpty ? "Unknown sender" : sender) · \(hit.date.formatted(date: .abbreviated, time: .omitted)) · \(hit.snippet)",
            systemImage: hit.hasAttachment ? "paperclip" : "archivebox",
            keywords: "\(hit.sender) \(hit.mailbox) icloud archive",
            badges: [.init(title: "iCloud", color: .blue), .init(title: hit.mailbox, color: .secondary)]
        ) {
            selectedThreadID = nil
            selectedArchiveID = hit.id
        }
    }

    /// A mail row: its lane as a chip, plus "Archived" and a way back for archived mail.
    private func paletteItem(for thread: ThreadSummary) -> PaletteItem {
        let lane = ColumnInfo(column: model.column(of: thread), model: model)
        let archived = thread.folder == .archive
        var badges = [PaletteItem.Badge(title: lane.title, color: lane.color)]
        if archived { badges.append(.init(title: "Archived", color: .indigo)) }

        return PaletteItem(
            id: "thread-\(thread.id)",
            title: thread.subject?.isEmpty == false ? thread.subject! : "(no subject)",
            subtitle: "\(thread.sender?.displayName ?? "Unknown sender") · \(thread.receivedAt.mailboxStyle)",
            systemImage: archived ? "archivebox" : thread.read ? "envelope.open" : "envelope.badge",
            keywords: "\(thread.from ?? "") \(lane.title)",
            badges: badges,
            secondary: archived ? .init(title: "Move to Inbox", systemImage: "tray.and.arrow.down") {
                Task { await model.unarchive(thread) }
            } : nil
        ) {
            model.prepareToOpen(thread)
            selectedThreadID = thread.id
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if model.inboxes.count > 1 {
            ToolbarItem(placement: .navigation) {
                InboxPicker()
            }
        }

        if let progress = model.sortProgress {
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 8) {
                    ProgressView(value: Double(progress.done), total: Double(progress.total))
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                    Text("Sorting \(min(progress.done + 1, progress.total)) of \(progress.total)…")
                        .font(.callout)
                        .monospacedDigit()
                        .fixedSize()
                }
                .padding(.horizontal, 12)
            }
        } else {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await model.sortInbox() }
                } label: {
                    Label("Sort Inbox", systemImage: "wand.and.sparkles")
                }
                .help("Sort Inbox into lanes (⇧⌘S)")
            }
        }

        ToolbarSpacer(.fixed, placement: .primaryAction)

        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                laneEditor = .create
            } label: {
                Label("New Lane", systemImage: "rectangle.stack.badge.plus")
            }

            Button {
                Task { await model.refresh() }
            } label: {
                if model.isRefreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            .disabled(model.isRefreshing)

            #if os(iOS)
            Button {
                showingSettings = true
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
            #endif
        }
    }
}

/// iPhone: one lane at a time. Swipe between lanes or tap a chip.
#if os(iOS)
struct CompactBoard: View {
    @Environment(AppModel.self) private var model
    @Binding var selectedThreadID: String?
    @Binding var laneEditor: LaneEditor.Mode?
    @Binding var mergeSelection: Set<String>
    @State private var current: Column = .inbox

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(model.columns) { column in
                            chip(for: column).id(column.id)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .onChange(of: current) { _, column in
                    withAnimation { proxy.scrollTo(column.id, anchor: .center) }
                }
            }

            TabView(selection: $current) {
                ForEach(model.columns) { column in
                    list(for: column).tag(column)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        }
        .onChange(of: model.columns) { _, columns in
            if !columns.contains(current) { current = .inbox }
        }
    }

    private func chip(for column: Column) -> some View {
        let info = ColumnInfo(column: column, model: model)
        let isCurrent = column == current
        return Button {
            withAnimation { current = column }
        } label: {
            HStack(spacing: 6) {
                Circle().fill(info.color).frame(width: 8, height: 8)
                Text(info.title)
                Text("\(model.threads(in: column).count)")
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline.weight(isCurrent ? .semibold : .regular))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(isCurrent ? AnyShapeStyle(info.color.opacity(0.2)) : AnyShapeStyle(.fill.tertiary), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func list(for column: Column) -> some View {
        List(model.threads(in: column)) { thread in
            ThreadCard(thread: thread, isSelected: thread.id == selectedThreadID, decision: model.decisions[thread.id], isMarked: mergeSelection.contains(thread.id))
                .contentShape(Rectangle())
                .onTapGesture {
                    if mergeSelection.isEmpty {
                        selectedThreadID = thread.id
                    } else {
                        mergeSelection.formSymmetricDifference([thread.id])
                    }
                }
                .contextMenu { ThreadMenu(thread: thread, mergeSelection: $mergeSelection) { selectedThreadID = $0 } }
                .swipeActions(edge: .trailing) {
                    Button("Archive", systemImage: "archivebox") {
                        Task { await model.archive(threadID: thread.id) }
                    }
                    .tint(.indigo)
                }
                .swipeActions(edge: .leading) {
                    Button(thread.read ? "Unread" : "Read", systemImage: thread.read ? "envelope.badge" : "envelope.open") {
                        Task { await model.setRead(!thread.read, threadID: thread.id) }
                    }
                    .tint(.blue)
                }
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
        }
        .listStyle(.plain)
        .overlay {
            if model.threads(in: column).isEmpty {
                ContentUnavailableView("Nothing here", systemImage: "tray")
            }
        }
        .refreshable { await model.refresh() }
    }
}
#endif

/// Display info for a column header or chip.
struct ColumnInfo {
    let title: String
    let color: Color
    let systemImage: String
    let lane: Lane?

    init(column: Column, model: AppModel) {
        switch column {
        case .inbox:
            title = "Inbox"
            color = .secondary
            systemImage = "tray"
            lane = nil
        case .lane(let id):
            let lane = model.lane(id)
            title = lane?.name ?? "Lane"
            color = Color(hex: lane?.colorHex ?? "#8D8D8D")
            systemImage = "square.stack"
            self.lane = lane
        }
    }
}
