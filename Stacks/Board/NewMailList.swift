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
    /// Mail that has been unread at some point since the tab opened.
    @State private var kept: Set<String> = []
    /// Mail that turned up while the tab was open; it blooms as it lands.
    @State private var fresh: Set<String> = []
    /// The lane picked from the chips, if any.
    @State private var filter: Column?
    /// True for a moment after the list changes wholesale, while its rows deal in.
    @State private var dealing = true

    private struct Stack: Identifiable {
        let column: Column
        let info: ColumnInfo
        let unread: Int
        var id: String { column.id }
    }

    private var isCompact: Bool {
        #if os(iOS)
        sizeClass == .compact
        #else
        false
        #endif
    }

    var body: some View {
        let cards = model.columns.flatMap { model.threads(in: $0) }
        let unread = cards.filter { !$0.read }
        let listed = cards.filter { !$0.read || kept.contains($0.id) }.sorted { $0.receivedAt > $1.receivedAt }
        let shown = filter.map { lane in listed.filter { model.column(of: $0) == lane } } ?? listed
        let stacks = model.columns.compactMap { column -> Stack? in
            let count = unread.count { model.column(of: $0) == column }
            guard count > 0 || column == filter else { return nil }
            return Stack(column: column, info: ColumnInfo(column: column, model: model), unread: count)
        }
        let unreadShown = shown.filter { !$0.read }.map(\.id)

        VStack(spacing: 0) {
            header(total: unread.count, unreadShown: unreadShown)
            if !stacks.isEmpty {
                chips(stacks)
            }
            Divider()
            list(shown)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.columnBackground.opacity(0.4))
        .onChange(of: Set(unread.map(\.id)), initial: true) { old, ids in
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
        .onChange(of: shown.map(\.id), initial: true) { _, ids in order = ids }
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

    // MARK: Header

    private func header(total: Int, unreadShown: [String]) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "envelope.badge").foregroundStyle(.secondary)
            Text("New").font(.system(.title2, design: .rounded, weight: .bold))
            if total > 0 {
                Text(isCompact ? "\(total)" : "\(total) unread, newest first")
                    .font(.system(.subheadline, design: .rounded, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText(value: Double(total)))
                    .animation(.snappy, value: total)
            }
            Spacer()
            if !unreadShown.isEmpty {
                Button("Mark All as Read", systemImage: "envelope.open") {
                    Task { await model.setRead(true, threadIDs: unreadShown) }
                }
                .controlSize(.small)
                .help(filter == nil ? "Mark every new email as read" : "Mark the new mail in this lane as read")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    /// A chip for each lane holding new mail: its dot, its name, how much. Picking one shows
    /// only that lane's mail.
    private func chips(_ stacks: [Stack]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(stacks) { stack in
                    let picked = filter == stack.column
                    Button {
                        pick(stack.column)
                    } label: {
                        HStack(spacing: 7) {
                            GlowDot(color: stack.info.color)
                            Text(stack.info.title)
                            Text("\(stack.unread)")
                                .foregroundStyle(.secondary)
                                .contentTransition(.numericText(value: Double(stack.unread)))
                                .animation(.snappy, value: stack.unread)
                                .pops(onIncreaseOf: stack.unread)
                        }
                        .font(.system(.subheadline, design: .rounded, weight: picked ? .bold : .semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(stack.info.color.opacity(picked ? 0.3 : 0.14), in: Capsule())
                        .overlay { Capsule().strokeBorder(stack.info.color.opacity(picked ? 0.7 : 0), lineWidth: 1) }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .opacity(filter == nil || picked ? 1 : 0.5)
                    .help(picked ? "Show new mail from every lane" : "Show only new mail in \(stack.info.title)")
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
            .animation(.smooth(duration: 0.25), value: filter)
        }
    }

    /// Picking the lane that's already picked goes back to all of them.
    private func pick(_ column: Column) {
        filter = filter == column ? nil : column
    }

    // MARK: List

    @ViewBuilder
    private func list(_ shown: [ThreadSummary]) -> some View {
        if shown.isEmpty {
            QuietEmptyState(
                title: "Nothing new",
                detail: "Unread mail from every lane is collected here, with the lane it was sorted into.",
                systemImage: "envelope.open"
            )
        } else {
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, thread in
                        NewMailRow(
                            thread: thread,
                            info: ColumnInfo(column: model.column(of: thread), model: model),
                            isOpen: selectedThreadID.map { model.members(of: $0).contains(thread.id) } ?? false,
                            isCompact: isCompact
                        )
                        .arrivalBloom(ColumnInfo(column: model.column(of: thread), model: model).color, isActive: fresh.contains(thread.id))
                        .onTapGesture { selectedThreadID = thread.id }
                        .contextMenu { ThreadMenu(thread: thread) }
                        .dealsIn(index: index, isActive: dealing)
                        .transition(reduceMotion ? .opacity : .filed(delayed: false))
                    }
                }
                .padding(.horizontal, isCompact ? 12 : 16)
                .padding(.vertical, isCompact ? 8 : 16)
                .frame(maxWidth: 820)
                .frame(maxWidth: .infinity)
                .animation(.spring(duration: 0.5, bounce: 0.28), value: shown.map(\.id))
                // A different lane is a different list: its rows are made afresh, so they deal in.
                .id(filter)
            }
            .refreshable { await model.refresh() }
        }
    }
}

/// One email in the New tab: who it's from and what about, then the lane it's in, who sorted
/// it there, and when it came.
private struct NewMailRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let thread: ThreadSummary
    let info: ColumnInfo
    let isOpen: Bool
    let isCompact: Bool
    @State private var hovering = false

    var body: some View {
        let sender = model.senderName(of: thread)
        let credit = model.sortCredit(for: thread)

        HStack(spacing: 12) {
            // Mail you've since read keeps its place, with its light out.
            if thread.read {
                Circle().fill(info.color.opacity(0.3)).frame(width: 7, height: 7)
            } else {
                GlowDot(color: info.color).accessibilityLabel("Unread")
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(sender)
                    .font(.subheadline.weight(thread.read ? .medium : .bold))
                    .foregroundStyle(thread.read ? .secondary : .primary)
                    .lineLimit(1)
                Text(thread.subject?.isEmpty == false ? thread.subject! : "(no subject)")
                    .font(.callout.weight(thread.read ? .regular : .semibold))
                    .foregroundStyle(thread.read ? .secondary : .primary)
                    .lineLimit(1)
                if isCompact { laneChip }
            }

            Spacer(minLength: 8)

            if !isCompact {
                VStack(alignment: .trailing, spacing: 4) {
                    laneChip
                    if let credit {
                        Text(credit)
                            .font(.system(.caption2, design: .rounded, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(model.decisions[thread.id]?.reason ?? "")
                    }
                }
            }
            Text(thread.receivedAt.mailboxStyle)
                .font(.system(.caption, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 52, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.cardBackground.opacity(thread.read ? 0.55 : 1), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(info.color.opacity(isOpen ? 0.95 : hovering ? 0.6 : thread.read ? 0.08 : 0.2), lineWidth: isOpen ? 1.5 : 1)
        }
        .softGlow(info.color, cornerRadius: 12, radius: 12, opacity: isOpen ? 0.45 : hovering ? 0.3 : 0)
        .offset(x: hovering && !reduceMotion ? 3 : 0)
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .animation(.spring(duration: 0.35, bounce: 0.4), value: hovering)
        .animation(.smooth(duration: 0.3), value: isOpen)
        .onHover { hovering = $0 }
    }

    /// The lane the email is in, in that lane's color.
    private var laneChip: some View {
        Text(info.title)
            .font(.system(.caption, design: .rounded, weight: .bold))
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(info.color.opacity(0.22), in: Capsule())
            .accessibilityLabel("In \(info.title)")
    }
}
