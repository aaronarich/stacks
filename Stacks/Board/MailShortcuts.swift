import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Gmail-style single-key shortcuts for the open email: E archives, Delete trashes, and J/K or
/// any arrow key step to the next or previous email in its stack (↓ and → forward, ↑ and ← back). ! marks it as spam.
///
/// They're plain keys, so they must never fire while you're typing (a note, the palette, a lane
/// name). On the Mac a key monitor checks for a focused text field first; menu key equivalents
/// can't, which is why these aren't menu items.
extension View {
    func mailShortcuts(
        isEnabled: Bool,
        archive: @escaping () -> Void,
        trash: @escaping () -> Void,
        spam: @escaping () -> Void,
        next: @escaping () -> Void,
        previous: @escaping () -> Void,
        reply: (() -> Void)? = nil,
        replyAll: (() -> Void)? = nil,
        forward: (() -> Void)? = nil,
        refresh: (() -> Void)? = nil,
        selectAll: (() -> Void)? = nil,
        dismiss: (() -> Void)? = nil
    ) -> some View {
        modifier(MailShortcuts(
            isEnabled: isEnabled,
            archive: archive,
            trash: trash,
            spam: spam,
            next: next,
            previous: previous,
            reply: reply,
            replyAll: replyAll,
            forward: forward,
            refresh: refresh,
            selectAll: selectAll,
            dismiss: dismiss
        ))
    }
}

private struct MailShortcuts: ViewModifier {
    let isEnabled: Bool
    let archive: () -> Void
    let trash: () -> Void
    let spam: () -> Void
    let next: () -> Void
    let previous: () -> Void
    let reply: (() -> Void)?
    let replyAll: (() -> Void)?
    let forward: (() -> Void)?
    /// ⌘R anywhere in the window (works even when a WKWebView has focus).
    let refresh: (() -> Void)?
    /// ⌘A on the board. `nil` where there are no cards to pick (a folder, the palette up).
    let selectAll: (() -> Void)?
    /// Escape: clears picked cards or closes the open email (works even when the email web view has focus).
    let dismiss: (() -> Void)?

    func body(content: Content) -> some View {
        #if os(macOS)
        content.background {
            KeyMonitor { event in
                let bareModifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.function, .numericPad, .capsLock])
                if let dismiss, event.keyCode == 53, bareModifiers.isEmpty {
                    dismiss()
                    return true
                }
                if let refresh, event.charactersIgnoringModifiers?.lowercased() == "r",
                   bareModifiers == .command {
                    refresh()
                    return true
                }
                // ⌘A picks cards. Text fields never get here (the monitor skips them), and an
                // email being read keeps ⌘A for selecting its own text.
                if let selectAll, event.charactersIgnoringModifiers?.lowercased() == "a",
                   bareModifiers == .command,
                   !String(describing: type(of: event.window?.firstResponder as Any)).contains("WK") {
                    selectAll()
                    return true
                }
                guard isEnabled else { return false }
                // Any modifier other than Fn (which Forward Delete on laptops uses) means it's
                // someone else's shortcut.
                let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.function, .numericPad])
                // "!" is typed with Shift on most layouts, so it's matched by character.
                if event.characters == "!", modifiers.subtracting(.shift).isEmpty {
                    spam()
                    return true
                }
                if let replyAll, event.charactersIgnoringModifiers?.lowercased() == "r", modifiers == .shift {
                    replyAll()
                    return true
                }
                guard modifiers.isEmpty else { return false }
                switch event.keyCode {
                case 51, 117: // Delete (Backspace) and Forward Delete
                    trash()
                case 124, 125: next() // → ↓
                case 123, 126: previous() // ← ↑
                default:
                    switch event.charactersIgnoringModifiers?.lowercased() {
                    case "e": archive()
                    case "j": next()
                    case "k": previous()
                    case "r":
                        guard let reply else { return false }
                        reply()
                    case "f":
                        guard let forward else { return false }
                        forward()
                    default: return false
                    }
                }
                return true
            }
        }
        #else
        // iPad and iPhone hardware keyboards. Text fields get typed keys before these.
        content.background {
            Group {
                Button("Archive", action: archive).keyboardShortcut("e", modifiers: [])
                Button("Move to Trash", action: trash).keyboardShortcut(.delete, modifiers: [])
                Button("Mark as Spam", action: spam).keyboardShortcut("1", modifiers: .shift)
                Button("Next Email", action: next).keyboardShortcut("j", modifiers: [])
                Button("Previous Email", action: previous).keyboardShortcut("k", modifiers: [])
                Button("Next Email", action: next).keyboardShortcut(.rightArrow, modifiers: [])
                Button("Previous Email", action: previous).keyboardShortcut(.leftArrow, modifiers: [])
                Button("Next Email", action: next).keyboardShortcut(.downArrow, modifiers: [])
                Button("Previous Email", action: previous).keyboardShortcut(.upArrow, modifiers: [])
                if let reply { Button("Reply", action: reply).keyboardShortcut("r", modifiers: []) }
                if let replyAll { Button("Reply All", action: replyAll).keyboardShortcut("r", modifiers: .shift) }
                if let forward { Button("Forward", action: forward).keyboardShortcut("f", modifiers: []) }
            }
            .disabled(!isEnabled)
            .hidden()
            if let selectAll {
                Button("Select All", action: selectAll).keyboardShortcut("a", modifiers: .command).hidden()
            }
            if let dismiss {
                Button("Close", action: dismiss).keyboardShortcut(.cancelAction).hidden()
            }
        }
        #endif
    }
}

#if os(macOS)
/// Sees key presses meant for its own window and swallows the ones `handle` returns true for.
private struct KeyMonitor: NSViewRepresentable {
    let handle: (NSEvent) -> Bool

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.handle = handle
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.handle = handle
    }

    final class MonitorView: NSView {
        var handle: ((NSEvent) -> Bool)?
        private var monitor: Any?

        // The view always leaves its window before it goes away, so this is also the cleanup.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      !event.isARepeat,
                      // A focused text field or editor (including the palette's) gets the key.
                      !(window.firstResponder is NSText),
                      // Sheets (lane editor) and alerts are their own windows; this also skips
                      // the board while one is up.
                      window.attachedSheet == nil,
                      self.handle?(event) == true
                else { return event }
                return nil
            }
        }
    }
}
#endif

extension View {
    /// Return, Enter or Escape dismisses a one-button alert. On the Mac a lone "OK" doesn't
    /// reliably answer to both keys, so while the alert is up they're caught here.
    func alertDismissesWithKeys(isShowing: Bool, dismiss: @escaping () -> Void) -> some View {
        modifier(AlertKeys(isShowing: isShowing, dismiss: dismiss))
    }
}

private struct AlertKeys: ViewModifier {
    let isShowing: Bool
    let dismiss: () -> Void
    #if os(macOS)
    @State private var monitor: Any?
    #endif

    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .onChange(of: isShowing, initial: true) { _, showing in
                stopWatching()
                guard showing else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    // Return, keypad Enter, Escape.
                    guard [36, 76, 53].contains(event.keyCode) else { return event }
                    dismiss()
                    return nil
                }
            }
            .onDisappear(perform: stopWatching)
        #else
        content
        #endif
    }

    #if os(macOS)
    private func stopWatching() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
    #endif
}
