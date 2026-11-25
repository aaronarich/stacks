import SwiftUI

/// The pieces the plain mail lists share (the New tab, and Archive, Spam and Trash): a row of
/// lane chips to narrow the list, and the row that shows one email in its lane's light.

/// A lane as a chip above a list: its dot, its name, and how much of the list is in it.
struct LaneChip: Identifiable {
    let column: Column
    let info: ColumnInfo
    let count: Int
    var id: String { column.id }
}

/// Chips for the lanes a list's mail is in. Picking one shows only that lane's mail; picking
/// it again goes back to everything.
struct LaneChips: View {
    let chips: [LaneChip]
    @Binding var filter: Column?
    /// What the list holds, for the tooltip: "new mail", "archived mail".
    var noun = "mail"
    var horizontalPadding: CGFloat = 20
    var bottomPadding: CGFloat = 12

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(chips) { chip in
                    let picked = filter == chip.column
                    Button {
                        filter = picked ? nil : chip.column
                    } label: {
                        HStack(spacing: 7) {
                            GlowDot(color: chip.info.color)
                            Text(chip.info.title)
                            Text("\(chip.count)")
                                .foregroundStyle(.secondary)
                                .contentTransition(.numericText(value: Double(chip.count)))
                                .animation(.snappy, value: chip.count)
                                .pops(onIncreaseOf: chip.count)
                        }
                        .font(.system(.subheadline, design: .rounded, weight: picked ? .bold : .semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(chip.info.color.opacity(picked ? 0.3 : 0.14), in: Capsule())
                        .overlay { Capsule().strokeBorder(chip.info.color.opacity(picked ? 0.7 : 0), lineWidth: 1) }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .opacity(filter == nil || picked ? 1 : 0.5)
                    .help(picked ? "Show \(noun) from every lane" : "Show only \(noun) in \(chip.info.title)")
                }
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.bottom, bottomPadding)
            .animation(.smooth(duration: 0.25), value: filter)
        }
    }
}

/// Subtle mailbox pill shown only in unified ("All Inboxes") mode so you can see at a glance
/// which Resend inbox a card, row, draft, or open email belongs to.
struct InboxBadge: View {
    let label: String
    let colorHex: String
    var fullAddress: String? = nil

    private var color: Color { Color(hex: colorHex) }

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 5.5, height: 5.5)
            Text(label)
                .lineLimit(1)
        }
        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
        .foregroundStyle(.primary.opacity(0.82))
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background(color.opacity(0.14), in: Capsule())
        .fixedSize()
        .help(fullAddress ?? label)
    }
}

/// One email in a list: who it's from and what about, then the lane it's in, a short note
/// about it, when it came, and whatever the list adds at the end (a way back to Inbox).
struct MailRow<Accessory: View>: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let thread: ThreadSummary
    let info: ColumnInfo
    let isOpen: Bool
    let isCompact: Bool
    /// Whether to name the lane. Mail that has left the board with no lane isn't "in Inbox".
    var showsLane = true
    /// A line under the lane: who sorted it, or why it's here.
    var note: String? = nil
    var noteHelp = ""
    /// Whether `accessory` renders visible controls (avoids empty footer spacing on compact cards).
    var hasAccessory = true
    @ViewBuilder var accessory: Accessory
    @State private var hovering = false

    var body: some View {
        let otp = model.recentOTP(for: thread)
        Group {
            if isCompact {
                compactBody(otp: otp)
            } else {
                wideBody(otp: otp)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, isCompact ? 12 : 10)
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

    private func compactBody(otp: OTPCode?) -> some View {
        let hasFooter = showsLane || note != nil || otp != nil || hasAccessory
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 7) {
                statusDot
                Text(model.senderName(of: thread))
                    .font(.subheadline.weight(thread.read ? .medium : .bold))
                    .foregroundStyle(thread.read ? .secondary : .primary)
                    .lineLimit(1)
                if let badge = model.inboxBadge(for: model.inboxID(for: thread.id)) {
                    InboxBadge(
                        label: badge.label,
                        colorHex: badge.colorHex,
                        fullAddress: model.inbox(for: thread.id)?.emailAddress
                    )
                }
                Spacer(minLength: 8)
                Text(thread.receivedAt.mailboxStyle)
                    .font(.system(.caption, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }

            Text(thread.subject?.isEmpty == false ? thread.subject! : "(no subject)")
                .font(.callout.weight(thread.read ? .regular : .semibold))
                .foregroundStyle(thread.read ? .secondary : .primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)

            if hasFooter {
                HStack(alignment: .center, spacing: 8) {
                    if showsLane { laneChip }
                    if let otp {
                        CopyOTPPill(otp: otp, accentColor: info.color, compact: true)
                    }
                    if let note {
                        Text(note)
                            .font(.system(.caption, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if hasAccessory {
                        accessory
                    }
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func wideBody(otp: OTPCode?) -> some View {
        HStack(spacing: 12) {
            statusDot

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(model.senderName(of: thread))
                        .font(.subheadline.weight(thread.read ? .medium : .bold))
                        .foregroundStyle(thread.read ? .secondary : .primary)
                        .lineLimit(1)
                    if let badge = model.inboxBadge(for: model.inboxID(for: thread.id)) {
                        InboxBadge(
                            label: badge.label,
                            colorHex: badge.colorHex,
                            fullAddress: model.inbox(for: thread.id)?.emailAddress
                        )
                    }
                }
                Text(thread.subject?.isEmpty == false ? thread.subject! : "(no subject)")
                    .font(.callout.weight(thread.read ? .regular : .semibold))
                    .foregroundStyle(thread.read ? .secondary : .primary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if let otp {
                CopyOTPPill(otp: otp, accentColor: info.color, compact: true)
            }

            if showsLane || note != nil {
                VStack(alignment: .trailing, spacing: 4) {
                    if showsLane { laneChip }
                    if let note {
                        Text(note)
                            .font(.system(.caption2, design: .rounded, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(noteHelp)
                    }
                }
            }
            Text(thread.receivedAt.mailboxStyle)
                .font(.system(.caption, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 52, alignment: .trailing)
            accessory
        }
    }

    @ViewBuilder
    private var statusDot: some View {
        // Mail you've read keeps its place, with its light out.
        if thread.read {
            Circle().fill(info.color.opacity(0.3)).frame(width: 7, height: 7)
        } else {
            GlowDot(color: info.color).accessibilityLabel("Unread")
        }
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

extension MailRow where Accessory == EmptyView {
    init(thread: ThreadSummary, info: ColumnInfo, isOpen: Bool, isCompact: Bool, showsLane: Bool = true, note: String? = nil, noteHelp: String = "") {
        self.init(thread: thread, info: info, isOpen: isOpen, isCompact: isCompact, showsLane: showsLane, note: note, noteHelp: noteHelp, hasAccessory: false) { EmptyView() }
    }
}
