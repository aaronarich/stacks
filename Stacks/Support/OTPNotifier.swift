import Foundation
import UserNotifications

/// Posts local notifications for newly arrived verification codes so macOS and iOS AutoFill can
/// detect them and users get a one-tap "Copy Code" banner action. Works with no APNs entitlement.
@MainActor
final class OTPNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = OTPNotifier()
    static let enabledKey = "otpNotificationsEnabled"

    private static let categoryID = "stacks.otp"
    private nonisolated static let copyActionID = "stacks.otp.copy"
    private static let notifiedKey = "otpNotifiedEmailIDs"

    private var notifiedIDs: [String]
    private var configured = false

    private override init() {
        self.notifiedIDs = UserDefaults.standard.stringArray(forKey: Self.notifiedKey) ?? []
        super.init()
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
        let category = UNNotificationCategory(
            identifier: Self.categoryID,
            actions: [copyAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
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

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        if response.actionIdentifier == Self.copyActionID,
           let code = userInfo["otpCode"] as? String {
            await MainActor.run {
                OTPClipboard.copy(code)
            }
        }
    }
}
