import SwiftUI

/// Encodes a dragged lane column's ID as a string payload so column reordering shares
/// `LaneColumn`'s string drop destination cleanly without colliding with email thread IDs.
enum LaneColumnDrag {
    private static let prefix = "__stacks_lane__:"

    static func encode(_ laneID: String) -> String { prefix + laneID }

    static func decode(_ payload: String) -> String? {
        guard payload.hasPrefix(prefix) else { return nil }
        let id = String(payload.dropFirst(prefix.count))
        return id.isEmpty ? nil : id
    }
}

struct LaneColumn: View {
    @Environment(AppModel.self) private var model
    let column: Column
    @Binding var selectedThreadID: String?
    @Binding var laneEditor: LaneEditor.Mode?
    @Binding var selection: Set<String>
    /// Where cards and lanes are, for the comets that fly between them.
    let flights: BoardFlights
    /// When the board filter is active, the matching subset of threads in this column.
    var filteredThreads: [ThreadSummary]? = nil
    /// Unfiltered count for this column while filtering, so the header can show `matching/total`.
    var totalThreadCount: Int? = nil

    @Environment(\.boardTextScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var isDropTarget = false
    @State private var headerHovering = false
    /// Cards that landed here a moment ago; they bloom.
    @State private var arrived: Set<String> = []
    /// Goes up each time mail lands here, which flares the light at the top of the lane.
    @State private var landings = 0
    /// How long the flare waits, so it meets a card that's arriving behind a comet.
    @State private var flareDelay = 0.0
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @State private var confirmingDelete = false
    /// The card a ⇧-click extends from: the last one clicked in this lane.
    @State private var anchorID: String?

    /// Plain click opens a card. ⌘-click picks it without opening; ⇧-click picks everything
    /// from the last-clicked card to this one. While anything is picked, plain clicks keep picking.
    private func tap(_ thread: ThreadSummary, in threads: [ThreadSummary]) {
        if SelectionKeys.shiftDown {
            // Extends from the last click here, or from the open email if it's in this lane.
            let anchor = [anchorID, selectedThreadID].lazy.compactMap { $0 }.first { id in threads.contains { $0.id == id } }
            if let anchor,
               let from = threads.firstIndex(where: { $0.id == anchor }),
               let to = threads.firstIndex(where: { $0.id == thread.id }) {
                selection.formUnion(threads[min(from, to)...max(from, to)].map(\.id))
                return
            }
        }
        anchorID = thread.id
        if SelectionKeys.extending || !selection.isEmpty {
            selection.formSymmetricDifference([thread.id])
        } else {
            selectedThreadID = thread.id
        }
    }

    private func dragPayload(for thread: ThreadSummary) -> String {
        selection.contains(thread.id) ? selection.sorted().joined(separator: "\n") : thread.id
    }

    var body: some View {
        let info = ColumnInfo(column: column, model: model)
        let threads = filteredThreads ?? model.threads(in: column)
        let isFiltered = filteredThreads != nil

        VStack(alignment: .leading, spacing: 0) {
            draggableHeader(info: info, threads: threads, totalCount: totalThreadCount)

            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(threads) { thread in
                        ThreadCard(
                            thread: thread,
                            isSelected: thread.id == selectedThreadID,
                            decision: model.decisions[thread.id],
                            isMarked: selection.contains(thread.id),
                            justArrived: arrived.contains(thread.id)
                        )
                        // Remembered so that if this card is filed, its comet starts from here.
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("board")) } action: { flights.cards[thread.id] = $0 }
                        .onTapGesture { tap(thread, in: threads) }
                        #if os(macOS)
                        // Double-click pops the email out into its own window. Simultaneous, so a
                        // single click still opens it at once instead of waiting to see if a
                        // second click follows.
                        .simultaneousGesture(TapGesture(count: 2).onEnded {
                            guard selection.isEmpty, !SelectionKeys.extending, let inboxID = model.inboxID(for: thread.id) else { return }
                            openWindow(value: ThreadRef(inboxID: inboxID, threadID: thread.id))
                            selectedThreadID = nil
                        })
                        #endif
                        // Dragging a selected card carries the whole selection with it.
                        .draggable(dragPayload(for: thread))
                        .contextMenu { ThreadMenu(thread: thread, selection: $selection) { selectedThreadID = $0 } }
                        // Cards dissolve into light when filed or archived, and unfold out of it
                        // where they land (once the comet has got there, unless a drag brought them).
                        .transition(reduceMotion ? .opacity : .filed(delayed: !flights.carried.contains(thread.id)))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 2)
                .padding(.bottom, 10)
                .animation(.spring(duration: 0.5, bounce: 0.28), value: threads.map(\.id))
            }
            #if os(iOS)
            .scrollBounceBehavior(.always)
            .refreshable { await model.refresh() }
            #endif
            .overlay {
                if threads.isEmpty {
                    emptyState(isFiltered: isFiltered)
                        .allowsHitTesting(false)
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
            }
            .animation(.spring(duration: 0.45, bounce: 0.3), value: threads.isEmpty)
        }
        .frame(width: 250 + 60 * scale)
        .frame(maxHeight: .infinity, alignment: .top)
        .background {
            // The lane's color pools as light at the top, flares when mail lands, and floods
            // the lane while you're holding mail over it.
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.columnBackground)
                .overlay(alignment: .top) { LanePool(color: info.color, landings: landings, delay: flareDelay) }
                .overlay {
                    LinearGradient(
                        colors: [info.color.opacity(isDropTarget ? 0.3 : 0), info.color.opacity(isDropTarget ? 0.12 : 0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .clipShape(RoundedRectangle(cornerRadius: 16))
        }
        .overlay {
            // A lane you're holding mail over lights up at its rim.
            if isDropTarget {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(info.color, lineWidth: 4)
                    .blur(radius: 8)
                    .opacity(0.6)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(
                    isDropTarget ? info.color.opacity(0.6) : Color.white.opacity(colorScheme == .dark ? 0.06 : 0),
                    lineWidth: isDropTarget ? 1.5 : 1
                )
        }
        .scaleEffect(isDropTarget ? 1.012 : 1)
        .animation(.smooth(duration: 0.3), value: isDropTarget)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("board")) } action: { flights.lanes[column.id] = $0 }
        .onChange(of: threads.map(\.id)) { old, new in
            let landed = Set(new).subtracting(old)
            // A handful landing is an event; a whole lane filling in (a refresh, a new inbox) isn't.
            guard !landed.isEmpty, landed.count <= 8 else { return }
            flareDelay = reduceMotion || landed.isSubset(of: flights.carried) ? 0 : CometView.duration - 0.08
            landings += 1
            arrived.formUnion(landed)
            Task {
                try? await Task.sleep(for: .seconds(2.4))
                arrived.subtract(landed)
            }
        }
        .dropDestination(for: String.self) { payloads, _ in
            if let draggedLaneID = payloads.compactMap(LaneColumnDrag.decode).first {
                withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.42, bounce: 0.14)) {
                    switch column {
                    case .lane(let targetID):
                        model.moveLane(id: draggedLaneID, toTargetID: targetID)
                    case .inbox:
                        model.moveLaneToFront(id: draggedLaneID)
                    }
                }
                return true
            }
            let ids = payloads.flatMap { $0.split(separator: "\n").map(String.init) }
            // Carried here by hand: no comet, and no waiting for one.
            flights.carried.formUnion(ids)
            // The cards that were picked have been filed; no need to keep them picked.
            if !selection.isDisjoint(with: ids) { selection = [] }
            Task { await model.move(threadIDs: ids, to: column) }
            return !ids.isEmpty
        } isTargeted: { isDropTarget = $0 }
        .confirmationDialog("Delete \(info.title)?", isPresented: $confirmingDelete) {
            Button("Delete Lane", role: .destructive) {
                if let lane = info.lane { Task { await model.deleteLane(lane) } }
            }
        } message: {
            Text("Its mail goes back to Inbox. The label is removed in Resend too.")
        }
    }

    @ViewBuilder
    private func draggableHeader(info: ColumnInfo, threads: [ThreadSummary], totalCount: Int?) -> some View {
        let base = header(info: info, threads: threads, totalCount: totalCount)
        if let lane = info.lane {
            base
                .contentShape(Rectangle())
                .onHover { headerHovering = $0 }
                .draggable(LaneColumnDrag.encode(lane.id)) {
                    HStack(spacing: 8) {
                        GlowDot(color: info.color, size: 9)
                        Text(info.title)
                            .font(.system(.subheadline, design: .rounded, weight: .bold))
                        Text("\(threads.count)")
                            .font(.system(.caption, design: .rounded, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.cardBackground, in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(info.color.opacity(0.6), lineWidth: 1.25)
                    }
                }
        } else {
            base
        }
    }

    private func header(info: ColumnInfo, threads: [ThreadSummary], totalCount: Int?) -> some View {
        HStack(spacing: 8) {
            GlowDot(color: info.color, size: 10)
            Text(info.title).font(.scaled(.title3, scale, weight: .bold, design: .rounded))
            Text(totalCount.map { "\(threads.count)/\($0)" } ?? "\(threads.count)")
                .font(.scaled(.subheadline, scale, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .contentTransition(.numericText(value: Double(threads.count)))
                .animation(.snappy, value: threads.count)
                .pops(onIncreaseOf: threads.count)
            let unread = threads.filter { !$0.read }.count
            if unread > 0 {
                Text("\(unread) new")
                    .font(.scaled(.caption, scale, weight: .semibold, design: .rounded))
                    .contentTransition(.numericText(value: Double(unread)))
                    .animation(.snappy, value: unread)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(info.color.opacity(0.2), in: Capsule())
            }
            Spacer()
            #if os(macOS)
            if info.lane != nil, headerHovering {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .transition(.opacity)
            }
            #endif
            if let lane = info.lane, let rule = model.expiry(forLane: lane.id) {
                // A quiet mark that this lane clears itself out.
                Image(systemName: "clock.arrow.circlepath")
                    .font(.scaled(.caption, scale))
                    .foregroundStyle(.tertiary)
                    .help("\(rule.unreadOnly ? "Unread mail" : "Mail") older than \(rule.days) days moves to Trash")
            }
            if let lane = info.lane {
                Menu {
                    Button("Edit Lane…", systemImage: "pencil") { laneEditor = .edit(lane) }
                    Button("Move Left", systemImage: "arrow.left") { model.moveLane(lane, by: -1) }
                    Button("Move Right", systemImage: "arrow.right") { model.moveLane(lane, by: 1) }
                    Divider()
                    Button("Delete Lane…", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .animation(.smooth(duration: 0.16), value: headerHovering)
        .help(headerHelp(for: info))
    }

    private func headerHelp(for info: ColumnInfo) -> String {
        guard let lane = info.lane else { return "" }
        let desc = lane.description.trimmingCharacters(in: .whitespacesAndNewlines)
        #if os(macOS)
        return desc.isEmpty ? "Drag header to reorder stack" : "\(desc)\n\nDrag header to reorder stack"
        #else
        return desc
        #endif
    }
}

extension LaneColumn {
    /// An empty Inbox is the goal, so it gets the celebration; an empty lane is an invitation.
    @ViewBuilder
    fileprivate func emptyState(isFiltered: Bool) -> some View {
        VStack(spacing: 8) {
            if isFiltered {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: 22))
                Text("No matches")
                    .font(.scaled(.callout, scale, design: .rounded))
            } else if column == .inbox {
                Image(systemName: "sparkles")
                    .font(.system(size: 30))
                    .foregroundStyle(.yellow)
                    .symbolEffect(.bounce, options: .nonRepeating)
                    .breathingGlow(.yellow)
                Text("All sorted")
                    .font(.scaled(.title3, scale, weight: .semibold))
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "tray.and.arrow.down")
                    .font(.system(size: 22))
                    .symbolEffect(.bounce, value: isDropTarget)
                Text("Drop mail here")
                    .font(.scaled(.callout, scale, design: .rounded))
            }
        }
        .foregroundStyle(.tertiary)
    }
}

/// Modifier keys held during a click. Only the Mac has them; iPhone and iPad pick from the
/// card's menu.
enum SelectionKeys {
    #if os(macOS)
    /// The keys held for the click being handled. The click's own event is the reliable source
    /// (the live keyboard state can already have changed by the time the tap is delivered), so
    /// a ⌘-click always picks and never opens.
    private static var held: NSEvent.ModifierFlags {
        (NSApp.currentEvent?.modifierFlags ?? []).union(NSEvent.modifierFlags)
    }
    #endif

    static var commandDown: Bool {
        #if os(macOS)
        held.contains(.command)
        #else
        false
        #endif
    }

    static var shiftDown: Bool {
        #if os(macOS)
        held.contains(.shift)
        #else
        false
        #endif
    }

    /// A click that picks instead of opens.
    static var extending: Bool { commandDown || shiftDown }
}

struct ThreadMenu: View {
    @Environment(AppModel.self) private var model
    let thread: ThreadSummary
    /// Optional explicit inbox ID (used inside popped-out windows that outlive inbox switches).
    var inboxID: String? = nil
    /// Present on board cards, where threads can be picked for bulk actions.
    var selection: Binding<Set<String>>? = nil
    /// Opens a thread in the reader. Present on board cards (the reader's own menu is already there).
    var openThread: ((String) -> Void)? = nil
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    private var resolvedInboxID: String? { inboxID ?? model.inboxID(for: thread.id) }

    var body: some View {
        if let selection, selection.wrappedValue.count > 1, selection.wrappedValue.contains(thread.id) {
            // Right-clicking a picked card acts on everything picked, like Finder.
            SelectionActions(selection: selection)
            Divider()
            Button("Deselect", systemImage: "circle") {
                selection.wrappedValue.remove(thread.id)
            }
        } else {
            single
        }
    }

    @ViewBuilder
    private var single: some View {
        let current = model.column(of: thread)
        #if os(macOS)
        if let activeInbox = resolvedInboxID {
            Button("Open in New Window", systemImage: "macwindow.on.rectangle") {
                openWindow(value: ThreadRef(inboxID: activeInbox, threadID: thread.id))
            }
            Divider()
        }
        #endif
        Menu("Move to", systemImage: "arrow.right.square") {
            ForEach(model.columns.filter { $0 != current }) { column in
                Button(ColumnInfo(column: column, model: model).title) {
                    Task { await model.move(threadID: thread.id, to: column) }
                }
            }
        }
        Button(thread.read ? "Mark as Unread" : "Mark as Read", systemImage: thread.read ? "envelope.badge" : "envelope.open") {
            Task { await model.setRead(!thread.read, threadID: thread.id) }
        }
        if thread.folder != .inbox {
            Button(thread.folder == .spam ? "Not Spam" : "Move to Inbox", systemImage: "tray.and.arrow.down") {
                Task { await model.unarchive(thread) }
            }
        }
        if thread.folder != .archive {
            Button("Archive", systemImage: "archivebox") {
                Task { await model.archive(threadID: thread.id) }
            }
        }
        if thread.folder != .spam {
            Button("Mark as Spam", systemImage: "xmark.bin") {
                Task { await model.markSpam(threadID: thread.id) }
            }
        }
        if thread.folder != .trash {
            Button("Move to Trash", systemImage: "trash") {
                Task { await model.trash(threadID: thread.id) }
            }
        }

        Button("Add Note…", systemImage: "note.text.badge.plus") {
            model.noteRequest = thread.id
            openThread?(thread.id)
        }

        #if os(macOS)
        Divider()
        Button("Copy Email ID", systemImage: "doc.on.doc") {
            let activeInbox = resolvedInboxID
            Task { await model.copyEmailID(forThreadID: thread.id, inboxID: activeInbox) }
        }
        if let activeInbox = resolvedInboxID {
            Button("View Original Headers…", systemImage: "doc.text.magnifyingglass") {
                let targetEmailID = model.readyEmails(in: thread.id, inboxID: activeInbox)?.last?.id
                openWindow(value: OriginalEmailRef(
                    inboxID: activeInbox,
                    threadID: thread.id,
                    emailID: targetEmailID,
                    subject: thread.subject
                ))
            }
        }
        #endif

        if selection != nil || model.mergeCount(for: thread.id) > 1 {
            Divider()
        }
        if let selection {
            let picked = selection.wrappedValue.contains(thread.id)
            Button(picked ? "Deselect" : "Select", systemImage: picked ? "circle" : "checkmark.circle") {
                selection.wrappedValue.formSymmetricDifference([thread.id])
            }
        }
        if model.mergeCount(for: thread.id) > 1 {
            Button("Unmerge", systemImage: "arrow.triangle.branch") {
                model.unmerge(threadID: thread.id)
            }
        }
    }
}

/// What can be done to a set of picked cards. The board's bottom bar and a picked card's
/// context menu both show it.
struct SelectionActions: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: Set<String>
    /// Called with the cards that are leaving the board (archived, spam, trash), so the board
    /// can close the reader if one of them is open.
    var onRemove: ([String]) -> Void = { _ in }

    var body: some View {
        let ids = Array(selection)
        let anyUnread = ids.contains { model.thread($0)?.read == false }

        Menu("Move to", systemImage: "arrow.right.square") {
            ForEach(model.columns) { column in
                Button(ColumnInfo(column: column, model: model).title) {
                    act { await model.move(threadIDs: ids, to: column) }
                }
            }
        }
        Button(anyUnread ? "Mark as Read" : "Mark as Unread", systemImage: anyUnread ? "envelope.open" : "envelope.badge") {
            act { await model.setRead(anyUnread, threadIDs: ids) }
        }
        Button("Archive", systemImage: "archivebox") {
            onRemove(ids)
            act { await model.archive(threadIDs: ids) }
        }
        Button("Mark as Spam", systemImage: "xmark.bin") {
            onRemove(ids)
            act { await model.markSpam(threadIDs: ids) }
        }
        Button("Move to Trash", systemImage: "trash") {
            onRemove(ids)
            act { await model.trash(threadIDs: ids) }
        }
        if ids.count >= 2 {
            Button("Merge", systemImage: "arrow.triangle.merge") {
                act { await model.merge(threadIDs: ids) }
            }
        }
    }

    /// The selection is done with once an action starts; the cards animate away on their own.
    private func act(_ work: @escaping () async -> Void) {
        selection = []
        Task { await work() }
    }
}
