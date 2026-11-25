import SwiftUI

struct ThreadCard: View {
    let thread: ThreadSummary
    let isSelected: Bool
    var decision: TriageDecision? = nil
    /// Ticked as one of the threads about to be merged.
    var isMarked = false
    /// Landed in its lane a moment ago (filed, moved, or just in), so it blooms.
    var justArrived = false
    @Environment(AppModel.self) private var model
    @Environment(\.boardTextScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    private static let corner: CGFloat = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if !thread.read {
                    // Unread mail carries a little of its lane's light.
                    GlowDot(color: laneColor)
                        .accessibilityLabel("Unread")
                }
                Text(model.senderName(of: thread))
                    .font(.scaled(.subheadline, scale, weight: thread.read ? .medium : .bold))
                    .foregroundStyle(thread.read ? .secondary : .primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(thread.receivedAt.mailboxStyle)
                    .font(.scaled(.caption, scale, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Text(thread.subject?.isEmpty == false ? thread.subject! : "(no subject)")
                .font(.scaled(.callout, scale, weight: thread.read ? .regular : .semibold))
                .foregroundStyle(thread.read ? .secondary : .primary)
                .lineSpacing(1.5)
                .lineLimit(2)
                .multilineTextAlignment(.leading)

            let merged = model.mergeCount(for: thread.id)
            let noteCount = model.notes(for: thread.id).count
            let inboxBadge = model.inboxBadge(for: model.inboxID(for: thread.id))
            if thread.hasAttachment || thread.emailCount > 1 || decision != nil || merged > 1 || noteCount > 0 || inboxBadge != nil {
                HStack(spacing: 8) {
                    if let inboxBadge {
                        InboxBadge(
                            label: inboxBadge.label,
                            colorHex: inboxBadge.colorHex,
                            fullAddress: model.inbox(for: thread.id)?.emailAddress
                        )
                    }
                    if thread.hasAttachment {
                        Image(systemName: "paperclip")
                    }
                    if thread.emailCount > 1 {
                        Label("\(thread.emailCount)", systemImage: "bubble.left.and.bubble.right")
                    }
                    if merged > 1 {
                        Label("\(merged)", systemImage: "arrow.triangle.merge")
                            .help("\(merged) threads merged into one")
                    }
                    if noteCount > 0 {
                        Image(systemName: "note.text")
                            .foregroundStyle(.yellow)
                            .help(noteCount == 1 ? "Has a note" : "Has \(noteCount) notes")
                    }
                    if let decision {
                        Spacer(minLength: 0)
                        decisionBadge(decision)
                    }
                }
                .font(.scaled(.caption, scale, design: .rounded))
                .foregroundStyle(.secondary)
            }

            if let otp = model.recentOTP(for: thread) {
                CopyOTPPill(otp: otp, accentColor: laneColor, compact: true)
                    .padding(.top, 2)
            }

            ActionChip(thread: thread)
        }
        #if os(iOS)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        #else
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        #endif
        .frame(maxWidth: .infinity, alignment: .leading)
        // Mail you've read sits back; unread mail is the brighter surface.
        .background(Color.cardBackground.opacity(thread.read ? 0.55 : 1), in: RoundedRectangle(cornerRadius: Self.corner))
        .overlay {
            RoundedRectangle(cornerRadius: Self.corner)
                .strokeBorder(rim, lineWidth: isSelected ? 1.5 : 1)
        }
        // The light is the lane's, not the system accent: under the pointer, when picked, and
        // around the open email.
        .softGlow(laneColor, cornerRadius: Self.corner, radius: 12, opacity: glow)
        .background { paperEdges }
        .shadow(color: .black.opacity(thread.read ? 0.03 : 0.07), radius: 1.5, y: 1)
        .arrivalBloom(laneColor, cornerRadius: Self.corner, isActive: justArrived || justSorted)
        .padding(.bottom, CGFloat(sheetsBeneath) * Self.edgeStep)
        .scaleEffect(hovering && !reduceMotion ? 1.012 : 1)
        .offset(y: hovering && !reduceMotion ? -2 : 0)
        .animation(.spring(duration: 0.35, bounce: 0.4), value: hovering)
        .animation(.smooth(duration: 0.3), value: isSelected)
        .animation(.smooth(duration: 0.3), value: isMarked)
        .onHover { hovering = $0 }
        .overlay(alignment: .topTrailing) {
            if isMarked {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.white, .tint)
                    .font(.title3)
                    .padding(-6)
                    .transition(.scale.combined(with: .opacity))
                    .accessibilityLabel("Selected")
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: Self.corner))
    }

    /// The card's edge: its lane's color, stronger the more the card is in play.
    private var rim: AnyShapeStyle {
        if isSelected { return AnyShapeStyle(laneColor.opacity(0.95)) }
        if isMarked { return AnyShapeStyle(laneColor.opacity(0.75)) }
        if hovering { return AnyShapeStyle(laneColor.opacity(0.6)) }
        return thread.read ? AnyShapeStyle(.separator.opacity(0.5)) : AnyShapeStyle(laneColor.opacity(0.24))
    }

    /// How much of the lane's light spills from behind the card.
    private var glow: Double {
        if isSelected { return 0.45 }
        if isMarked { return 0.3 }
        return hovering ? 0.32 : 0
    }

    private static let edgeStep: CGFloat = 3

    private var justSorted: Bool { model.justSorted.contains(thread.id) }
    private var laneColor: Color { ColumnInfo(column: model.column(of: thread), model: model).color }

    /// A card holding several emails (a conversation, or threads you merged) sits on a little
    /// pile: one sheet showing beneath it for two or three emails, two for more.
    private var sheetsBeneath: Int {
        let emails = max(thread.emailCount, model.mergeCount(for: thread.id))
        return emails > 3 ? 2 : emails > 1 ? 1 : 0
    }

    private var paperEdges: some View {
        ZStack {
            ForEach((0..<sheetsBeneath).reversed(), id: \.self) { sheet in
                let depth = CGFloat(sheet + 1)
                RoundedRectangle(cornerRadius: Self.corner)
                    .fill(Color.cardBackground)
                    .overlay { RoundedRectangle(cornerRadius: Self.corner).strokeBorder(.separator.opacity(0.5), lineWidth: 0.5) }
                    .padding(.horizontal, depth * 5)
                    .offset(y: depth * Self.edgeStep)
                    .opacity(1 - Double(sheet) * 0.3)
            }
        }
    }

    /// Hover to see who sorted it and why. Low-confidence guesses are tooltip-only: they're often wrong.
    private func decisionBadge(_ decision: TriageDecision) -> some View {
        let verdict = decision.isSpam
            ? "Might be spam, but not sure enough to move it. Left in Inbox"
            : decision.shouldMove
            ? "Sorted into \(decision.laneName ?? "a lane")"
            : "Left in Inbox" + (decision.laneName.map { " (best guess: \($0))" } ?? "")
        if decision.isSpam {
            return AnyView(
                Label("Spam?", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .help("\(verdict).\n\(decision.reason)\nRight-click to mark it as spam.")
            )
        }
        let (icon, detail) = switch decision.source {
        case .history: ("arrow.triangle.turn.up.right.circle", "\(verdict) without asking a model.")
        case .claude: ("sparkle", "\(verdict) by Claude, \(decision.confidence.rawValue) confidence.")
        case .onDevice: ("wand.and.sparkles", "\(verdict) by the on-device model, \(decision.confidence.rawValue) confidence.")
        }
        return AnyView(Image(systemName: icon).help("\(detail)\n\(decision.reason)"))
    }
}
