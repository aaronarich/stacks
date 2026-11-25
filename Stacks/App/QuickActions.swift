#if os(iOS)
import Observation
import UIKit

/// Home Screen long-press quick actions that jump straight to a Stacks view.
enum HomeQuickAction: String, CaseIterable {
    case new = "com.aaronrich.Stacks.quickaction.new"
    case board = "com.aaronrich.Stacks.quickaction.board"
    case notes = "com.aaronrich.Stacks.quickaction.notes"
    case todos = "com.aaronrich.Stacks.quickaction.todos"

    var title: String {
        switch self {
        case .new: "New"
        case .board: "Boards"
        case .notes: "Notes"
        case .todos: "To-Dos"
        }
    }

    var systemImage: String {
        switch self {
        case .new: "envelope.badge"
        case .board: "rectangle.split.3x1"
        case .notes: "note.text"
        case .todos: "checklist"
        }
    }

    var shortcutItem: UIApplicationShortcutItem {
        UIApplicationShortcutItem(
            type: rawValue,
            localizedTitle: title,
            localizedSubtitle: nil,
            icon: UIApplicationShortcutIcon(systemImageName: systemImage)
        )
    }
}

@Observable
final class QuickActionRouter {
    static let shared = QuickActionRouter()

    var pendingAction: HomeQuickAction?
    /// Timestamp of the last quick action so "Always open to New" doesn't override an explicit
    /// Home Screen choice when the app finishes becoming active.
    private(set) var lastHandledAt: Date = .distantPast

    private init() {}

    static func registerShortcuts() {
        UIApplication.shared.shortcutItems = HomeQuickAction.allCases.map(\.shortcutItem)
    }

    @discardableResult
    func handle(_ item: UIApplicationShortcutItem) -> Bool {
        guard let action = HomeQuickAction(rawValue: item.type) else { return false }
        DiagnosticsLog.record(.info, category: "QuickAction", "Opened via Home Screen action: \(action.title)")
        pendingAction = action
        lastHandledAt = Date()
        return true
    }

    var handledRecently: Bool {
        Date().timeIntervalSince(lastHandledAt) < 1.5
    }
}

final class StacksAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        DiagnosticsLog.start()
        QuickActionRouter.registerShortcuts()
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if let shortcutItem = options.shortcutItem {
            QuickActionRouter.shared.handle(shortcutItem)
        }
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = StacksSceneDelegate.self
        return configuration
    }
}

final class StacksSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(QuickActionRouter.shared.handle(shortcutItem))
    }
}
#endif
