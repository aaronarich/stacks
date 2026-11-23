import Foundation
import Observation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// One thing ⌘Z can take back. Reversing it returns the step that reverses *that*, which is
/// what ⇧⌘Z runs, so undo and redo are the same operation pointed in opposite directions.
/// `nil` means there was nothing left to reverse (the mail has gone, the inbox changed).
struct UndoStep: Sendable {
    let title: String
    let reverse: @MainActor @Sendable () async -> UndoStep?

    /// Several steps taken back as one, last first.
    static func all(_ title: String, _ steps: [UndoStep]) -> UndoStep? {
        guard !steps.isEmpty else { return nil }
        return UndoStep(title: title) {
            var back: [UndoStep] = []
            for step in steps.reversed() {
                if let reversed = await step.reverse() { back.append(reversed) }
            }
            return all(title, back)
        }
    }
}

/// The actions you took, newest last, and the ones you undid, ready to redo. Only your own
/// actions go in: the sorter's automatic moves and lane clean-up aren't yours to take back.
/// Kept in memory for the open inbox; switching inboxes starts it afresh.
@Observable
final class UndoHistory {
    private static let limit = 100

    private(set) var undoSteps: [UndoStep] = []
    private(set) var redoSteps: [UndoStep] = []

    /// Actions still waiting on Resend. Undo waits for them, so ⌘Z pressed the instant after E
    /// takes back that archive rather than the action before it, and the two requests can't
    /// reach Resend out of order.
    @ObservationIgnored private var inFlight = 0
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []
    /// Undos and redos run one after another, however fast ⌘Z is pressed.
    @ObservationIgnored private var queue: Task<Void, Never>?

    var undoTitle: String? { undoSteps.last?.title }
    var redoTitle: String? { redoSteps.last?.title }

    /// Runs an action you took and keeps the step that reverses it.
    func perform(_ action: () async -> UndoStep?) async {
        inFlight += 1
        let step = await action()
        inFlight -= 1
        add(step)
        if inFlight == 0 {
            let ready = waiting
            waiting = []
            ready.forEach { $0.resume() }
        }
    }

    /// Keeps the step for an action that has already finished. A new action ends the redo trail.
    func add(_ step: UndoStep?) {
        guard let step else { return }
        undoSteps.append(step)
        if undoSteps.count > Self.limit { undoSteps.removeFirst(undoSteps.count - Self.limit) }
        redoSteps.removeAll()
    }

    func undo() {
        enqueue { [self] in
            guard let step = undoSteps.popLast() else { return }
            if let redo = await step.reverse() { redoSteps.append(redo) }
        }
    }

    func redo() {
        enqueue { [self] in
            guard let step = redoSteps.popLast() else { return }
            if let undo = await step.reverse() { undoSteps.append(undo) }
        }
    }

    func clear() {
        undoSteps = []
        redoSteps = []
    }

    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = queue
        queue = Task {
            await previous?.value
            await settled()
            await work()
        }
    }

    private func settled() async {
        guard inFlight > 0 else { return }
        await withCheckedContinuation { waiting.append($0) }
    }
}

/// Edit → Undo and Redo. While you're typing, ⌘Z belongs to the text, so it goes to the text
/// field's own undo; otherwise it takes back your last action on mail.
///
/// The items stay enabled when there's nothing of Stacks' to undo, because a text field may
/// still have typing to take back and the menu can't see that.
struct UndoCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .undoRedo) {
            Button(model.history.undoTitle.map { "Undo \($0)" } ?? "Undo") { send(redo: false) }
                .keyboardShortcut("z")
            Button(model.history.redoTitle.map { "Redo \($0)" } ?? "Redo") { send(redo: true) }
                .keyboardShortcut("z", modifiers: [.command, .shift])
        }
    }

    private func send(redo: Bool) {
        #if os(macOS)
        if NSApp.keyWindow?.firstResponder is NSText {
            NSApp.sendAction(Selector((redo ? "redo:" : "undo:")), to: nil, from: nil)
            return
        }
        #else
        if let responder = UIResponder.current, responder is UITextInput {
            if redo { responder.undoManager?.redo() } else { responder.undoManager?.undo() }
            return
        }
        #endif
        if redo { model.redo() } else { model.undo() }
    }
}

#if os(iOS)
extension UIResponder {
    private static weak var found: UIResponder?

    /// Whatever has keyboard focus. UIKit has no direct way to ask, but an action sent to `nil`
    /// goes to the first responder, which then names itself.
    static var current: UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(nameFirstResponder), to: nil, from: nil, for: nil)
        return found
    }

    @objc private func nameFirstResponder() { UIResponder.found = self }
}
#endif
