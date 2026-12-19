import SwiftUI

/// Every unread email on the board in one list, newest first, each with the lane it was sorted
/// into and who put it there. The chips above count new mail by lane; pick one to see only its
/// mail.
///
/// Opening an email marks it read, which would pull it out of the list from under you, so mail
/// that was unread while the tab has been open stays listed (dimmed) until you leave.
struct NewMailList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    @Binding var selectedThreadID: String?
    /// The list as it's showing, top to bottom. The board steps through it with J and K.
    @Binding var order: [String]
    /// Whether this view is currently on screen (false when paged off-screen inside `CompactBoard`).
    var isActive = true
    /// Mail that has been unread at some point since the tab opened.
    @State private var kept: Set<String> = []
    /// Mail that turned up while the tab was open; it blooms as it lands.
    @State private var fresh: Set<String> = []
    /// The lane picked from the chips, if any.
    @State private var filter: Column?
    /// True for a moment after the list changes wholesale, while its rows deal in.
    @State private var dealing = true

    private var isCompact: Bool {
        #if os(iOS)
        sizeClass == .compact
        #else
        false
        #endif
    }

    var body: some View {
        var seenCards = Set<String>()
        let cards = model.columns.flatMap { model.threads(in: $0) }.filter { seenCards.insert($0.id).inserted }
        let unread = cards.filter { !$0.read }
        let listed = cards.filter { !$0.read || kept.contains($0.id) }.sorted { $0.receivedAt > $1.receivedAt }
        let shown = filter.map { lane in listed.filter { model.column(of: $0) == lane } } ?? listed
        let chips = model.columns.compactMap { column -> LaneChip? in
            let count = unread.count { model.column(of: $0) == column }
            guard count > 0 || column == filter else { return nil }
            return LaneChip(column: column, info: ColumnInfo(column: column, model: model), count: count)
        }
        let unreadShown = shown.filter { !$0.read }.map(\.id)

        VStack(spacing: 0) {
            if !chips.isEmpty || !unreadShown.isEmpty {
                HStack(spacing: 12) {
                    if !chips.isEmpty {
                        LaneChips(
                            chips: chips,
                            filter: $filter,
                            noun: "new mail",
                            horizontalPadding: isCompact ? 12 : 20,
                            bottomPadding: isCompact ? 4 : 12
                        )
                    } else {
                        Spacer()
                    }
                    if !unreadShown.isEmpty {
                        Button("Mark All as Read", systemImage: "envelope.open") {
                            Task { await model.setRead(true, threadIDs: unreadShown) }
                        }
                        .controlSize(.small)
                        .fixedSize()
                        .padding(.trailing, isCompact ? 12 : 20)
                        .padding(.bottom, 12)
                        .help(filter == nil ? "Mark every new email as read" : "Mark the new mail in this lane as read")
                    }
                }
                .padding(.top, 10)
            }
            list(shown)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.canvasBackground)
        .onChange(of: Set(unread.map(\.id)), initial: true) { old, ids in
            guard isActive else { return }
            // Whatever is unread when the tab opens is just the list; what arrives after blooms.
            let arrived = kept.isEmpty ? [] : ids.subtracting(old).subtracting(kept)
            kept.formUnion(ids)
            guard !arrived.isEmpty, arrived.count <= 8 else { return }
            fresh.formUnion(arrived)
            Task {
                try? await Task.sleep(for: .seconds(2.4))
                fresh.subtract(arrived)
            }
        }
        .onChange(of: isActive) { _, active in
            if active {
                kept = Set(unread.map(\.id))
                order = shown.map(\.id)
            } else {
                kept = []
                filter = nil
            }
        }
        .onChange(of: shown.map(\.id), initial: true) { _, ids in
            if isActive { order = ids }
        }
        .onChange(of: model.selectedInboxID) {
            kept = []
            filter = nil
        }
        // The rows deal in when the tab opens and again each time a lane is picked.
        .task(id: filter) {
            dealing = true
            try? await Task.sleep(for: .seconds(0.9))
            dealing = false
        }
    }

    // MARK: List

    @ViewBuilder
    private func list(_ shown: [ThreadSummary]) -> some View {
        ScrollView {
            if shown.isEmpty {
                QuietEmptyState(
                    title: "Nothing new",
                    detail: "Unread mail from every lane is collected here, with the lane it was sorted into.",
                    systemImage: "envelope.open"
                )
                .containerRelativeFrame([.horizontal, .vertical])
            } else {
                LazyVStack(spacing: isCompact ? 8 : 6) {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, thread in
                        MailRow(
                            thread: thread,
                            info: ColumnInfo(column: model.column(of: thread), model: model),
                            isOpen: selectedThreadID.map { model.members(of: $0).contains(thread.id) } ?? false,
                            isCompact: isCompact,
                            // Who sorted it there, where the sorter did.
                            note: model.sortCredit(for: thread),
                            noteHelp: model.decisions[thread.id]?.reason ?? ""
                        )
                        .arrivalBloom(ColumnInfo(column: model.column(of: thread), model: model).color, isActive: fresh.contains(thread.id))
                        .onTapGesture {
                            // Snapshot the visible list before opening so the iOS reader pager
                            // always opens the exact tapped email even if a refresh is in flight.
                            order = shown.map(\.id)
                            selectedThreadID = thread.id
                        }
                        .contextMenu { ThreadMenu(thread: thread) }
                        .dealsIn(index: index, isActive: dealing)
                        .transition(reduceMotion ? .opacity : .filed(delayed: false))
                    }
                }
                .padding(.horizontal, isCompact ? 12 : 16)
                .padding(.vertical, isCompact ? 10 : 16)
                .frame(maxWidth: 820)
                .frame(maxWidth: .infinity)
                .animation(.spring(duration: 0.5, bounce: 0.28), value: shown.map(\.id))
                // A different lane is a different list: its rows are made afresh, so they deal in.
                .id(filter)
            }
        }
        .scrollIndicators(shown.isEmpty ? .hidden : .automatic)
        #if os(iOS)
        .scrollBounceBehavior(.always)
        #endif
        .refreshable { await model.refresh() }
    }
}
