import SwiftUI

struct ThreadCard: View {
    let thread: ThreadSummary
    let isSelected: Bool
    var decision: TriageDecision? = nil
    /// Ticked as one of the threads about to be merged.
    var isMarked = false
    @Environment(AppModel.self) private var model
    @Environment(\.boardTextScale) private var scale

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if !thread.read {
                    Circle()
                        .fill(.tint)
                        .frame(width: 7, height: 7)
                        // Unread mail carries a little light of its own.
                        .shadow(color: Color.accentColor.opacity(0.7), radius: 3)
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
            if thread.hasAttachment || thread.emailCount > 1 || decision != nil || merged > 1 || noteCount > 0 {
                HStack(spacing: 8) {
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

            ActionChip(thread: thread)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isSelected ? AnyShapeStyle(.tint.opacity(0.9)) : AnyShapeStyle(.separator.opacity(0.5)), lineWidth: isSelected ? 1.5 : 0.5)
        }
        // The open card and picked cards glow softly instead of wearing a heavy outline.
        .softGlow(.accentColor, opacity: isSelected ? 0.4 : isMarked ? 0.28 : 0)
        .background { paperEdges }
        .liftsOnHover()
        .padding(.bottom, CGFloat(sheetsBeneath) * Self.edgeStep)
        .overlay {
            if justSorted {
                // A bloom of the lane's color that fades, rather than a hard outline.
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(laneColor, lineWidth: 3)
                    .blur(radius: 6)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(laneColor.opacity(0.7), lineWidth: 1)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                SparkleBurst(color: laneColor)
            }
        }
        .animation(.easeInOut(duration: 0.8), value: justSorted)
        .animation(.smooth(duration: 0.3), value: isSelected)
        .animation(.smooth(duration: 0.3), value: isMarked)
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
        .contentShape(RoundedRectangle(cornerRadius: 10))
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
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.cardBackground)
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.separator.opacity(0.5), lineWidth: 0.5) }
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
