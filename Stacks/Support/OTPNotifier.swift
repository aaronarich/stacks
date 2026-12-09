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
    private static let mailNotifiedKey = "mailNotifiedEmailIDs"

    nonisolated static let didTapThreadNotification = Notification.Name("StacksDidTapThreadNotification")
    nonisolated static let didTriggerMailAction = Notification.Name("StacksDidTriggerMailAction")

    private var notifiedIDs: [String]
    private var notifiedMailIDs: [String]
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
        self.notifiedMailIDs = UserDefaults.standard.stringArray(forKey: Self.mailNotifiedKey) ?? []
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
            hiddenPreviewsBodyPlaceholder: "Verification code",
            options: [.hiddenPreviewsShowTitle]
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
            hiddenPreviewsBodyPlaceholder: "New email",
            options: [.hiddenPreviewsShowTitle]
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
    /// Awaits `UNUserNotificationCenter.add` so iOS background push handlers don't suspend before
    /// the notification is queued. Returns `true` when an OTP notification was posted (or had
    /// already been posted for this email).
    @discardableResult
    func notifyIfNeeded(
        emailID: String,
        threadID: String,
        inboxID: String,
        sender: String,
        otp: OTPCode,
        receivedAt: Date
    ) async -> Bool {
        guard Self.isEnabled else { return false }
        // Only notify for genuinely fresh verification codes (within 10 minutes).
        guard Date.now.timeIntervalSince(receivedAt) <= 10 * 60 else { return false }
        guard !notifiedIDs.contains(emailID) else { return true }

        configure()
        notifiedIDs.append(emailID)
        if notifiedIDs.count > 100 {
            notifiedIDs.removeFirst(notifiedIDs.count - 100)
        }
        UserDefaults.standard.set(notifiedIDs, forKey: Self.notifiedKey)
        rememberMailNotified(emailID)

        let content = UNMutableNotificationContent()
        content.title = sender
        // Phrased cleanly so macOS and iOS QuickType AutoFill recognizes the verification code.
        if let host = otp.originHost {
            content.body = "\(otp.code) is your verification code for \(host)."
        } else {
            content.body = "\(otp.code) is your verification code."
        }
        content.sound = .default
        content.threadIdentifier = threadID
        content.categoryIdentifier = Self.categoryID
        content.userInfo = [
            "otpCode": otp.code,
            "threadID": threadID,
            "inboxID": inboxID,
            "emailID": emailID,
        ]

        let request = UNNotificationRequest(
            identifier: "stacks.otp.\(emailID)",
            content: content,
            trigger: nil
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
            DiagnosticsLog.record(.info, category: "OTPNotifier", "Posted OTP notification for email \(emailID)")
            return true
        } catch {
            notifiedIDs.removeAll { $0 == emailID }
            UserDefaults.standard.set(notifiedIDs, forKey: Self.notifiedKey)
            notifiedMailIDs.removeAll { $0 == emailID }
            UserDefaults.standard.set(notifiedMailIDs, forKey: Self.mailNotifiedKey)
            DiagnosticsLog.record(.warning, category: "OTPNotifier", "Failed to deliver OTP notification: \(error.localizedDescription)")
            return false
        }
    }

    /// Posts a rich local notification once per email ID for newly arrived mail that qualifies
    /// (VIP sender, enabled stack, or enabled Inbox). Awaits delivery so iOS background push
    /// wake-ups don't suspend before the request is queued.
    func notifyMailIfNeeded(
        emailID: String,
        threadID: String,
        inboxID: String,
        senderName: String?,
        senderAddress: String,
        subject: String,
        stackName: String?,
        receivedAt: Date
    ) async {
        // Only notify for genuinely fresh mail (within 30 minutes) so sorting backlog never blasts alerts.
        guard Date.now.timeIntervalSince(receivedAt) <= 30 * 60 else { return }
        guard !notifiedMailIDs.contains(emailID), !notifiedIDs.contains(emailID) else { return }

        configure()
        rememberMailNotified(emailID)

        let cleanName = (senderName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAddress = senderAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let shortAddress = Self.shortenedAddress(cleanAddress)
        let cleanSubject = subject
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        let content = UNMutableNotificationContent()
        if !cleanName.isEmpty, cleanName.caseInsensitiveCompare(cleanAddress) != .orderedSame {
            content.title = cleanName
            if let stackName, !stackName.isEmpty {
                content.subtitle = shortAddress.isEmpty ? stackName : "\(stackName) · \(shortAddress)"
            } else {
                content.subtitle = shortAddress
            }
        } else {
            content.title = shortAddress.isEmpty ? "New Mail" : shortAddress
            content.subtitle = stackName ?? ""
        }
        content.body = cleanSubject.isEmpty ? "No subject" : cleanSubject
        content.sound = .default
        content.threadIdentifier = threadID
        content.categoryIdentifier = Self.mailCategoryID
        content.userInfo = [
            "threadID": threadID,
            "inboxID": inboxID,
            "emailID": emailID,
        ]

        let request = UNNotificationRequest(
            identifier: "stacks.mail.\(emailID)",
            content: content,
            trigger: nil
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
            DiagnosticsLog.record(.info, category: "Notifications", "Posted mail notification for \(stackName ?? "Inbox") (email \(emailID))")
        } catch {
            notifiedMailIDs.removeAll { $0 == emailID }
            UserDefaults.standard.set(notifiedMailIDs, forKey: Self.mailNotifiedKey)
            DiagnosticsLog.record(.warning, category: "Notifications", "Failed to deliver mail notification: \(error.localizedDescription)")
        }
    }

    private func rememberMailNotified(_ emailID: String) {
        guard !notifiedMailIDs.contains(emailID) else { return }
        notifiedMailIDs.append(emailID)
        if notifiedMailIDs.count > 200 {
            notifiedMailIDs.removeFirst(notifiedMailIDs.count - 200)
        }
        UserDefaults.standard.set(notifiedMailIDs, forKey: Self.mailNotifiedKey)
    }

    private static func shortenedAddress(_ address: String) -> String {
        let limit = 36
        guard address.count > limit else { return address }
        guard let at = address.lastIndex(of: "@") else {
            return String(address.prefix(limit - 1)) + "…"
        }
        let domain = address[at...]
        let room = limit - domain.count - 1
        guard room >= 3 else { return String(address.prefix(limit - 1)) + "…" }
        return String(address[..<at].prefix(room)) + "…" + domain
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
