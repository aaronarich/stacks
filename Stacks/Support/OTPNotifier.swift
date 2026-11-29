import Foundation
import UserNotifications

/// Posts local notifications for newly arrived verification codes so macOS and iOS AutoFill can
/// detect them and users get a one-tap "Copy Code" banner action. Works with no APNs entitlement.
@MainActor
final class OTPNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = OTPNotifier()
    static let enabledKey = "otpNotificationsEnabled"

    private static let categoryID = "stacks.otp"
    private static let mailCategoryID = "stacks.mail"
    private nonisolated static let copyActionID = "stacks.otp.copy"
    nonisolated static let markReadActionID = "stacks.mail.markRead"
    nonisolated static let archiveActionID = "stacks.mail.archive"
    private static let notifiedKey = "otpNotifiedEmailIDs"

    nonisolated static let didTapThreadNotification = Notification.Name("StacksDidTapThreadNotification")
    nonisolated static let didTriggerMailAction = Notification.Name("StacksDidTriggerMailAction")

    private var notifiedIDs: [String]
    private var configured = false
    /// Held if a notification tap arrives during cold launch before `RootView` is mounted.
    private(set) var pendingThreadTap: ThreadRef?
    /// Timestamp of the last notification tap so "Always open to New" doesn't override it when
    /// the scene finishes becoming active right after tapping a notification.
    private(set) var lastTapAt: Date = .distantPast

    var handledTapRecently: Bool {
        Date.now.timeIntervalSince(lastTapAt) < 2.0
    }

    private override init() {
        self.notifiedIDs = UserDefaults.standard.stringArray(forKey: Self.notifiedKey) ?? []
        super.init()
    }

    func consumePendingThreadTap() -> ThreadRef? {
        defer { pendingThreadTap = nil }
        return pendingThreadTap
    }

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    func configure() {
        guard !configured else { return }
        configured = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let copyAction = UNNotificationAction(
            identifier: Self.copyActionID,
            title: "Copy Code",
            options: []
        )
        let otpCategory = UNNotificationCategory(
            identifier: Self.categoryID,
            actions: [copyAction],
            intentIdentifiers: [],
            options: []
        )
        let markReadAction = UNNotificationAction(
            identifier: Self.markReadActionID,
            title: "Mark as Read",
            options: []
        )
        let archiveAction = UNNotificationAction(
            identifier: Self.archiveActionID,
            title: "Archive",
            options: []
        )
        let mailCategory = UNNotificationCategory(
            identifier: Self.mailCategoryID,
            actions: [markReadAction, archiveAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([otpCategory, mailCategory])
    }

    func requestAuthorization() async -> Bool {
        configure()
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            return granted
        } catch {
            DiagnosticsLog.record(.warning, category: "OTPNotifier", "Notification permission error: \(error.localizedDescription)")
            return false
        }
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// Posts a local notification once per email ID for fresh OTP emails.
    func notifyIfNeeded(
        emailID: String,
        threadID: String,
        inboxID: String,
        sender: String,
        otp: OTPCode,
        receivedAt: Date
    ) {
        guard Self.isEnabled else { return }
        // Only notify for genuinely fresh verification codes (within 10 minutes).
        guard Date.now.timeIntervalSince(receivedAt) <= 10 * 60 else { return }
        guard !notifiedIDs.contains(emailID) else { return }

        configure()
        notifiedIDs.append(emailID)
        if notifiedIDs.count > 100 {
            notifiedIDs.removeFirst(notifiedIDs.count - 100)
        }
        UserDefaults.standard.set(notifiedIDs, forKey: Self.notifiedKey)

        let content = UNMutableNotificationContent()
        content.title = sender
        // Phrased cleanly so macOS and iOS QuickType AutoFill recognizes the verification code.
        if let host = otp.originHost {
            content.body = "\(otp.code) is your verification code for \(host)."
        } else {
            content.body = "\(otp.code) is your verification code."
        }
        content.sound = .default
        content.categoryIdentifier = Self.categoryID
        content.userInfo = [
            "otpCode": otp.code,
            "threadID": threadID,
            "inboxID": inboxID,
        ]

        let request = UNNotificationRequest(
            identifier: "stacks.otp.\(emailID)",
            content: content,
            trigger: nil
        )
        Task {
            do {
                try await UNUserNotificationCenter.current().add(request)
            } catch {
                DiagnosticsLog.record(.warning, category: "OTPNotifier", "Failed to deliver OTP notification: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    // Use the synchronous completion-handler ObjC delegate methods instead of the Swift `async`
    // overloads: under Swift 6 (`MainActor` default isolation), the ObjC-to-async bridge thunk
    // for `UNUserNotificationCenterDelegate` can crash on executor isolation checks when tapping
    // a notification.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let actionIdentifier = response.actionIdentifier
        let inboxID = (userInfo["inboxID"] as? String) ?? (userInfo["inbox_id"] as? String)
        let threadID = (userInfo["threadID"] as? String) ?? (userInfo["thread_id"] as? String)
        let otpCode = userInfo["otpCode"] as? String

        Task { @MainActor in
            OTPNotifier.shared.handleNotificationResponse(
                actionIdentifier: actionIdentifier,
                inboxID: inboxID,
                threadID: threadID,
                otpCode: otpCode
            )
        }
        completionHandler()
    }

    private func handleNotificationResponse(
        actionIdentifier: String,
        inboxID: String?,
        threadID: String?,
        otpCode: String?
    ) {
        switch actionIdentifier {
        case Self.copyActionID:
            if let otpCode {
                OTPClipboard.copy(otpCode)
            }
        case Self.markReadActionID, Self.archiveActionID:
            if let inboxID, let threadID {
                NotificationCenter.default.post(
                    name: Self.didTriggerMailAction,
                    object: nil,
                    userInfo: ["inboxID": inboxID, "threadID": threadID, "action": actionIdentifier]
                )
            }
        case UNNotificationDefaultActionIdentifier:
            if let inboxID, let threadID {
                lastTapAt = .now
                pendingThreadTap = ThreadRef(inboxID: inboxID, threadID: threadID)
                NotificationCenter.default.post(
                    name: Self.didTapThreadNotification,
                    object: nil,
                    userInfo: ["inboxID": inboxID, "threadID": threadID]
                )
            }
        default:
            break
        }
    }
}
