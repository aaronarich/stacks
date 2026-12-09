#if os(iOS)
import Observation
import UIKit

/// Home Screen long-press quick actions (declared statically in `Config/Info.plist`) that jump
/// straight to a Stacks view.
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
}

@Observable
final class QuickActionRouter {
    static let shared = QuickActionRouter()

    var pendingAction: HomeQuickAction?
    /// Timestamp of the last quick action so "Always open to New" doesn't override an explicit
    /// Home Screen choice when the app finishes becoming active.
    private(set) var lastHandledAt: Date = .distantPast

    private init() {}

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
        // Clear any previously registered dynamic items so static Info.plist items aren't duplicated.
        application.shortcutItems = []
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

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        PushManager.shared.didRegister(deviceToken: deviceToken)
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        PushManager.shared.didFailToRegister(error: error)
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        let handled = await PushManager.shared.handleRemoteNotification(userInfo: userInfo)
        return handled ? .newData : .noData
    }
}

final class StacksSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        if QuickActionRouter.shared.pendingAction == nil, let shortcutItem = connectionOptions.shortcutItem {
            QuickActionRouter.shared.handle(shortcutItem)
        }
    }

    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(QuickActionRouter.shared.handle(shortcutItem))
    }
}
#endif
