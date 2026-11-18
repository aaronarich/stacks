import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Gmail-style single-key shortcuts for the open email: E archives, Delete trashes, and J/K or
/// →/← step to the next or previous email in its stack.
///
/// They're plain keys, so they must never fire while you're typing (a note, the palette, a lane
/// name). On the Mac a key monitor checks for a focused text field first; menu key equivalents
/// can't, which is why these aren't menu items.
extension View {
    func mailShortcuts(
        isEnabled: Bool,
        archive: @escaping () -> Void,
        trash: @escaping () -> Void,
        next: @escaping () -> Void,
        previous: @escaping () -> Void
    ) -> some View {
        modifier(MailShortcuts(isEnabled: isEnabled, archive: archive, trash: trash, next: next, previous: previous))
    }
}

private struct MailShortcuts: ViewModifier {
    let isEnabled: Bool
    let archive: () -> Void
    let trash: () -> Void
    let next: () -> Void
    let previous: () -> Void

    func body(content: Content) -> some View {
        #if os(macOS)
        content.background {
            KeyMonitor { event in
                guard isEnabled else { return false }
                // Any modifier other than Fn (which Forward Delete on laptops uses) means it's
                // someone else's shortcut.
                guard event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.function, .numericPad]).isEmpty else { return false }
                switch event.keyCode {
                case 51, 117: // Delete (Backspace) and Forward Delete
                    trash()
                case 124: next() // →
                case 123: previous() // ←
                default:
                    switch event.charactersIgnoringModifiers?.lowercased() {
                    case "e": archive()
                    case "j": next()
                    case "k": previous()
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
                Button("Next Email", action: next).keyboardShortcut("j", modifiers: [])
                Button("Previous Email", action: previous).keyboardShortcut("k", modifiers: [])
                Button("Next Email", action: next).keyboardShortcut(.rightArrow, modifiers: [])
                Button("Previous Email", action: previous).keyboardShortcut(.leftArrow, modifiers: [])
            }
            .disabled(!isEnabled)
            .hidden()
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
