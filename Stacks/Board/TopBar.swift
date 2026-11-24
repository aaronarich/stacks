#if os(macOS)
import SwiftUI

/// The top of the Mac window ("Floating Glass Stage"):
/// - Left: quiet inbox identity anchor (monogram + the inbox's address, cut short; switches
///   inboxes when you have several).
/// - Center: the 5 workspace tabs in one floating glass capsule with a sliding highlight and a
///   Lane Light unread indicator on New.
/// - Right: Archive, Spam and Trash as a second, smaller strip of tabs (the owner wanted them in
///   plain sight, not behind a menu), a whisper-quiet ⌘K trigger, and sorting progress while the
///   sorter runs.
///
/// Everything sits in the toolbar with the system's own backing turned off so all controls share
/// one height, corner radius, and glass finish.

/// One tab in a strip.
struct TopTab<ID: Hashable>: Identifiable {
    let id: ID
    let title: String
    let systemImage: String
    /// Unread count shown beside the title (New tab). Zero shows nothing.
    var badge = 0
}

/// Shared floating glass capsule finish used by the center tab strip and active right-side pill.
struct TopGlassCapsule: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background {
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [Color.white.opacity(0.085), Color.white.opacity(0.04)]
                                : [Color.white.opacity(0.92), Color.white.opacity(0.74)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            }
            .overlay {
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [Color.white.opacity(0.16), Color.white.opacity(0.06)]
                                : [Color.black.opacity(0.08), Color.black.opacity(0.06)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
            }
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.4 : 0.08), radius: colorScheme == .dark ? 10 : 6, y: 2)
    }
}

extension View {
    func topGlassCapsule() -> some View { modifier(TopGlassCapsule()) }
}

/// A strip of tabs: the workspace tabs in the center, the folders on the right. Both strips
/// share one selection, so the highlight is in whichever holds the place you're in, and slides
/// between tabs of the same strip instead of jumping.
struct TopTabs<ID: Hashable>: View {
    let tabs: [TopTab<ID>]
    @Binding var selection: ID
    @Namespace private var highlight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                TopTabButton(
                    tab: tab,
                    isSelected: tab.id == selection,
                    highlight: highlight,
                    colorScheme: colorScheme
                ) {
                    selection = tab.id
                }
            }
        }
        .padding(3)
        .topGlassCapsule()
        // Never let macOS toolbar layout compress tabs or clip the unread badge.
        .fixedSize()
        .animation(reduceMotion ? nil : .spring(duration: 0.35, bounce: 0.22), value: selection)
    }
}

private struct TopTabButton<ID: Hashable>: View {
    let tab: TopTab<ID>
    let isSelected: Bool
    let highlight: Namespace.ID
    let colorScheme: ColorScheme
    let action: () -> Void
    @State private var hovering = false

    /// Soft cool light for the New tab's unread indicator.
    private var unreadLight: Color { Color(hex: "#38A3FF") }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(tab.title)
                    .fixedSize()
                if tab.badge > 0 {
                    HStack(spacing: 4) {
                        GlowDot(color: unreadLight, size: 6)
                        Text("\(tab.badge)")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .contentTransition(.numericText(value: Double(tab.badge)))
                            .animation(.snappy, value: tab.badge)
                            .pops(onIncreaseOf: tab.badge)
                            .fixedSize()
                    }
                }
            }
            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
            .foregroundStyle(isSelected || hovering ? .primary : .secondary)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background {
                if isSelected {
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: colorScheme == .dark
                                    ? [Color.white.opacity(0.19), Color.white.opacity(0.11)]
                                    : [Color.white, Color.white],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .overlay {
                            if colorScheme == .dark {
                                Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                            }
                        }
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 2, y: 1)
                        .matchedGeometryEffect(id: "highlight", in: highlight)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.2), value: hovering)
        .help(tab.badge > 0 ? "\(tab.title): \(tab.badge) unread" : tab.title)
        .accessibilityLabel(tab.badge > 0 ? "\(tab.title), \(tab.badge) unread" : tab.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Quiet left-side inbox anchor for the Mac top bar: monogram + the inbox's email address,
/// switching inboxes when more than one is connected. Replaces the heavy system glass capsule
/// and redundant title.
struct TopInboxButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    /// How much of the address the bar shows before cutting it off.
    private static let addressLimit = 15

    /// The open inbox's email address, cut to about fifteen characters so the bar stays quiet.
    /// The whole address is in the tooltip and in the menu.
    private var shortAddress: String {
        guard let address = model.selectedInbox?.emailAddress, !address.isEmpty else { return "Stacks" }
        return address.count > Self.addressLimit ? address.prefix(Self.addressLimit) + "…" : address
    }

    private var initial: String {
        shortAddress.first.map { String($0).uppercased() } ?? "S"
    }

    var body: some View {
        Group {
            if model.inboxes.count > 1 {
                Menu {
                    ForEach(model.inboxes) { inbox in
                        Button {
                            Task { await model.switchInbox(to: inbox.id) }
                        } label: {
                            if inbox.id == model.selectedInboxID {
                                Label(menuTitle(for: inbox), systemImage: "checkmark")
                            } else {
                                Text(menuTitle(for: inbox))
                            }
                        }
                    }

                    if let current = model.selectedInbox {
                        Divider()
                        if model.defaultInboxID == current.id {
                            Button("Stop Opening to \(current.displayName)") { model.defaultInboxID = nil }
                        } else {
                            Button("Always Open to \(current.displayName)") { model.defaultInboxID = current.id }
                        }
                    }
                } label: {
                    pill(showsChevron: true)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .help("\(model.selectedInbox?.emailAddress ?? "Switch inbox") (⌘1–⌘9)")
            } else {
                pill(showsChevron: false)
                    .help(model.selectedInbox?.emailAddress ?? "Stacks")
            }
        }
        .fixedSize()
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.2), value: hovering)
    }

    private func pill(showsChevron: Bool) -> some View {
        HStack(spacing: 7) {
            Text(initial)
                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                .foregroundStyle(.primary.opacity(0.9))
                .frame(width: 20, height: 20)
                .background(
                    .primary.opacity(colorScheme == .dark ? 0.12 : 0.09),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(.primary.opacity(colorScheme == .dark ? 0.12 : 0.06), lineWidth: 0.5)
                }

            Text(shortAddress)
                .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary.opacity(hovering ? 1 : 0.82))
                .lineLimit(1)

            if showsChevron {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, showsChevron ? 10 : 8)
        .frame(height: 32)
        .background(
            .primary.opacity(showsChevron && hovering ? 0.08 : 0),
            in: Capsule()
        )
        .contentShape(Capsule())
    }

    private func menuTitle(for inbox: Inbox) -> String {
        var title = inbox.displayName
        if inbox.displayName != inbox.emailAddress { title += " · \(inbox.emailAddress)" }
        if inbox.unread > 0 { title += " (\(inbox.unread))" }
        return title
    }
}

/// Whisper-quiet ⌘K trigger on the right side of the Mac top bar.
struct TopSearchButton: View {
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                Text("⌘K")
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .fixedSize()
            }
            .foregroundStyle(hovering ? .primary : .secondary)
            .padding(.horizontal, 11)
            .frame(height: 32)
            .background(
                .primary.opacity(hovering ? (colorScheme == .dark ? 0.09 : 0.07) : (colorScheme == .dark ? 0.04 : 0.035)),
                in: Capsule()
            )
            .overlay {
                Capsule().strokeBorder(
                    .primary.opacity(hovering ? 0.18 : 0.1),
                    lineWidth: 0.75
                )
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.2), value: hovering)
        .help("Search mail or run a command (⌘K)")
        .accessibilityLabel("Command Palette")
    }
}
#endif
