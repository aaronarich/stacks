#if os(macOS)
import AppKit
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
/// switching inboxes when more than one is connected. Uses a plain Button + popover rather than
/// a toolbar Menu so macOS never collapses the HStack down to a single letter.
struct TopInboxButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false
    @State private var showingPicker = false

    /// How much of the address the bar shows before cutting it off.
    private static let addressLimit = 18

    /// The open inbox's email address, cut short so the bar stays quiet.
    /// The whole address is in the tooltip and in the picker.
    private var shortAddress: String {
        if model.isUnified { return "All Inboxes" }
        guard let address = model.selectedInbox?.emailAddress, !address.isEmpty else { return "Stacks" }
        return address.count > Self.addressLimit ? address.prefix(Self.addressLimit) + "…" : address
    }

    private var initial: String {
        shortAddress.first.map { String($0).uppercased() } ?? "S"
    }

    private var totalUnread: Int {
        model.inboxes.reduce(0) { $0 + $1.unread }
    }

    var body: some View {
        Group {
            if model.inboxes.count > 1 {
                Button {
                    showingPicker.toggle()
                } label: {
                    pill(showsChevron: true)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showingPicker, arrowEdge: .bottom) {
                    inboxPopover
                }
                .help(model.isUnified
                      ? "All Inboxes (\(model.inboxes.count) mailboxes) · ⌥⌘0, ⌘1–⌘9"
                      : "\(model.selectedInbox?.emailAddress ?? "Switch inbox") (⌥⌘0, ⌘1–⌘9)")
            } else {
                pill(showsChevron: false)
                    .help(model.selectedInbox?.emailAddress ?? "Stacks")
            }
        }
        .fixedSize()
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.2), value: hovering)
    }

    private var inboxPopover: some View {
        VStack(alignment: .leading, spacing: 2) {
            if model.inboxes.count > 1 {
                let isUnified = model.isUnified
                Button {
                    showingPicker = false
                    Task { await model.switchInbox(to: AppModel.allInboxesID) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .opacity(isUnified ? 1 : 0)
                            .frame(width: 14)
                        Image(systemName: "tray.2.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("All Inboxes")
                                .font(.system(size: 12.5, weight: isUnified ? .semibold : .medium))
                            Text("\(model.inboxes.count) mailboxes combined")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        if totalUnread > 0 {
                            Text("\(totalUnread)")
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.primary.opacity(isUnified ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)

                Divider().padding(.vertical, 4)
            }

            ForEach(model.inboxes) { inbox in
                let isSelected = inbox.id == model.selectedInboxID
                Button {
                    showingPicker = false
                    Task { await model.switchInbox(to: inbox.id) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .opacity(isSelected ? 1 : 0)
                            .frame(width: 14)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(inbox.displayName)
                                .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                            if inbox.displayName != inbox.emailAddress {
                                Text(inbox.emailAddress)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 12)
                        if inbox.unread > 0 {
                            Text("\(inbox.unread)")
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.primary.opacity(isSelected ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
            }

            if let currentID = model.selectedInboxID {
                let currentName = model.isUnified ? "All Inboxes" : (model.selectedInbox?.displayName ?? "this inbox")
                Divider().padding(.vertical, 4)
                let isDefault = model.defaultInboxID == currentID
                Button {
                    showingPicker = false
                    model.defaultInboxID = isDefault ? nil : currentID
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: isDefault ? "pin.slash" : "pin")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                        Text(isDefault ? "Stop Opening to \(currentName)" : "Always Open to \(currentName)")
                            .font(.system(size: 12))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        .frame(minWidth: 240)
    }

    private func pill(showsChevron: Bool) -> some View {
        HStack(spacing: 7) {
            Group {
                if model.isUnified {
                    Image(systemName: "tray.2.fill")
                        .font(.system(size: 10, weight: .semibold))
                } else {
                    Text(initial)
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                }
            }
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
                .foregroundStyle(.primary.opacity(hovering || showingPicker ? 1 : 0.82))
                .lineLimit(1)
                .fixedSize()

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
            .primary.opacity(showsChevron && (hovering || showingPicker) ? 0.08 : 0),
            in: Capsule()
        )
        .contentShape(Capsule())
    }
}

/// Compact compose trigger on the right side of the Mac top bar, matching `TopSearchButton`.
struct TopComposeButton: View {
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 11.5, weight: .semibold))
                Text("New")
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .fixedSize()
            }
            .foregroundStyle(.primary.opacity(hovering ? 1 : 0.85))
            .padding(.horizontal, 11)
            .frame(height: 32)
            .background(
                .primary.opacity(hovering ? (colorScheme == .dark ? 0.14 : 0.1) : (colorScheme == .dark ? 0.08 : 0.06)),
                in: Capsule()
            )
            .overlay {
                Capsule().strokeBorder(
                    .primary.opacity(hovering ? 0.22 : 0.13),
                    lineWidth: 0.75
                )
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.2), value: hovering)
        .help("New Message (⌘N)")
        .accessibilityLabel("New Message")
    }
}

/// Quiet refresh trigger on the right side of the Mac top bar, matching `TopSearchButton` and
/// giving immediate visual feedback when pressing ⌘R or clicking Refresh.
struct TopRefreshButton: View {
    let isRefreshing: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Group {
                if isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .semibold))
                }
            }
            .foregroundStyle(hovering ? .primary : .secondary)
            .frame(width: 32, height: 32)
            .background(
                .primary.opacity(hovering ? (colorScheme == .dark ? 0.09 : 0.07) : (colorScheme == .dark ? 0.04 : 0.035)),
                in: Circle()
            )
            .overlay {
                Circle().strokeBorder(
                    .primary.opacity(hovering ? 0.18 : 0.1),
                    lineWidth: 0.75
                )
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isRefreshing)
        .fixedSize()
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.2), value: hovering)
        .help(isRefreshing ? "Refreshing…" : "Refresh & Sort New Mail (⌘R)")
        .accessibilityLabel("Refresh and Sort")
    }
}

/// Quiet status pill shown on the Mac top bar only after ~2 minutes of awake retries still can't
/// reach Resend (or on a manual refresh while offline). Clicking retries immediately.
struct TopOfflineButton: View {
    let since: Date
    let isRefreshing: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "wifi.slash")
                        .font(.system(size: 11, weight: .semibold))
                }
                Text(isRefreshing ? "Retrying…" : "Offline")
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .fixedSize()
            }
            .foregroundStyle(Color.orange)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(
                Color.orange.opacity(hovering ? (colorScheme == .dark ? 0.22 : 0.16) : (colorScheme == .dark ? 0.14 : 0.1)),
                in: Capsule()
            )
            .overlay {
                Capsule().strokeBorder(
                    Color.orange.opacity(hovering ? 0.5 : 0.32),
                    lineWidth: 0.75
                )
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isRefreshing)
        .fixedSize()
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.2), value: hovering)
        .help("Can't reach Resend (offline since \(since.formatted(date: .omitted, time: .shortened))). Retrying automatically — click to retry now.")
        .accessibilityLabel("Offline, click to retry")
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

/// Makes double-clicking empty space in the Mac top bar fill the screen (and double-clicking again
/// restore the previous window size), respecting macOS's title-bar double-click setting when set to
/// Minimize or None. Needed because hiding the system titlebar with `.toolbar(removing: .title)`
/// and custom SwiftUI toolbar items bypasses or mis-sizes AppKit's default zoom action.
extension View {
    func titlebarDoubleClickFillsWindow() -> some View {
        background { TitlebarDoubleClickMonitor() }
    }
}

private struct TitlebarDoubleClickMonitor: NSViewRepresentable {
    func makeNSView(context: Context) -> TitlebarMonitorView { TitlebarMonitorView() }
    func updateNSView(_ view: TitlebarMonitorView, context: Context) {}

    final class TitlebarMonitorView: NSView {
        private var downMonitor: Any?
        private var upMonitor: Any?
        private var lastMouseDownPoint: NSPoint?
        private var savedFrame: NSRect?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitors()
            guard window != nil else { return }

            downMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                if let self, event.window === self.window {
                    self.lastMouseDownPoint = event.locationInWindow
                }
                return event
            }

            upMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
                guard let self, self.handleDoubleClickIfEmptyTitlebar(event) else { return event }
                return nil
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { removeMonitors() }
            super.viewWillMove(toWindow: newWindow)
        }

        private func removeMonitors() {
            if let downMonitor { NSEvent.removeMonitor(downMonitor) }
            if let upMonitor { NSEvent.removeMonitor(upMonitor) }
            downMonitor = nil
            upMonitor = nil
        }

        private func handleDoubleClickIfEmptyTitlebar(_ event: NSEvent) -> Bool {
            guard let window, event.window === window,
                  event.clickCount == 2,
                  window.attachedSheet == nil,
                  !window.styleMask.contains(.fullScreen) else { return false }

            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                .subtracting([.capsLock, .numericPad, .function])
            guard modifiers.isEmpty else { return false }

            let point = event.locationInWindow
            // Ignore double-click if the pointer moved between mouse-down and mouse-up (a drag).
            if let down = lastMouseDownPoint, hypot(point.x - down.x, point.y - down.y) > 6 {
                return false
            }

            // Must be inside the titlebar/toolbar band at the top of the window. With
            // `.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)`, `contentLayoutRect.maxY`
            // can reach the window's top edge, so also measure from the visible toolbar items.
            let visibleItemRects: [NSRect] = (window.toolbar?.visibleItems ?? []).compactMap { item in
                guard item.itemIdentifier != .flexibleSpace,
                      item.itemIdentifier != .space,
                      let view = item.view, !view.isHidden else { return nil }
                return view.convert(view.bounds, to: nil)
            }
            let toolbarMinY = visibleItemRects.map(\.minY).min()
            let fallbackMinY = window.frame.height - 60
            let titlebarMinY = min(window.contentLayoutRect.maxY, toolbarMinY ?? fallbackMinY)

            guard point.y >= titlebarMinY,
                  point.y <= window.frame.height,
                  point.x >= 0,
                  point.x <= window.frame.width else { return false }

            // Never intercept double-clicks on traffic-light buttons or visible toolbar controls.
            for kind: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                if let button = window.standardWindowButton(kind),
                   button.convert(button.bounds, to: nil).insetBy(dx: -4, dy: -4).contains(point) {
                    return false
                }
            }
            if visibleItemRects.contains(where: { $0.contains(point) }) {
                return false
            }
            if let frameView = window.contentView?.superview,
               let hit = frameView.hitTest(point),
               isToolbarControl(hit, in: window) {
                return false
            }

            let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")
            switch action {
            case "None":
                return false
            case "Minimize":
                window.miniaturize(nil)
                return true
            default:
                toggleFill(window)
                return true
            }
        }

        /// True only when `view` is a real control or SwiftUI view inside the titlebar/toolbar
        /// (ignoring `window.contentView`, which sits behind a transparent full-size toolbar).
        private func isToolbarControl(_ view: NSView, in window: NSWindow) -> Bool {
            if let contentView = window.contentView, view.isDescendant(of: contentView) {
                return false
            }
            var current: NSView? = view
            while let candidate = current {
                if candidate is NSControl { return true }
                let name = String(describing: type(of: candidate))
                if name.contains("Hosting") { return true }
                current = candidate.superview
            }
            return false
        }

        private func toggleFill(_ window: NSWindow) {
            guard let screen = window.screen ?? NSScreen.main else { return }
            let target = screen.visibleFrame
            let current = window.frame
            let isFilled = abs(current.minX - target.minX) <= 4
                && abs(current.maxX - target.maxX) <= 4
                && abs(current.minY - target.minY) <= 4
                && abs(current.maxY - target.maxY) <= 4

            if isFilled {
                if let restore = savedFrame {
                    savedFrame = nil
                    window.setFrame(restore, display: true, animate: true)
                } else {
                    let width = min(1320, target.width * 0.85)
                    let height = min(840, target.height * 0.85)
                    let centered = NSRect(
                        x: target.midX - width / 2,
                        y: target.midY - height / 2,
                        width: width,
                        height: height
                    )
                    window.setFrame(centered, display: true, animate: true)
                }
            } else {
                savedFrame = current
                window.setFrame(target, display: true, animate: true)
            }
        }
    }
}
#endif
