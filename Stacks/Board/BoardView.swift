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
    /// Archive, Spam or Trash when one of them is being browsed instead of the board.
    @State private var place: Place = UserDefaults.standard.bool(forKey: AppModel.alwaysOpenToNewKey) ? .new : .board

    /// What the window is showing: the board, one of the collected views, drafts, or a folder.
    private enum Place: Hashable {
        case board, new, notes, todos, analytics, drafts, folder(Folder)

        static let all: [Place] = [.board, .new, .notes, .todos, .analytics, .folder(.sent), .drafts, .folder(.archive), .folder(.spam), .folder(.trash)]

        var title: String {
            switch self {
            case .board: "Board"
            case .new: "New"
            case .notes: "Notes"
            case .todos: "To-Dos"
            case .analytics: "Analytics"
            case .drafts: "Drafts"
            case .folder(let folder): folder.title
            }
        }

        var systemImage: String {
            switch self {
            case .board: "rectangle.split.3x1"
            case .new: "envelope.badge"
            case .notes: "note.text"
            case .todos: "checklist"
            case .analytics: "chart.bar.xaxis"
            case .drafts: "doc.text"
            case .folder(let folder): folder.systemImage
            }
        }
    }

    private var mailbox: Folder? {
        if case .folder(let folder) = place { folder } else { nil }
    }
    /// Whether the reader is showing. Follows the selection, but with an animation, so the
    /// reader slides in and out.
    @State private var readerOpen = false
    /// What the reader shows. Kept after the selection clears so the email stays visible while
    /// the reader slides shut, instead of blanking first.
    @State private var readerItem: ReaderItem?
    #if os(iOS)
    /// Bumped each time the iOS reader opens so `ThreadPager` always starts fresh on the tapped email.
    @State private var readerSessionID = UUID()
    #endif

    private enum ReaderItem: Hashable {
        case thread(String), archive(String)
    }

    private struct ScanSchedule: Equatable {
        let refreshed: Date?
        let isActive: Bool
    }

    private var openItem: ReaderItem? {
        if let selectedArchiveID { .archive(selectedArchiveID) } else { selectedThreadID.map(ReaderItem.thread) }
    }
    /// Cards picked for bulk actions (⌘-click, ⇧-click for a range, or "Select" in a card's menu).
    @State private var selection: Set<String> = []
    /// Live keyword filter on the Board view so related threads across stacks can be viewed and acted on together.
    @State private var boardFilter = ""
    @State private var hideEmptyFilteredColumns = true
    @FocusState private var boardFilterFocused: Bool
    /// The New tab's list as it's showing, top to bottom, so J, K and a swipe can step through it.
    @State private var newMailOrder: [String] = []
    /// Where cards and lanes are on the board, for the comets that fly between them.
    @State private var flights = BoardFlights()
    /// Comets in the air: mail on its way to the lane it was just filed into.
    @State private var comets: [Comet] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    #endif
    @AppStorage("boardTextScale") private var boardTextScale = 1.0
    @AppStorage(AppModel.alwaysOpenToNewKey) private var alwaysOpenToNew = false
    /// Tracks whether the app actually went to the background so brief `.inactive` transitions
    /// (Control Center, Notification Center, Face ID) don't jump away from what you're reading.
    @State private var wasInBackground = false

    var body: some View {
        @Bindable var model = model

        NavigationStack {
            content
                .environment(\.boardTextScale, boardTextScale)
                #if os(iOS)
                // On compact iPhone, leave the center title empty so the top-left view picker has
                // room to show the current view's label cleanly.
                .navigationTitle(sizeClass == .compact ? "" : (model.isUnified ? "All Inboxes" : (model.selectedInbox?.displayName ?? "Stacks")))
                // A large title costs a phone a fifth of its screen, and it was being drawn over
                // the open email's subject.
                .navigationBarTitleDisplayMode(.inline)
                #else
                .navigationTitle(model.isUnified ? "All Inboxes" : (model.selectedInbox?.displayName ?? "Stacks"))
                #endif
                #if os(macOS)
                // The top bar carries the inbox anchor on the left; the window keeps its title for
                // the Window menu and Mission Control. Hide the system toolbar backing so the deep
                // canvas extends seamlessly into the titlebar.
                .toolbar(removing: .title)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                #endif
                .toolbar { toolbar }
                .onChange(of: place) {
                    closeReader()
                    selection = []
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        wasInBackground = true
                    } else if phase == .active, wasInBackground {
                        wasInBackground = false
                        #if os(iOS)
                        let launchedByQuickAction = QuickActionRouter.shared.pendingAction != nil || QuickActionRouter.shared.handledRecently
                        #else
                        let launchedByQuickAction = false
                        #endif
                        let openedFromExternal = OTPNotifier.shared.pendingThreadTap != nil
                            || OTPNotifier.shared.handledTapRecently
                            || actions.handledDeepLinkRecently
                        if alwaysOpenToNew, !launchedByQuickAction, !openedFromExternal, !showingSettings,
                           model.composeRequest == nil, actions.requestedThread == nil,
                           selectedThreadID == nil, selectedArchiveID == nil {
                            place = .new
                        }
                    }
                }
                #if os(iOS)
                .onChange(of: QuickActionRouter.shared.pendingAction, initial: true) { _, action in
                    guard let action else { return }
                    QuickActionRouter.shared.pendingAction = nil
                    showingSettings = false
                    showingPalette = false
                    closeReader()
                    switch action {
                    case .new: place = .new
                    case .board: place = .board
                    case .notes: place = .notes
                    case .todos: place = .todos
                    }
                }
                #endif
                .onChange(of: model.selectedInboxID) {
                    if !OTPNotifier.shared.handledTapRecently && !actions.handledDeepLinkRecently {
                        selectedThreadID = nil
                    }
                    selection = []
                    boardFilter = ""
                }
                .onChange(of: selectedThreadID) { _, id in
                    if id != nil { selectedArchiveID = nil }
                }
                .onChange(of: openItem) { _, item in
                    if let item { readerItem = item }
                    #if os(macOS)
                    withAnimation(reduceMotion ? .easeOut(duration: 0.18) : .spring(duration: 0.28, bounce: 0)) {
                        readerOpen = item != nil
                    }
                    #else
                    // Let UIKit's native 120Hz sheet/inspector transition drive the presentation
                    // without a competing SwiftUI spring animation.
                    if item != nil, !readerOpen {
                        readerSessionID = UUID()
                    }
                    readerOpen = item != nil
                    #endif
                }
                .task {
                    await runStartupTasks()
                }
                .mailShortcuts(
                    isEnabled: (selectedThreadID != nil || !selection.isEmpty || !boardFilterWords.isEmpty)
                        && !boardFilterFocused && !showingPalette && laneEditor == nil && model.composeRequest == nil,
                    archive: archiveSelected,
                    trash: trashSelected,
                    spam: spamSelected,
                    next: { step(1) },
                    previous: { step(-1) },
                    reply: selectedThreadID.map { id in { model.replyRequest = ReplyRequest(threadID: id, kind: .reply) } },
                    replyAll: selectedThreadID.map { id in { model.replyRequest = ReplyRequest(threadID: id, kind: .replyAll) } },
                    forward: selectedThreadID.map { id in { model.replyRequest = ReplyRequest(threadID: id, kind: .forward) } },
                    refresh: {
                        Task {
                            await model.refreshAndSort()
                            await actions.syncReminders(force: true)
                        }
                    },
                    selectAll: selectAllAction,
                    dismiss: dismissAction
                )
                .safeAreaInset(edge: .bottom) {
                    softlyAppearing(selectionBar, when: !selection.isEmpty)
                }
                #if os(iOS)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if case .offline = model.connectivityStatus {
                        Button {
                            Task { await model.retryConnection() }
                        } label: {
                            HStack(spacing: 7) {
                                if model.isRefreshing {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "wifi.slash")
                                        .font(.caption.weight(.semibold))
                                }
                                Text(model.isRefreshing ? "Reconnecting…" : "Offline · Tap to retry")
                                    .font(.system(.caption, design: .rounded, weight: .semibold))
                            }
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                            .overlay { Capsule().strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.75) }
                        }
                        .buttonStyle(.plain)
                        .disabled(model.isRefreshing)
                        .padding(.vertical, 6)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .animation(.smooth(duration: 0.25), value: model.connectivityStatus.showsIndicator)
                #endif
                #if os(macOS)
                // Overlay drawer over the board and its edge beacons rather than `.inspector`, so
                // opening an email covers off-screen beacons cleanly and keeps the top bar centered.
                .overlay { macReaderDrawer }
                #else
                .overlay(alignment: .bottomLeading) {
                    if sizeClass == .compact, model.inboxes.count > 1, selection.isEmpty {
                        InboxPicker(isFloating: true)
                            .padding(.leading, 16)
                            .padding(.bottom, 12)
                            .ignoresSafeArea(.keyboard, edges: .bottom)
                            .transition(.scale(scale: 0.9).combined(with: .opacity))
                    }
                }
                .animation(.smooth(duration: 0.25), value: selection.isEmpty)
                .inspector(isPresented: Binding(
                    get: { readerOpen },
                    set: { if !$0 { closeReader() } }
                )) {
                    // Prefer the live `openItem` when opening so the sheet never flashes `nil`
                    // or the previously closed email while `onChange(of: openItem)` catches up.
                    // Fall back to `readerItem` only while closing (`openItem == nil`).
                    Group {
                        switch openItem ?? readerItem {
                        case nil:
                            EmptyView()
                        case .archive(let id):
                            ArchiveMessageView(id: id) { closeReader() }
                        case .thread(let id):
                            threadReader(id)
                        }
                    }
                    .inspectorColumnWidth(min: 440, ideal: 680, max: 1100)
                    .presentationCornerRadius(24)
                }
                #endif
        }
        #if os(macOS)
        .overlay(alignment: .bottom) {
            StatusToastOverlay(message: model.statusToast)
        }
        #endif
        .overlay {
            if showingPalette {
                CommandPalette(
                    commands: paletteCommands,
                    threads: model.threads.map(paletteItem(for:)),
                    searchMail: { text in
                        guard FeatureFlags.icloudArchive else {
                            return (try? await model.searchMail(text))?.map(paletteItem(for:)) ?? []
                        }
                        // Live mail and the archive together. Neither fails the other: if Resend's
                        // search errors, what the archive found still shows.
                        async let archived = archive.search(text)
                        let live = (try? await model.searchMail(text))?.map(paletteItem(for:)) ?? []
                        return live + (await archived).map(paletteItem(for:))
                    },
                    smartSearch: { description in
                        let result = try await model.smartSearch(description)
                        guard FeatureFlags.icloudArchive else {
                            return (result.threads.map(paletteItem(for:)), result.note)
                        }
                        var archived: [ArchiveHit] = []
                        for keywords in result.plan.keywordSets {
                            let found = await archive.search(keywords, sender: result.plan.sender, startDate: result.plan.startDate, endDate: result.plan.endDate)
                            archived += found.filter { hit in !archived.contains { $0.id == hit.id } }
                        }
                        return (result.threads.map(paletteItem(for:)) + archived.map(paletteItem(for:)), result.note)
                    },
                    onDismiss: { showingPalette = false }
                )
                // The palette animates its own entrance (panel and dimming move differently); it leaves by fading.
                .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .animation(.smooth(duration: 0.25), value: showingPalette)
        #if os(macOS)
        .focusedSceneValue(\.showCommandPalette) { showingPalette.toggle() }
        .focusedSceneValue(\.laneEditor, $laneEditor)
        .background {
            Button("Filter Board") {
                if place != .board { place = .board }
                boardFilterFocused = true
            }
            .keyboardShortcut("f")
            .hidden()
        }
        #else
        // No menu bar on iPhone; iPad keyboards still get ⌘K and ⌘N.
        .background {
            Group {
                Button("New Message") { model.openNewCompose() }
                    .keyboardShortcut("n")
                Button("Command Palette") { showingPalette.toggle() }
                    .keyboardShortcut("k")
                Button("Refresh") { Task { await model.refreshAndSort() } }
                    .keyboardShortcut("r")
                Button("Sort Inbox") { Task { await model.sortInbox() } }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(model.sortProgress != nil)
            }
            .hidden()
        }
        #endif
        .sheet(item: $laneEditor) { mode in
            LaneEditor(mode: mode)
        }
        .sheet(item: $model.composeRequest) { seed in
            ComposeSheet(seed: seed, defaultInboxID: model.composeDefaultInboxID ?? "")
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
        .task { await model.refreshIfStale(minimumAge: 15) }
        // Look for due dates and events in new mail after each refresh while active; cancel on background.
        .task(id: ScanSchedule(refreshed: model.lastRefreshed, isActive: scenePhase == .active)) {
            guard scenePhase == .active else { return }
            await actions.scan(app: model)
        }
        .onChange(of: model.threads) {
            // Mail that left the board some other way (a refresh, another device) can't be acted on.
            if !selection.isEmpty { selection.formIntersection(model.threads.map(\.id)) }
            actions.pruneStaleSuggestions(app: model)
            Task { await actions.applyAutomatic(app: model) }
        }
        .onChange(of: actions.requestedThread, initial: true) { _, ref in
            guard let ref else { return }
            actions.requestedThread = nil
            Task {
                await model.prepareThreadForViewing(inboxID: ref.inboxID, threadID: ref.threadID)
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
        .alertDismissesWithKeys(isShowing: actions.errorMessage != nil || model.errorMessage != nil || model.sortSummary != nil) {
            // Only one shows at a time; clear whichever is up.
            if actions.errorMessage != nil { actions.errorMessage = nil }
            else if model.errorMessage != nil { model.errorMessage = nil }
            else { model.sortSummary = nil }
        }
    }

    @ViewBuilder
    private var content: some View {
        #if os(iOS)
        if sizeClass == .compact, place == .board || place == .new {
            CompactBoard(
                isShowingNew: Binding(
                    get: { place == .new },
                    set: { place = $0 ? .new : .board }
                ),
                selectedThreadID: $selectedThreadID,
                laneEditor: $laneEditor,
                selection: $selection,
                newMailOrder: $newMailOrder
            )
        } else {
            standardContent
        }
        #else
        standardContent
        #endif
    }

    @ViewBuilder
    private var standardContent: some View {
        switch place {
        case .board: columns
        case .new: NewMailList(selectedThreadID: $selectedThreadID, order: $newMailOrder)
        case .notes: NotesList(selectedThreadID: $selectedThreadID)
        case .todos: TodoBoard(selectedThreadID: $selectedThreadID)
        case .analytics: AnalyticsView()
        case .drafts: DraftsList()
        case .folder(let folder): FolderList(folder: folder, selectedThreadID: $selectedThreadID)
        }
    }

    private var boardFilterWords: [String] {
        boardFilter
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
    }

    private func matchesBoardFilter(_ thread: ThreadSummary, columnTitle: String, words: [String]) -> Bool {
        guard !words.isEmpty else { return true }
        let cachedSnippet = model.readyEmails(in: thread.id)?
            .map { "\($0.subject ?? "") \($0.snippet)" }
            .joined(separator: " ") ?? ""
        let haystack = "\(thread.subject ?? "") \(model.senderName(of: thread)) \(thread.from ?? "") \(thread.to.joined(separator: " ")) \(columnTitle) \(cachedSnippet)".lowercased()
        return words.allSatisfy(haystack.contains)
    }

    private var columns: some View {
        let allColumns = model.boardColumns
        let words = boardFilterWords
        let isFiltering = !words.isEmpty

        let filteredByColumn: [Column: (shown: [ThreadSummary], total: Int)] = Dictionary(
            uniqueKeysWithValues: allColumns.map { column in
                let all = model.threads(in: column)
                guard isFiltering else { return (column, (all, all.count)) }
                let title = ColumnInfo(column: column, model: model).title
                let matching = all.filter { matchesBoardFilter($0, columnTitle: title, words: words) }
                return (column, (matching, all.count))
            }
        )

        let matchingColumns = allColumns.filter { !(filteredByColumn[$0]?.shown.isEmpty ?? true) }
        let visibleColumns = (isFiltering && hideEmptyFilteredColumns) ? matchingColumns : allColumns
        var seenMatches = Set<String>()
        let allMatchingIDs = allColumns
            .flatMap { filteredByColumn[$0]?.shown ?? [] }
            .map(\.id)
            .filter { seenMatches.insert($0).inserted }
        let emptyColumnCount = allColumns.count - matchingColumns.count

        return VStack(spacing: 0) {
            boardFilterBar(
                isFiltering: isFiltering,
                matchCount: allMatchingIDs.count,
                matchingStackCount: matchingColumns.count,
                matchingIDs: allMatchingIDs,
                emptyColumnCount: emptyColumnCount
            )

            if isFiltering && allMatchingIDs.isEmpty {
                ContentUnavailableView {
                    Label("No matching emails", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("Nothing on the board matches “\(boardFilter.trimmingCharacters(in: .whitespacesAndNewlines))”.")
                } actions: {
                    Button("Clear Filter") { boardFilter = "" }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scroller in
                    ScrollView(.horizontal) {
                        HStack(alignment: .top, spacing: 14) {
                            ForEach(visibleColumns) { column in
                                let entry = filteredByColumn[column]
                                LaneColumn(
                                    column: column,
                                    selectedThreadID: $selectedThreadID,
                                    laneEditor: $laneEditor,
                                    selection: $selection,
                                    flights: flights,
                                    filteredThreads: isFiltering ? (entry?.shown ?? []) : nil,
                                    totalThreadCount: isFiltering ? entry?.total : nil
                                )
                                .reportsLaneFrame(column)
                                .id(column.id)
                                .transition(reduceMotion ? .opacity : .scale(scale: 0.95).combined(with: .opacity))
                            }
                            if !isFiltering {
                                Button {
                                    laneEditor = .create
                                } label: {
                                    Label("New Lane", systemImage: "plus")
                                        .frame(width: 160, height: 44)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .animation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.45, bounce: 0.14), value: visibleColumns)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 16)
                        .coordinateSpace(.named("board"))
                        // Mail that's filed crosses the board as a point of light, over the lanes.
                        .overlay {
                            ZStack {
                                ForEach(comets) { CometView(comet: $0) }
                            }
                            .allowsHitTesting(false)
                        }
                    }
                    // Lanes with unread mail that are scrolled out of view show as beacons on that edge.
                    .laneBeacons(isFiltering ? [] : beaconItems) { id in
                        withAnimation(.spring(duration: 0.5, bounce: 0.15)) { scroller.scrollTo(id, anchor: .center) }
                    }
                }
            }
        }
        .onChange(of: placements) { old, new in launchComets(from: old, to: new) }
        .background(Color.canvasBackground)
        // Clicking empty board space closes the open email. Cards and buttons handle their own clicks.
        .contentShape(Rectangle())
        .onTapGesture {
            boardFilterFocused = false
            closeReader()
        }
        .refreshable { await model.refresh() }
    }

    private func boardFilterBar(
        isFiltering: Bool,
        matchCount: Int,
        matchingStackCount: Int,
        matchingIDs: [String],
        emptyColumnCount: Int
    ) -> some View {
        let matchSet = Set(matchingIDs)
        let allSelected = !matchSet.isEmpty && matchSet.isSubset(of: selection)

        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isFiltering ? Color.accentColor : .secondary)
                TextField("Filter board by keyword, sender, or subject…", text: $boardFilter)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .autocorrectionDisabled()
                    .focused($boardFilterFocused)
                    #if os(macOS)
                    .onExitCommand {
                        if !boardFilter.isEmpty { boardFilter = "" }
                        boardFilterFocused = false
                    }
                    #endif
                if !boardFilter.isEmpty {
                    Button {
                        boardFilter = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear filter (Esc)")
                } else if !boardFilterFocused {
                    #if os(macOS)
                    Text("⌘F")
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.tertiary)
                    #endif
                }
            }
            .padding(.horizontal, 11)
            .frame(height: 30)
            .frame(maxWidth: 320)
            .background(
                .primary.opacity(isFiltering || boardFilterFocused
                    ? (colorScheme == .dark ? 0.09 : 0.07)
                    : (colorScheme == .dark ? 0.05 : 0.04)),
                in: Capsule()
            )
            .overlay {
                Capsule().strokeBorder(
                    isFiltering || boardFilterFocused ? Color.accentColor.opacity(0.45) : .primary.opacity(0.08),
                    lineWidth: 0.75
                )
            }

            if isFiltering {
                Text(matchCount == 0
                     ? "No matches"
                     : "\(matchCount) \(matchCount == 1 ? "match" : "matches") across \(matchingStackCount) \(matchingStackCount == 1 ? "stack" : "stacks")")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()

                if matchCount > 0 {
                    Button {
                        if allSelected {
                            selection.subtract(matchSet)
                        } else {
                            selection.formUnion(matchSet)
                        }
                    } label: {
                        Label(allSelected ? "Deselect Matches" : "Select All Matches", systemImage: allSelected ? "circle" : "checkmark.circle")
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Select every matching card across stacks to merge, move, or archive them together")
                }

                if emptyColumnCount > 0 {
                    Button {
                        withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.35, bounce: 0.14)) {
                            hideEmptyFilteredColumns.toggle()
                        }
                    } label: {
                        Label(
                            hideEmptyFilteredColumns ? "Show \(emptyColumnCount) Empty" : "Hide Empty",
                            systemImage: hideEmptyFilteredColumns ? "eye" : "eye.slash"
                        )
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 2)
        .animation(.smooth(duration: 0.2), value: isFiltering)
    }

    /// Slides a bar up from the bottom edge and fades it, rather than popping it in.
    private func softlyAppearing(_ bar: some View, when shown: Bool) -> some View {
        ZStack {
            if shown { bar.transition(.move(edge: .bottom).combined(with: .opacity)) }
        }
        .animation(.smooth(duration: 0.3), value: shown)
    }

    private var beaconItems: [LaneBeaconItem] {
        model.boardColumns.map { column in
            let info = ColumnInfo(column: column, model: model)
            return LaneBeaconItem(id: column.id, title: info.title, color: info.color, unread: model.threads(in: column).count { !$0.read })
        }
    }

    /// Which lane each card on the board is in, by thread ID.
    private var placements: [String: String] {
        var lanes: [String: String] = [:]
        for column in model.columns {
            for thread in model.threads(in: column) { lanes[thread.id] = column.id }
        }
        return lanes
    }

    /// Sends a comet for each card that changed lanes, from where the card was to the top of
    /// its new lane. Cards a drag carried there don't get one.
    private func launchComets(from old: [String: String], to new: [String: String]) {
        let carried = flights.carried
        // Cleared a little later, not now: the lanes still have to read it as they redraw.
        Task {
            try? await Task.sleep(for: .seconds(1))
            flights.carried.subtract(carried)
            flights.cards = flights.cards.filter { new[$0.key] != nil }
        }
        guard !reduceMotion else { return }

        var launched: [Comet] = []
        for (id, laneID) in new {
            guard let was = old[id], was != laneID, !carried.contains(id) else { continue }
            guard let target = flights.lanes[laneID], let source = flights.lanes[was] else { continue }
            // The card's own last position if it was on screen in its old lane; otherwise the top of that lane.
            let card = flights.cards[id].flatMap { $0.intersects(source) ? $0 : nil }
            let from = card.map { CGPoint(x: $0.midX, y: $0.midY) } ?? CGPoint(x: source.midX, y: source.minY + 80)
            let column = model.columns.first { $0.id == laneID } ?? .inbox
            launched.append(Comet(from: from, to: CGPoint(x: target.midX, y: target.minY + 80), color: ColumnInfo(column: column, model: model).color))
            // A big move is a shower, not a storm.
            if launched.count == 8 { break }
        }
        guard !launched.isEmpty else { return }
        comets += launched
        let ids = Set(launched.map(\.id))
        Task {
            try? await Task.sleep(for: .seconds(CometView.duration + 0.3))
            comets.removeAll { ids.contains($0.id) }
        }
    }

    /// Shown while cards are picked. Labels collapse to icons when the window is too narrow for them.
    private var selectionBar: some View {
        HStack(spacing: 12) {
            Text("\(selection.count) selected")
                .font(.system(.callout, design: .rounded, weight: .semibold))
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(selection.count)))
                .animation(.snappy, value: selection.count)
                .fixedSize()
            Spacer(minLength: 8)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { SelectionActions(selection: $selection, onRemove: closeReaderIfOpen) }
                    .labelStyle(.titleAndIcon)
                HStack(spacing: 8) { SelectionActions(selection: $selection, onRemove: closeReaderIfOpen) }
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.bordered)
            .menuStyle(.button)
            Button("Cancel") { selection = [] }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    #if os(macOS)
    /// Floating right-side overlay drawer for the open email. Covers the board and any trailing
    /// edge beacons instead of pushing them aside, and leaves the centered top bar in place.
    /// `GeometryReader` lives outside the conditional so the drawer's exact width is known on
    /// frame 0 and the entire surface slides in as one rigid piece with no secondary layout jump.
    @ViewBuilder
    private var macReaderDrawer: some View {
        GeometryReader { proxy in
            let maxAvailable = max(proxy.size.width - 24, 360)
            let width = min(max(proxy.size.width * 0.64, 580), min(920, maxAvailable))

            ZStack(alignment: .trailing) {
                if readerOpen {
                    Color.black
                        .opacity(colorScheme == .dark ? 0.36 : 0.12)
                        .contentShape(Rectangle())
                        .onTapGesture { closeReader() }
                        .transition(.opacity)
                }

                if readerOpen, let readerItem {
                    Group {
                        switch readerItem {
                        case .archive(let id):
                            ArchiveMessageView(id: id) { closeReader() }
                        case .thread(let id):
                            threadReader(id)
                        }
                    }
                    .frame(width: width)
                    .frame(maxHeight: .infinity)
                    .background(Color.readerSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16)
                            .strokeBorder(
                                colorScheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.09),
                                lineWidth: 1
                            )
                    }
                    .shadow(
                        color: .black.opacity(colorScheme == .dark ? 0.65 : 0.18),
                        radius: 28,
                        x: -8,
                        y: 10
                    )
                    .padding(.top, 4)
                    .padding(.trailing, 12)
                    .padding(.bottom, 12)
                    .transition(reduceMotion ? .opacity : .offset(x: width + 24))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    #endif

    /// The open email. On iPhone and iPad it's one page among its stack's emails, so you can
    /// drag sideways to the next or previous one and see it coming before you let go.
    @ViewBuilder
    private func threadReader(_ id: String) -> some View {
        #if os(iOS)
        let pages = pages(around: id)
        ThreadPager(
            ids: pages.ids,
            current: pages.current,
            onSelect: { selectedThreadID = $0 },
            onArchive: archiveSelected,
            onTrash: trashSelected,
            onSpam: spamSelected,
            onClose: { selectedThreadID = nil }
        )
        .id(readerSessionID)
        #else
        ThreadDetailView(threadID: id, onArchive: archiveSelected) {
            self.selectedThreadID = nil
        }
        #endif
    }

    #if os(iOS)
    /// The cards of the open email's stack, and which of them is the open one (a merged group
    /// is one card, which may be a different member than the thread that's open).
    private func pages(around id: String) -> (ids: [String], current: String) {
        guard let thread = model.thread(id) else { return ([id], id) }
        var seen = Set<String>()
        let cards = stack(around: thread).map(\.id).filter { seen.insert($0).inserted }
        let group = model.members(of: id)
        guard let card = cards.first(where: group.contains) else { return ([id], id) }
        return (cards, card)
    }
    #endif

    /// ⌘A only means "pick cards" on the board itself, with nothing over it.
    private var selectAllAction: (() -> Void)? {
        guard place == .board, !showingPalette, laneEditor == nil else { return nil }
        return selectAllCards
    }

    /// Esc clears picked cards first, then closes the open email, then clears an active board filter.
    private var dismissAction: (() -> Void)? {
        guard !showingPalette, laneEditor == nil,
              selectedThreadID != nil || selectedArchiveID != nil || !selection.isEmpty || !boardFilterWords.isEmpty else { return nil }
        return {
            if !selection.isEmpty {
                selection = []
            } else if selectedThreadID != nil || selectedArchiveID != nil {
                closeReader()
            } else {
                boardFilter = ""
            }
        }
    }

    /// ⌘A. When filtering the board, picks all matching cards across stacks. Otherwise picks
    /// every card in the lane you're working in; pressed again, every card on the board.
    private func selectAllCards() {
        let words = boardFilterWords
        if !words.isEmpty {
            let matching = model.boardColumns.flatMap { column in
                let title = ColumnInfo(column: column, model: model).title
                return model.threads(in: column).filter { matchesBoardFilter($0, columnTitle: title, words: words) }
            }
            selection = Set(matching.map(\.id))
            return
        }
        if let thread = (selection.first ?? selectedThreadID).flatMap(model.thread), thread.folder == .inbox {
            let lane = Set(model.threads(in: model.column(of: thread)).map(\.id))
            if !lane.isSubset(of: selection) {
                selection.formUnion(lane)
                return
            }
        }
        selection = Set(model.columns.flatMap { model.threads(in: $0).map(\.id) })
    }

    /// The reader closes when the open email is one of the cards leaving the board.
    private func closeReaderIfOpen(among ids: [String]) {
        guard let open = selectedThreadID, ids.contains(where: { model.members(of: $0).contains(open) }) else { return }
        selectedThreadID = nil
    }

    /// With cards picked, E, ! and Delete act on them rather than on the open email. Returns
    /// whether it did.
    private func actOnSelection(_ work: @escaping ([String]) async -> Void) -> Bool {
        guard !selection.isEmpty else { return false }
        let ids = Array(selection)
        selection = []
        closeReaderIfOpen(among: ids)
        Task { await work(ids) }
        return true
    }

    // MARK: Command palette

    /// Actions for the open thread first (they're the likeliest reason to press ⌘K), then the board's.
    private var paletteCommands: [PaletteItem] {
        var items: [PaletteItem] = []

        if let thread = selectedThreadID.flatMap(model.thread) {
            let subject = thread.subject?.isEmpty == false ? thread.subject! : "(no subject)"
            items.append(PaletteItem(id: "reply", title: "Reply", subtitle: subject, systemImage: "arrowshape.turn.up.left", keywords: "respond answer write r") {
                model.replyRequest = ReplyRequest(threadID: thread.id, kind: .reply)
            })
            items.append(PaletteItem(id: "reply-all", title: "Reply All", subtitle: subject, systemImage: "arrowshape.turn.up.left.2", keywords: "respond everyone answer") {
                model.replyRequest = ReplyRequest(threadID: thread.id, kind: .replyAll)
            })
            items.append(PaletteItem(id: "forward", title: "Forward", subtitle: subject, systemImage: "arrowshape.turn.up.right", keywords: "send share pass f") {
                model.replyRequest = ReplyRequest(threadID: thread.id, kind: .forward)
            })
            let current = model.column(of: thread)
            for column in model.columns where column != current {
                let info = ColumnInfo(column: column, model: model)
                items.append(PaletteItem(id: "move-\(column.id)", title: "Move to \(info.title)", subtitle: subject, systemImage: "arrow.right.square", keywords: "file lane") {
                    Task { await model.move(threadID: thread.id, to: column) }
                })
            }
            if thread.folder != .inbox && thread.folder != .sent {
                items.append(PaletteItem(id: "unarchive", title: thread.folder == .spam ? "Not Spam" : "Move to Inbox", subtitle: subject, systemImage: "tray.and.arrow.down", keywords: "unarchive restore back board rescue") {
                    restoreSelected()
                })
            }
            if thread.folder != .archive {
                items.append(PaletteItem(id: "archive", title: "Archive", subtitle: subject, systemImage: "archivebox", keywords: "done remove e") {
                    archiveSelected()
                })
            }
            if thread.folder != .spam {
                items.append(PaletteItem(id: "spam", title: "Mark as Spam", subtitle: subject, systemImage: "xmark.bin", keywords: "junk block report !") {
                    spamSelected()
                })
            }
            if thread.folder != .trash {
                items.append(PaletteItem(id: "trash", title: "Move to Trash", subtitle: subject, systemImage: "trash", keywords: "delete remove bin") {
                    trashSelected()
                })
            }
            items.append(PaletteItem(id: "read", title: thread.read ? "Mark as Unread" : "Mark as Read", subtitle: subject, systemImage: thread.read ? "envelope.badge" : "envelope.open") {
                Task { await model.setRead(!thread.read, threadID: thread.id) }
            })
            #if os(macOS)
            if let inboxID = model.inboxID(for: thread.id) {
                items.append(PaletteItem(id: "pop-out", title: "Open in New Window", subtitle: subject, systemImage: "macwindow.on.rectangle", keywords: "pop out popout detach separate") {
                    openWindow(value: ThreadRef(inboxID: inboxID, threadID: thread.id))
                    selectedThreadID = nil
                })
                items.append(PaletteItem(id: "copy-email-id", title: "Copy Email ID", subtitle: subject, systemImage: "doc.on.doc", keywords: "resend email id uuid copy") {
                    Task { await model.copyEmailID(forThreadID: thread.id, inboxID: inboxID) }
                })
                items.append(PaletteItem(id: "view-original-headers", title: "View Original Headers…", subtitle: subject, systemImage: "doc.text.magnifyingglass", keywords: "raw eml source headers spf dkim dmarc original") {
                    let targetEmailID = model.readyEmails(in: thread.id, inboxID: inboxID)?.last?.id
                    openWindow(value: OriginalEmailRef(
                        inboxID: inboxID,
                        threadID: thread.id,
                        emailID: targetEmailID,
                        subject: thread.subject
                    ))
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

        items.append(PaletteItem(id: "new-message", title: "New Message", systemImage: "square.and.pencil", keywords: "compose write email send draft") {
            model.openNewCompose()
        })
        items.append(PaletteItem(id: "filter-board", title: "Filter Board…", subtitle: "Narrow cards across stacks by keyword", systemImage: "line.3.horizontal.decrease", keywords: "filter search narrow stacks find merge") {
            place = .board
            boardFilterFocused = true
        })
        for target in Place.all where target != place {
            items.append(PaletteItem(id: "show-\(target.title)", title: "Show \(target.title)", systemImage: target.systemImage, keywords: "view browse open folder mailbox junk tab reminders tasks events") {
                place = target
            })
        }
        items.append(PaletteItem(id: "sort", title: "Sort Inbox", systemImage: "wand.and.sparkles", keywords: "triage ai organize") {
            Task { await model.sortInbox() }
        })
        items.append(PaletteItem(id: "refresh", title: "Refresh & Sort", subtitle: "Check Resend for new mail and sort unsorted messages", systemImage: "arrow.clockwise", keywords: "reload check new mail sort triage ai refresh") {
            Task {
                await model.refreshAndSort()
                await actions.syncReminders(force: true)
            }
        })
        items.append(PaletteItem(id: "new-lane", title: "New Lane…", systemImage: "rectangle.stack.badge.plus", keywords: "create add column") {
            laneEditor = .create
        })
        for lane in model.lanes {
            items.append(PaletteItem(id: "edit-\(lane.id)", title: "Edit Lane: \(lane.name)", systemImage: "pencil", keywords: "rename color description") {
                laneEditor = .edit(lane)
            })
        }
        if model.inboxes.count > 1, !model.isUnified {
            items.append(PaletteItem(id: "inbox-all", title: "Switch to All Inboxes", subtitle: "\(model.inboxes.count) mailboxes combined", systemImage: "tray.2.fill", keywords: "unified all mailboxes accounts") {
                Task { await model.switchInbox(to: AppModel.allInboxesID) }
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
        if actOnSelection({ await model.archive(threadIDs: $0) }) { return }
        guard let thread = selectedThreadID.flatMap(model.thread), thread.folder != .archive else { return }
        selectedThreadID = neighbor(of: thread)
        Task { await model.archive(threadID: thread.id) }
    }

    /// !. Marks the open email as spam and remembers the sender.
    private func spamSelected() {
        if actOnSelection({ await model.markSpam(threadIDs: $0) }) { return }
        guard let thread = selectedThreadID.flatMap(model.thread), thread.folder != .spam else { return }
        selectedThreadID = neighbor(of: thread)
        Task { await model.markSpam(threadID: thread.id) }
    }

    private func restoreSelected() {
        guard let thread = selectedThreadID.flatMap(model.thread) else { return }
        selectedThreadID = neighbor(of: thread)
        Task { await model.unarchive(thread) }
    }

    /// The list the open email sits in: the New tab's list or the folder being browsed, or its
    /// lane on the board.
    private func stack(around thread: ThreadSummary) -> [ThreadSummary] {
        if place == .new {
            let group = model.members(of: thread.id)
            let list = newMailOrder.compactMap(model.thread)
            if list.contains(where: { group.contains($0.id) }) { return list }
        }
        if let mailbox, let list = model.folderThreads[mailbox], list.contains(where: { $0.id == thread.id }) { return list }
        return model.threads(in: model.column(of: thread))
    }

    /// The card to open once this one leaves its lane: the next one down, or the one above if
    /// it was last. `nil` (close the reader) when the lane will be empty or the thread isn't on
    /// the board.
    private func neighbor(of thread: ThreadSummary) -> String? {
        let stack = stack(around: thread)
        let group = model.members(of: thread.id)
        guard let index = stack.firstIndex(where: { group.contains($0.id) }) else { return nil }
        if stack.indices.contains(index + 1) { return stack[index + 1].id }
        return index > 0 ? stack[index - 1].id : nil
    }

    /// J/K, →/←, or a swipe: opens the card after (or before) the open one in the same lane.
    /// Stops at either end rather than wrapping. Mail opened from search that isn't on the board
    /// has no stack, so it doesn't move.
    private func step(_ offset: Int) {
        guard let thread = selectedThreadID.flatMap(model.thread) else { return }
        let stack = stack(around: thread)
        // A merged group shows as one card, which may be a different member than the one open.
        let group = model.members(of: thread.id)
        guard let index = stack.firstIndex(where: { group.contains($0.id) }) else { return }
        let target = index + offset
        guard stack.indices.contains(target) else { return }
        selectedThreadID = stack[target].id
    }

    /// Delete. On the To-Dos page, Delete dismisses the selected suggestion/event or clears a
    /// completed item instead of deleting its underlying email; everywhere else it moves the
    /// selected email(s) to Trash.
    private func trashSelected() {
        if place == .todos,
           let id = selectedThreadID,
           let stage = actions.record(for: id)?.stage,
           stage == .suggested || stage == .event || stage == .completed {
            let inboxID = model.isUnified ? nil : model.selectedInboxID
            let liveIDs: Set<String>? = (model.lastRefreshed != nil || !model.threads.isEmpty)
                ? Set(model.threads.map(\.id))
                : nil
            let stageItems = actions.items(in: stage, inboxID: inboxID, liveThreadIDs: liveIDs)
            if let index = stageItems.firstIndex(where: { $0.id == id }) {
                if stageItems.indices.contains(index + 1) {
                    selectedThreadID = stageItems[index + 1].id
                } else if index > 0 {
                    selectedThreadID = stageItems[index - 1].id
                } else {
                    selectedThreadID = nil
                }
            } else {
                selectedThreadID = nil
            }
            if stage == .completed {
                actions.clearCompleted(threadID: id)
            } else {
                actions.dismiss(threadID: id)
            }
            return
        }
        if !selection.isEmpty {
            let picked = Array(selection)
            actions.removeSuggested(for: picked.flatMap(model.members(of:)))
        }
        if actOnSelection({ await model.trash(threadIDs: $0) }) { return }
        guard let id = selectedThreadID else { return }
        actions.removeSuggested(for: model.members(of: id))
        selectedThreadID = model.thread(id).flatMap(neighbor)
        Task { await model.trash(threadID: id) }
    }

    private func runStartupTasks() async {
        Task.detached(priority: .background) {
            PrivateImageLoader.pruneCacheIfNeeded()
            AppModel.pruneAttachmentCache()
        }
        if FeatureFlags.icloudArchive { await archive.refreshCount() }
        #if os(iOS)
        // Wait briefly so quick glance-and-lock phone checks don't spawn WebKit helper processes.
        guard !PowerState.shared.isLowPowerMode else { return }
        try? await Task.sleep(for: .seconds(1.5))
        guard !Task.isCancelled, scenePhase == .active, !PowerState.shared.isLowPowerMode else { return }
        EmailWebView.warmUp()
        #else
        EmailWebView.warmUp()
        #endif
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
        let archived = thread.folder != .inbox
        var badges = [PaletteItem.Badge(title: lane.title, color: lane.color)]
        switch thread.folder {
        case .archive: badges.append(.init(title: "Archived", color: .indigo))
        case .spam: badges.append(.init(title: "Spam", color: .orange))
        case .trash: badges.append(.init(title: "Trash", color: .red))
        default: break
        }

        return PaletteItem(
            id: "thread-\(thread.id)",
            title: thread.subject?.isEmpty == false ? thread.subject! : "(no subject)",
            subtitle: "\(model.senderName(of: thread)) · \(thread.receivedAt.mailboxStyle)",
            systemImage: archived ? thread.folder.systemImage : thread.read ? "envelope.open" : "envelope.badge",
            keywords: "\(thread.from ?? "") \(lane.title)",
            badges: badges,
            secondary: archived ? .init(title: thread.folder == .spam ? "Not Spam" : "Move to Inbox", systemImage: "tray.and.arrow.down") {
                Task { await model.unarchive(thread) }
            } : nil
        ) {
            model.prepareToOpen(thread)
            selectedThreadID = thread.id
        }
    }

    #if os(macOS)
    /// The Mac's top bar ("Floating Glass Stage", `TopBar.swift`):
    /// quiet inbox anchor left, centered 5-tab floating glass strip, then Archive, Spam and
    /// Trash as their own strip + ⌘K right.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            TopInboxButton()
                .padding(.vertical, 6)
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .principal) {
            TopTabs(tabs: workspaceTabs, selection: $place)
                .padding(.vertical, 6)
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 8) {
                if case .offline(let since, _) = model.connectivityStatus {
                    TopOfflineButton(since: since, isRefreshing: model.isRefreshing) {
                        Task { await model.retryConnection() }
                    }
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
                }

                if let progress = model.sortProgress {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkle")
                        Text("Sorting \(min(progress.done + 1, progress.total)) of \(progress.total)…")
                            .monospacedDigit()
                            .contentTransition(.numericText(value: Double(progress.done)))
                            .animation(.snappy, value: progress.done)
                            .fixedSize()
                            // Light passes through the words for as long as the sorter is reading.
                            .shimmers()
                        ProgressView(value: Double(progress.done), total: Double(progress.total))
                            .progressViewStyle(.circular)
                            .controlSize(.small)
                    }
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .background(.primary.opacity(0.08), in: Capsule())
                    // And travels round the pill's rim.
                    .auroraBorder(Capsule(), isActive: true)
                    .fixedSize()
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
                }

                TopTabs(tabs: folderTabs, selection: $place)

                TopComposeButton {
                    model.openNewCompose()
                }

                TopRefreshButton(isRefreshing: model.isRefreshing) {
                    Task {
                        await model.refreshAndSort()
                        await actions.syncReminders(force: true)
                    }
                }

                TopSearchButton {
                    showingPalette.toggle()
                }
            }
            .padding(.vertical, 6)
            .animation(.smooth(duration: 0.25), value: model.sortProgress != nil)
            .animation(.smooth(duration: 0.25), value: model.connectivityStatus.showsIndicator)
        }
        .sharedBackgroundVisibility(.hidden)
    }

    /// The 5 workspace tabs shown in the center capsule. Sent, Drafts, Archive, Spam, and Trash
    /// have their own strip on the right (`folderTabs`).
    private var workspaceTabs: [TopTab<Place>] {
        let primary: [Place] = [.new, .board, .notes, .todos, .analytics]
        return primary.map { place in
            var tab = TopTab(id: place, title: place.title, systemImage: place.systemImage)
            if place == .new { tab.badge = model.unreadCards.count }
            return tab
        }
    }

    /// Sent, Drafts, Archive, Spam and Trash, always in view on the right.
    private var folderTabs: [TopTab<Place>] {
        [
            TopTab(id: .folder(.sent), title: Folder.sent.title, systemImage: Folder.sent.systemImage),
            TopTab(id: .drafts, title: Place.drafts.title, systemImage: Place.drafts.systemImage, badge: model.drafts.count),
            TopTab(id: .folder(.archive), title: Folder.archive.title, systemImage: Folder.archive.systemImage),
            TopTab(id: .folder(.spam), title: Folder.spam.title, systemImage: Folder.spam.systemImage),
            TopTab(id: .folder(.trash), title: Folder.trash.title, systemImage: Folder.trash.systemImage),
        ]
    }
    #else
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if model.inboxes.count > 1, sizeClass != .compact {
            ToolbarItem(placement: .navigation) {
                InboxPicker()
            }
        }

        ToolbarItem(placement: .navigation) {
            let unread = model.unreadCards.count
            let draftCount = model.drafts.count
            Menu {
                Picker("Show", selection: $place) {
                    ForEach(Place.all, id: \.self) { option in
                        let title: String = switch option {
                        case .new where unread > 0: "New (\(unread))"
                        case .drafts where draftCount > 0: "Drafts (\(draftCount))"
                        default: option.title
                        }
                        Label(title, systemImage: option.systemImage).tag(option)
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: place.systemImage)
                        .font(.subheadline.weight(.semibold))
                    Text(place.title)
                        .font(.system(.subheadline, design: .rounded, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                    if place == .new, unread > 0 {
                        Text("\(unread)")
                            .font(.system(.caption, design: .rounded, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    } else if place == .drafts, draftCount > 0 {
                        Text("\(draftCount)")
                            .font(.system(.caption, design: .rounded, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.primary)
                .fixedSize()
            }
            .tint(.primary)
        }

        if let progress = model.sortProgress {
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 6) {
                    Image(systemName: "wand.and.sparkles")
                        .foregroundStyle(.tint)
                    Text("\(min(progress.done + 1, progress.total))/\(progress.total)")
                        .font(.system(.callout, design: .rounded, weight: .medium))
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(progress.done)))
                        .animation(.snappy, value: progress.done)
                        .fixedSize()
                        .shimmers()
                    ProgressView(value: Double(progress.done), total: Double(progress.total))
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                }
                .padding(.horizontal, 8)
            }
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                showingPalette = true
            } label: {
                Label("Search", systemImage: "magnifyingglass")
            }

            Button {
                model.openNewCompose()
            } label: {
                Label("New Message", systemImage: "square.and.pencil")
            }

            if sizeClass == .compact {
                Menu {
                    Button {
                        Task { await model.sortInbox() }
                    } label: {
                        Label("Sort Inbox", systemImage: "wand.and.sparkles")
                    }
                    .disabled(model.sortProgress != nil)

                    Button {
                        laneEditor = .create
                    } label: {
                        Label("New Lane…", systemImage: "rectangle.stack.badge.plus")
                    }

                    Button {
                        Task { await model.refreshAndSort() }
                    } label: {
                        Label(model.isRefreshing ? "Refreshing…" : "Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isRefreshing)

                    Divider()

                    Button {
                        showingSettings = true
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
            } else {
                Button {
                    Task { await model.sortInbox() }
                } label: {
                    Label("Sort Inbox", systemImage: "wand.and.sparkles")
                }
                .disabled(model.sortProgress != nil)

                Button {
                    laneEditor = .create
                } label: {
                    Label("New Lane", systemImage: "rectangle.stack.badge.plus")
                }

                Button {
                    Task { await model.refreshAndSort() }
                } label: {
                    if model.isRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(model.isRefreshing)

                Button {
                    showingSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        }
    }
    #endif
}

#if os(iOS)
/// The reader as pages: the emails of one stack side by side, one per screen. Dragging sideways
/// follows your finger, so the next email slides into view as you go and you can change your
/// mind; letting go settles on whichever page is more than half across.
///
/// Two things keep it smooth. Only the open email and its two neighbours are real pages (the
/// rest are empty placeholders), and they're built while you're reading, not when you start to
/// drag, so the peek is already drawn. And the board isn't told which email is open until the
/// swipe has come to rest: updating it mid-swipe redraws everything under your finger.
///
/// The actions float in a bar at the bottom, which stays put while the pages move.
struct ThreadPager: View {
    @Environment(AppModel.self) private var model
    let ids: [String]
    let current: String
    let onSelect: (String) -> Void
    let onArchive: () -> Void
    let onTrash: () -> Void
    let onSpam: () -> Void
    let onClose: () -> Void
    @State private var position: String?
    /// True only while the user is actively dragging/flicking horizontally. Prevents initial
    /// layout, sheet presentation animations, or `ids` updates from hijacking `selectedThreadID`.
    @State private var userScrolled = false
    /// Tracks whether the pager has aligned to `current` at a nonzero width during presentation,
    /// since `ScrollView` inside `.inspector` often starts at `contentOffset.x = 0` (`ids[0]`)
    /// even when `position` was initialized to `current`.
    @State private var hasPerformedInitialAlign = false
    @State private var lastAlignedWidth: CGFloat = 0
    @State private var activeComposer: ReaderComposer?

    init(
        ids: [String],
        current: String,
        onSelect: @escaping (String) -> Void,
        onArchive: @escaping () -> Void,
        onTrash: @escaping () -> Void,
        onSpam: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.ids = ids
        self.current = current
        self.onSelect = onSelect
        self.onArchive = onArchive
        self.onTrash = onTrash
        self.onSpam = onSpam
        self.onClose = onClose
        self._position = State(initialValue: current)
    }

    var body: some View {
        let currentIndex = ids.firstIndex(of: current) ?? 0

        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                        Group {
                            if abs(index - currentIndex) <= 1 {
                                ThreadDetailView(
                                    threadID: id,
                                    inboxID: model.inboxID(for: id),
                                    isActive: id == current,
                                    actionsInIsland: true,
                                    externalComposer: id == current ? $activeComposer : nil,
                                    onArchive: onArchive,
                                    onClose: onClose
                                )
                            } else {
                                Color.clear
                            }
                        }
                        .containerRelativeFrame([.horizontal, .vertical])
                        .id(id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollIndicators(.hidden)
            .scrollPosition(id: $position)
            // The keyboard must not resize the pager. When it did, the pages (sized to the pager
            // as it was) ended up taller than it and were centred, pushing the top of the email,
            // where the note and reminder editors are, off the top of the screen.
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { _, width in
                guard width > 1, !userScrolled else { return }
                if !hasPerformedInitialAlign || abs(width - lastAlignedWidth) > 1 {
                    hasPerformedInitialAlign = true
                    lastAlignedWidth = width
                    align(proxy, to: current, animated: false)
                }
            }
            .onAppear {
                align(proxy, to: current, animated: false)
                Task { @MainActor in
                    await Task.yield()
                    guard !userScrolled else { return }
                    align(proxy, to: current, animated: false)
                }
            }
            .onScrollPhaseChange { _, phase in
                switch phase {
                case .interacting, .decelerating:
                    userScrolled = true
                case .idle:
                    if userScrolled {
                        userScrolled = false
                        commit()
                    } else if position != current {
                        // Layout or sheet presentation shifted the offset without a user swipe; re-lock.
                        align(proxy, to: current, animated: false)
                    }
                default:
                    break
                }
            }
            // The open email changed some other way (trashed, J/K, a search result): go to its page.
            .onChange(of: current) { _, id in
                activeComposer = nil
                userScrolled = false
                if position != id {
                    align(proxy, to: id, animated: hasPerformedInitialAlign)
                }
            }
            .onChange(of: ids) {
                if !userScrolled {
                    align(proxy, to: current, animated: false)
                }
            }
        }
        .overlay(alignment: .bottom) { island }
        .sensoryFeedback(.selection, trigger: current)
    }

    private func align(_ proxy: ScrollViewProxy, to id: String, animated: Bool) {
        if animated {
            withAnimation(.smooth(duration: 0.3)) {
                position = id
                proxy.scrollTo(id, anchor: .leading)
            }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                position = id
                proxy.scrollTo(id, anchor: .leading)
            }
        }
    }

    private func commit() {
        if let position, position != current, ids.contains(position) { onSelect(position) }
    }

    private func toggleComposer(_ composer: ReaderComposer) {
        withAnimation(.spring(duration: 0.28, bounce: 0.08)) {
            activeComposer = (activeComposer == composer) ? nil : composer
        }
    }

    /// Reply, note, to-do, archive, spam, and trash for the open email right within thumb reach.
    /// Tap Reply to reply; touch and hold for Reply All or Forward. Tapping Note or To-Do again
    /// dismisses its composer at the top of the email.
    @ViewBuilder
    private var island: some View {
        let onBoard = model.thread(current)?.folder == .inbox
        HStack(spacing: 18) {
            Menu {
                Button("Reply", systemImage: "arrowshape.turn.up.left") {
                    model.replyRequest = ReplyRequest(threadID: current, kind: .reply)
                }
                Button("Reply All", systemImage: "arrowshape.turn.up.left.2") {
                    model.replyRequest = ReplyRequest(threadID: current, kind: .replyAll)
                }
                Button("Forward", systemImage: "arrowshape.turn.up.right") {
                    model.replyRequest = ReplyRequest(threadID: current, kind: .forward)
                }
            } label: {
                Label("Reply", systemImage: "arrowshape.turn.up.left")
            } primaryAction: {
                model.replyRequest = ReplyRequest(threadID: current, kind: .reply)
            }

            Button {
                toggleComposer(.note)
            } label: {
                Label("Note", systemImage: activeComposer == .note ? "note.text" : "note.text.badge.plus")
                    .foregroundStyle(activeComposer == .note ? Color.orange : .primary)
            }

            Button {
                toggleComposer(.reminder)
            } label: {
                Label("To-Do", systemImage: activeComposer == .reminder ? "bell.badge.fill" : "bell.badge")
                    .foregroundStyle(activeComposer == .reminder ? Color.purple : .primary)
            }

            if onBoard {
                Button("Archive", systemImage: "archivebox", action: onArchive)
                Button("Mark as Spam", systemImage: "xmark.bin", action: onSpam)
                Button("Move to Trash", systemImage: "trash", action: onTrash)
            }
        }
        .labelStyle(.iconOnly)
        .font(.title3.weight(.medium))
        // White on the dark glass (black in light mode): the accent blue was too faint to read.
        .tint(.primary)
        .foregroundStyle(.primary)
        .padding(.horizontal, 22)
        .padding(.vertical, 13)
        .glassEffect(.regular.interactive(), in: .capsule)
        .padding(.bottom, 12)
        // Out of the way while you're typing a note or a reminder title.
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }
}
#endif

/// iPhone: one lane at a time, with the New view parked to the left of the first lane.
/// Swipe all the way left from the boards to reach New, and swipe right to return to the boards.
#if os(iOS)
struct CompactBoard: View {
    private enum Page: Hashable {
        case new
        case column(Column)
        case emptyBoard
    }

    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var isShowingNew: Bool
    @Binding var selectedThreadID: String?
    @Binding var laneEditor: LaneEditor.Mode?
    @Binding var selection: Set<String>
    @Binding var newMailOrder: [String]
    @State private var currentPage: Page
    @State private var lastColumn: Column = .inbox

    init(
        isShowingNew: Binding<Bool>,
        selectedThreadID: Binding<String?>,
        laneEditor: Binding<LaneEditor.Mode?>,
        selection: Binding<Set<String>>,
        newMailOrder: Binding<[String]>
    ) {
        self._isShowingNew = isShowingNew
        self._selectedThreadID = selectedThreadID
        self._laneEditor = laneEditor
        self._selection = selection
        self._newMailOrder = newMailOrder
        self._currentPage = State(initialValue: isShowingNew.wrappedValue ? .new : .column(.inbox))
    }

    private var activeColumn: Column? {
        if case .column(let column) = currentPage { column } else { nil }
    }

    var body: some View {
        let visibleColumns = model.boardColumns
        let activeColor: Color = activeColumn.map { ColumnInfo(column: $0, model: model).color } ?? Color(hex: "#38A3FF")
        let countsByColumn: [Column: [ThreadSummary]] = Dictionary(
            uniqueKeysWithValues: visibleColumns.map { ($0, model.threads(in: $0)) }
        )

        VStack(spacing: 0) {
            if currentPage != .new, !visibleColumns.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(visibleColumns) { column in
                                let unread = countsByColumn[column]?.count { !$0.read } ?? 0
                                chip(for: column, unread: unread).id(column.id)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
                    .onChange(of: activeColumn) { _, column in
                        guard let column else { return }
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
                            proxy.scrollTo(column.id, anchor: .center)
                        }
                    }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            TabView(selection: $currentPage) {
                NewMailList(
                    selectedThreadID: $selectedThreadID,
                    order: $newMailOrder,
                    isActive: currentPage == .new
                )
                .tag(Page.new)

                if visibleColumns.isEmpty {
                    ScrollView {
                        QuietEmptyState(
                            title: "All sorted",
                            detail: "Unsorted mail shows up in Inbox. Create a lane to start organizing.",
                            systemImage: "sparkles"
                        )
                        .containerRelativeFrame([.horizontal, .vertical])
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.always)
                    .refreshable { await model.refresh() }
                    .tag(Page.emptyBoard)
                } else {
                    ForEach(visibleColumns) { column in
                        list(for: column, threads: countsByColumn[column] ?? [])
                            .tag(Page.column(column))
                    }
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: currentPage == .new)
        .background {
            ZStack(alignment: .top) {
                Color.canvasBackground
                // Subtle Lane Light pool that smoothly cross-fades to match the active lane.
                EllipticalGradient(
                    colors: [
                        activeColor.opacity(colorScheme == .dark ? 0.16 : 0.08),
                        activeColor.opacity(0),
                    ],
                    center: .top,
                    startRadiusFraction: 0,
                    endRadiusFraction: 0.55
                )
                .frame(height: 180)
                .allowsHitTesting(false)
                .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: currentPage)
            }
            .ignoresSafeArea(edges: .bottom)
        }
        .sensoryFeedback(.selection, trigger: currentPage)
        .onChange(of: currentPage) { _, page in
            if case .column(let column) = page {
                lastColumn = column
            }
            let nowNew = (page == .new)
            if isShowingNew != nowNew {
                isShowingNew = nowNew
            }
        }
        .onChange(of: isShowingNew) { _, showNew in
            let target: Page
            if showNew {
                target = .new
            } else if visibleColumns.isEmpty {
                target = .emptyBoard
            } else if visibleColumns.contains(lastColumn) {
                target = .column(lastColumn)
            } else if let first = visibleColumns.first {
                target = .column(first)
            } else {
                target = .emptyBoard
            }
            if currentPage != target {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
                    currentPage = target
                }
            }
        }
        .onChange(of: visibleColumns, initial: true) { _, columns in
            if let first = columns.first, !columns.contains(lastColumn) {
                lastColumn = first
            }
            switch currentPage {
            case .new:
                break
            case .column(let column):
                if columns.isEmpty {
                    currentPage = .emptyBoard
                } else if let first = columns.first, !columns.contains(column) {
                    currentPage = .column(first)
                }
            case .emptyBoard:
                if let first = columns.first {
                    currentPage = .column(first)
                }
            }
        }
    }

    /// A lane's chip: its dot glows while the lane holds unread mail, and says how much.
    private func chip(for column: Column, unread: Int) -> some View {
        let info = ColumnInfo(column: column, model: model)
        let isCurrent = currentPage == .column(column)
        return Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) { currentPage = .column(column) }
        } label: {
            HStack(spacing: 6) {
                if unread > 0 {
                    GlowDot(color: info.color, size: 8)
                } else {
                    Circle().fill(info.color.opacity(0.45)).frame(width: 8, height: 8)
                }
                Text(info.title)
                if unread > 0 {
                    Text("\(unread)")
                        .fontWeight(.heavy)
                        .contentTransition(.numericText(value: Double(unread)))
                        .animation(.snappy, value: unread)
                        .pops(onIncreaseOf: unread)
                }
            }
            .font(.system(.subheadline, design: .rounded, weight: isCurrent ? .bold : .medium))
            .monospacedDigit()
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(isCurrent ? AnyShapeStyle(info.color.opacity(0.24)) : AnyShapeStyle(.fill.tertiary), in: Capsule())
            .overlay { Capsule().strokeBorder(info.color.opacity(isCurrent ? 0.6 : 0), lineWidth: 1) }
        }
        .buttonStyle(.plain)
        .contextMenu {
            if case .lane(let id) = column, let lane = model.lane(id),
               let index = model.lanes.firstIndex(where: { $0.id == lane.id }) {
                Button("Move Left", systemImage: "arrow.left") {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
                        model.moveLane(lane, by: -1)
                    }
                }
                .disabled(index == 0)

                Button("Move Right", systemImage: "arrow.right") {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
                        model.moveLane(lane, by: 1)
                    }
                }
                .disabled(index == model.lanes.count - 1)

                Divider()

                Button("Edit Lane…", systemImage: "pencil") {
                    laneEditor = .edit(lane)
                }
            }
        }
    }

    private func list(for column: Column, threads: [ThreadSummary]) -> some View {
        List(threads) { thread in
            ThreadCard(thread: thread, isSelected: thread.id == selectedThreadID, decision: model.decisions[thread.id], isMarked: selection.contains(thread.id))
                .contentShape(Rectangle())
                .onTapGesture {
                    if selection.isEmpty {
                        selectedThreadID = thread.id
                    } else {
                        selection.formSymmetricDifference([thread.id])
                    }
                }
                .contextMenu { ThreadMenu(thread: thread, selection: $selection) { selectedThreadID = $0 } }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button("Archive", systemImage: "archivebox") {
                        Task { await model.archive(threadID: thread.id) }
                    }
                    .tint(.indigo)
                    Button("Trash", systemImage: "trash", role: .destructive) {
                        Task { await model.trash(threadID: thread.id) }
                    }
                }
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    Button(thread.read ? "Unread" : "Read", systemImage: thread.read ? "envelope.badge" : "envelope.open") {
                        Task { await model.setRead(!thread.read, threadID: thread.id) }
                    }
                    .tint(.blue)
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .overlay {
            if threads.isEmpty {
                Group {
                    if column == .inbox {
                        ContentUnavailableView {
                            Label {
                                Text("All sorted").font(.system(.title2, weight: .semibold))
                            } icon: {
                                Image(systemName: "sparkles")
                                    .foregroundStyle(.yellow)
                                    .symbolEffect(.bounce, options: .nonRepeating)
                                    .breathingGlow(.yellow)
                            }
                        }
                    } else {
                        ContentUnavailableView("Nothing here yet", systemImage: "tray", description: Text("Mail you file into this lane shows up here."))
                    }
                }
                .allowsHitTesting(false)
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
