import SwiftUI

/// The top of the Mac window, drawn by Stacks rather than by the system: the name and a strip
/// of tabs whose highlight slides to the one you pick. They sit in the window's toolbar with the
/// system's own backing turned off. There are no buttons up here (the owner didn't want them):
/// Sort Inbox, New Lane and Refresh live in the menu bar and on the keyboard.

/// One tab in the strip.
struct TopTab<ID: Hashable>: Identifiable {
    let id: ID
    let title: String
    let systemImage: String
    /// A count shown beside the title (new mail). Zero shows nothing.
    var badge = 0
    /// Drawn as its symbol alone until it's picked, to save room (Archive, Spam, Trash).
    var iconOnly = false
}

/// The strip of tabs. The highlight slides between tabs instead of jumping.
struct TopTabs<ID: Hashable>: View {
    let tabs: [TopTab<ID>]
    @Binding var selection: ID
    @Namespace private var highlight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                // A hairline sets the folders apart from the tabs you work in.
                if tab.iconOnly, tab.id == tabs.first(where: \.iconOnly)?.id {
                    Rectangle()
                        .fill(.primary.opacity(0.14))
                        .frame(width: 1, height: 14)
                        .padding(.horizontal, 4)
                }
                TopTabButton(tab: tab, isSelected: tab.id == selection, highlight: highlight, colorScheme: colorScheme) {
                    selection = tab.id
                }
            }
        }
        .padding(3)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 11))
        .animation(reduceMotion ? nil : .spring(duration: 0.35, bounce: 0.25), value: selection)
    }
}

private struct TopTabButton<ID: Hashable>: View {
    let tab: TopTab<ID>
    let isSelected: Bool
    let highlight: Namespace.ID
    let colorScheme: ColorScheme
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if tab.iconOnly {
                    Image(systemName: tab.systemImage)
                    // Once picked, it says what it is.
                    if isSelected { Text(tab.title) }
                } else {
                    Text(tab.title)
                }
                if tab.badge > 0 {
                    Text("\(tab.badge)")
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.background)
                        .contentTransition(.numericText(value: Double(tab.badge)))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.primary, in: Capsule())
                        .animation(.snappy, value: tab.badge)
                        .pops(onIncreaseOf: tab.badge)
                }
            }
            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
            .foregroundStyle(isSelected || hovering ? .primary : .secondary)
            .padding(.horizontal, tab.iconOnly && !isSelected ? 9 : 12)
            .frame(height: 26)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 8)
                        // A lit pane in dark mode, a raised white one in light.
                        .fill(colorScheme == .dark ? Color.white.opacity(0.14) : Color.white)
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0 : 0.14), radius: 2, y: 1)
                        .matchedGeometryEffect(id: "highlight", in: highlight)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.2), value: hovering)
        .help(tab.badge > 0 ? "\(tab.title): \(tab.badge) unread" : tab.title)
        .accessibilityLabel(tab.badge > 0 ? "\(tab.title), \(tab.badge) unread" : tab.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
