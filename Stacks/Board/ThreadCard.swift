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
                        .accessibilityLabel("Unread")
                }
                Text(thread.sender?.displayName ?? "Unknown sender")
                    .font(.scaled(.subheadline, scale, weight: thread.read ? .regular : .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(thread.receivedAt.mailboxStyle)
                    .font(.scaled(.caption, scale))
                    .foregroundStyle(.secondary)
            }

            Text(thread.subject?.isEmpty == false ? thread.subject! : "(no subject)")
                .font(.scaled(.callout, scale))
                .foregroundStyle(thread.read ? .secondary : .primary)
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
                .font(.scaled(.caption, scale))
                .foregroundStyle(.secondary)
            }

            ActionChip(thread: thread)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator.opacity(0.5)), lineWidth: isSelected ? 2 : 0.5)
        }
        .overlay(alignment: .topTrailing) {
            if isMarked {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.white, .tint)
                    .font(.title3)
                    .padding(-6)
                    .accessibilityLabel("Selected to merge")
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 10))
    }

    /// Hover to see who sorted it and why. Low-confidence guesses are tooltip-only: they're often wrong.
    private func decisionBadge(_ decision: TriageDecision) -> some View {
        let verdict = decision.shouldMove
            ? "Sorted into \(decision.laneName ?? "a lane")"
            : "Left in Inbox" + (decision.laneName.map { " (best guess: \($0))" } ?? "")
        let (icon, detail) = switch decision.source {
        case .history: ("arrow.triangle.turn.up.right.circle", "\(verdict) without asking a model.")
        case .claude: ("sparkle", "\(verdict) by Claude, \(decision.confidence.rawValue) confidence.")
        case .onDevice: ("wand.and.sparkles", "\(verdict) by the on-device model, \(decision.confidence.rawValue) confidence.")
        }
        return Image(systemName: icon).help("\(detail)\n\(decision.reason)")
    }
}
