import Foundation
import Observation
import UserNotifications
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Coordinates zero-knowledge APNs push notifications on Mac and iPhone.
///
/// The user's Resend API key never leaves this device. When enabled:
/// 1. Registers this device's APNs token with the push relay (`stacks-push.aarich.dev`),
///    which verifies the token directly with Apple APNs before writing anything.
/// 2. Creates a Resend `inbox.email.received` webhook directly from this device and gives the
///    relay only the webhook's `whsec_...` signing secret.
/// 3. Stores `{ hookId, manageToken, resendWebhookId }` in iCloud Keychain so the user's Mac
///    and iPhone share one Resend webhook without syncing any identity or account data to the relay.
@Observable
final class PushManager {
    static let shared = PushManager()

    static let enabledKey = "pushNotificationsEnabled"
    static let relayURLKey = "pushRelayURL"
    static let defaultRelayURL = "https://stacks-push.aarich.dev"

    private static let lastHeartbeatKey = "pushLastHeartbeatAt"
    private static let lastTokenKey = "pushLastRegisteredToken"
    private static let heartbeatInterval: TimeInterval = 7 * 24 * 60 * 60 // 7 days

    static let didReceiveMailPush = Notification.Name("StacksDidReceiveMailPush")

    struct IncomingMailPush: Sendable {
        let inboxID: String
        let threadID: String
        let emailID: String
    }

    /// Registered by `AppModel` at init so silent background pushes can await on-device fetch,
    /// triage, and selective local notification delivery before iOS suspends the process.
    var onMailPush: ((IncomingMailPush) async -> Bool)?

    private(set) var isBusy = false
    private(set) var isRegistered = false
    private(set) var statusMessage: String?
    private(set) var errorMessage: String?

    private var tokenContinuation: CheckedContinuation<String, any Error>?
    private var currentDeviceToken: String?

    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    var relayBaseURL: URL? {
        let raw = (UserDefaults.standard.string(forKey: Self.relayURLKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = raw.isEmpty ? Self.defaultRelayURL : raw
        guard let url = URL(string: effective),
              url.scheme?.lowercased() == "https",
              let host = url.host(), !host.isEmpty else {
            return nil
        }
        return url
    }

    private init() {
        isRegistered = Keychain.read(.pushHookID) != nil && isEnabled
    }

    // MARK: - Lifecycle

    /// Refreshes APNs registration at launch when already enabled (throttled to weekly heartbeats
    /// to avoid unnecessary KV writes on the relay).
    func startIfEnabled() {
        guard isEnabled, Keychain.read(.resendAPIKey) != nil else { return }
        requestSystemAPNsToken()
    }

    /// Enables push notifications end-to-end: asks OS permission, fetches APNs token, registers
    /// with the push relay, and auto-creates the Resend webhook on the user's account.
    func enable(using client: ResendClient) async -> Bool {
        guard !isBusy else { return isRegistered }
        isBusy = true
        errorMessage = nil
        statusMessage = "Requesting notification permission…"
        defer { isBusy = false }

        do {
            let granted = await OTPNotifier.shared.requestAuthorization()
            guard granted else {
                UserDefaults.standard.set(false, forKey: Self.enabledKey)
                statusMessage = nil
                errorMessage = "Notifications are turned off for Stacks in System Settings."
                return false
            }

            guard let relay = relayBaseURL else {
                errorMessage = "Push relay address must be a valid https:// URL."
                statusMessage = nil
                return false
            }

            statusMessage = "Registering with Apple Push…"
            let token = try await acquireAPNsToken()
            currentDeviceToken = token

            statusMessage = "Configuring push relay…"
            try await attachOrCreateHook(token: token, relay: relay, client: client)

            UserDefaults.standard.set(true, forKey: Self.enabledKey)
            UserDefaults.standard.set(Date.now.timeIntervalSince1970, forKey: Self.lastHeartbeatKey)
            UserDefaults.standard.set(token, forKey: Self.lastTokenKey)
            isRegistered = true
            statusMessage = "Push notifications active"
            DiagnosticsLog.record(.info, category: "Push", "Push notifications enabled")
            return true
        } catch {
            UserDefaults.standard.set(false, forKey: Self.enabledKey)
            isRegistered = false
            statusMessage = nil
            errorMessage = error.localizedDescription
            DiagnosticsLog.record(.error, category: "Push", "Enable failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Disables push notifications for this device. If this was the last device attached to the
    /// hook, deletes the hook on the relay and removes the Resend webhook automatically.
    func disable(using client: ResendClient?) async {
        guard !isBusy else { return }
        isBusy = true
        errorMessage = nil
        statusMessage = "Disabling push notifications…"
        defer { isBusy = false }

        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        isRegistered = false

        let hookID = Keychain.read(.pushHookID)
        let manageToken = Keychain.read(.pushManageToken)
        let resendWebhookID = Keychain.read(.pushResendWebhookID)
        let deviceToken = currentDeviceToken ?? UserDefaults.standard.string(forKey: Self.lastTokenKey)

        if let relay = relayBaseURL, let hookID, let manageToken {
            var hookDeleted = false
            if let deviceToken {
                hookDeleted = (try? await removeDeviceFromRelay(
                    relay: relay,
                    hookID: hookID,
                    manageToken: manageToken,
                    deviceToken: deviceToken
                )) ?? false
            } else {
                try? await deleteHookOnRelay(relay: relay, hookID: hookID, manageToken: manageToken)
                hookDeleted = true
            }

            if hookDeleted {
                if let client, let resendWebhookID {
                    try? await client.deleteWebhook(id: resendWebhookID)
                }
                Keychain.delete(.pushHookID)
                Keychain.delete(.pushManageToken)
                Keychain.delete(.pushResendWebhookID)
            }
        }

        UserDefaults.standard.removeObject(forKey: Self.lastHeartbeatKey)
        statusMessage = nil
        DiagnosticsLog.record(.info, category: "Push", "Push notifications disabled")
    }

    /// Cleans up push relay & Resend webhook when disconnecting Resend completely.
    func disconnectAll(using client: ResendClient?) async {
        let hookID = Keychain.read(.pushHookID)
        let manageToken = Keychain.read(.pushManageToken)
        let resendWebhookID = Keychain.read(.pushResendWebhookID)

        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        isRegistered = false
        statusMessage = nil
        errorMessage = nil

        if let relay = relayBaseURL, let hookID, let manageToken {
            try? await deleteHookOnRelay(relay: relay, hookID: hookID, manageToken: manageToken)
        }
        if let client, let resendWebhookID {
            try? await client.deleteWebhook(id: resendWebhookID)
        }
        Keychain.delete(.pushHookID)
        Keychain.delete(.pushManageToken)
        Keychain.delete(.pushResendWebhookID)
        UserDefaults.standard.removeObject(forKey: Self.lastHeartbeatKey)
        UserDefaults.standard.removeObject(forKey: Self.lastTokenKey)
    }

    // MARK: - OS APNs Delegate Callbacks

    func didRegister(deviceToken data: Data) {
        let hex = data.map { String(format: "%02x", $0) }.joined()
        currentDeviceToken = hex
        if let continuation = tokenContinuation {
            tokenContinuation = nil
            continuation.resume(returning: hex)
            return
        }

        // Background heartbeat on launch when already enabled: only update the relay if the
        // token changed or 7+ days have elapsed (keeps Cloudflare KV writes near zero).
        guard isEnabled, let relay = relayBaseURL else { return }
        let lastToken = UserDefaults.standard.string(forKey: Self.lastTokenKey)
        let lastHeartbeat = UserDefaults.standard.double(forKey: Self.lastHeartbeatKey)
        let tokenChanged = lastToken != hex
        let heartbeatDue = Date.now.timeIntervalSince1970 - lastHeartbeat >= Self.heartbeatInterval
        guard tokenChanged || heartbeatDue else { return }

        Task {
            guard let apiKey = Keychain.read(.resendAPIKey) else { return }
            let client = ResendClient(apiKey: apiKey)
            do {
                try await attachOrCreateHook(token: hex, relay: relay, client: client)
                UserDefaults.standard.set(Date.now.timeIntervalSince1970, forKey: Self.lastHeartbeatKey)
                UserDefaults.standard.set(hex, forKey: Self.lastTokenKey)
                isRegistered = true
            } catch {
                DiagnosticsLog.record(.warning, category: "Push", "Heartbeat refresh failed: \(error.localizedDescription)")
            }
        }
    }

    func didFailToRegister(error: any Error) {
        DiagnosticsLog.record(.error, category: "Push", "APNs registration failed: \(error.localizedDescription)")
        if let continuation = tokenContinuation {
            tokenContinuation = nil
            continuation.resume(throwing: error)
        }
    }

    func handleRemoteNotification(userInfo: [AnyHashable: Any]) async -> Bool {
        // Silent registration verification probe from our relay: acknowledge with no UI work.
        if (userInfo["stacks_verify"] as? Bool) == true {
            return true
        }
        if let inboxID = userInfo["inbox_id"] as? String, !inboxID.isEmpty,
           let threadID = userInfo["thread_id"] as? String, !threadID.isEmpty,
           let emailID = userInfo["email_id"] as? String, !emailID.isEmpty {
            DiagnosticsLog.record(.info, category: "Push", "Received silent mail wake-up (thread \(threadID))")
            if let onMailPush {
                return await onMailPush(IncomingMailPush(inboxID: inboxID, threadID: threadID, emailID: emailID))
            }
            NotificationCenter.default.post(name: Self.didReceiveMailPush, object: nil, userInfo: userInfo)
            return true
        }
        if userInfo["inbox_id"] != nil || userInfo["thread_id"] != nil {
            NotificationCenter.default.post(name: Self.didReceiveMailPush, object: nil, userInfo: userInfo)
            return true
        }
        return false
    }

    // MARK: - Registration Flow

    private func requestSystemAPNsToken() {
        #if os(macOS)
        NSApplication.shared.registerForRemoteNotifications()
        #else
        UIApplication.shared.registerForRemoteNotifications()
        #endif
    }

    private func acquireAPNsToken() async throws -> String {
        if let existing = currentDeviceToken, !existing.isEmpty {
            return existing
        }
        return try await withCheckedThrowingContinuation { continuation in
            self.tokenContinuation = continuation
            self.requestSystemAPNsToken()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                guard let self, let pending = self.tokenContinuation else { return }
                self.tokenContinuation = nil
                pending.resume(throwing: PushError.apnsTimeout)
            }
        }
    }

    private func attachOrCreateHook(token: String, relay: URL, client: ResendClient) async throws {
        // 1. If another device (synced via iCloud Keychain) already created a hook, attach this device.
        if let existingHookID = Keychain.read(.pushHookID),
           let existingManageToken = Keychain.read(.pushManageToken) {
            do {
                try await upsertDeviceWithEnvFallback(
                    relay: relay,
                    hookID: existingHookID,
                    manageToken: existingManageToken,
                    deviceToken: token
                )
                return
            } catch PushError.hookNotFound {
                // Hook expired or was deleted on the relay; fall through to create a fresh one.
                if let oldWebhookID = Keychain.read(.pushResendWebhookID) {
                    try? await client.deleteWebhook(id: oldWebhookID)
                }
                Keychain.delete(.pushHookID)
                Keychain.delete(.pushManageToken)
                Keychain.delete(.pushResendWebhookID)
            }
        }

        // 2. Create a brand-new hook (Worker verifies APNs token with Apple before writing to KV).
        let created = try await createHookWithEnvFallback(relay: relay, deviceToken: token)

        // 3. Register the Resend webhook directly from this device (API key never leaves device).
        var createdWebhookID: String?
        do {
            let webhook = try await client.createWebhook(
                endpoint: created.webhookUrl,
                events: ["inbox.email.received"]
            )
            createdWebhookID = webhook.id
            // 4. Send ONLY the `whsec_...` signing secret to the relay for Svix verification.
            try await setWebhookSecret(
                relay: relay,
                hookID: created.hookId,
                manageToken: created.manageToken,
                signingSecret: webhook.signingSecret
            )
            // 5. Persist routing credentials in iCloud Keychain so Mac & iPhone share 1 webhook.
            Keychain.save(created.hookId, for: .pushHookID)
            Keychain.save(created.manageToken, for: .pushManageToken)
            Keychain.save(webhook.id, for: .pushResendWebhookID)
        } catch {
            // Roll back both the relay hook and any Resend webhook created before failure.
            if let createdWebhookID {
                try? await client.deleteWebhook(id: createdWebhookID)
            }
            try? await deleteHookOnRelay(relay: relay, hookID: created.hookId, manageToken: created.manageToken)
            throw error
        }
    }

    // MARK: - Relay HTTP Client

    private struct CreateHookResponse: Decodable {
        let hookId: String
        let manageToken: String
        let webhookUrl: String
    }

    private struct RemoveDeviceResponse: Decodable {
        let deletedHook: Bool?
    }

    private struct RelayErrorBody: Decodable {
        let error: String?
        let reason: String?
    }

    private static var defaultAPNsEnvironment: String {
        #if DEBUG
        "sandbox"
        #else
        "production"
        #endif
    }

    private static var fallbackAPNsEnvironment: String {
        defaultAPNsEnvironment == "sandbox" ? "production" : "sandbox"
    }

    private static var platformName: String {
        #if os(macOS)
        "macos"
        #else
        "ios"
        #endif
    }

    private func createHookWithEnvFallback(relay: URL, deviceToken: String) async throws -> CreateHookResponse {
        do {
            return try await createHook(relay: relay, deviceToken: deviceToken, environment: Self.defaultAPNsEnvironment)
        } catch PushError.apnsEnvironmentMismatch {
            return try await createHook(relay: relay, deviceToken: deviceToken, environment: Self.fallbackAPNsEnvironment)
        }
    }

    private func upsertDeviceWithEnvFallback(
        relay: URL,
        hookID: String,
        manageToken: String,
        deviceToken: String
    ) async throws {
        do {
            try await upsertDevice(
                relay: relay,
                hookID: hookID,
                manageToken: manageToken,
                deviceToken: deviceToken,
                environment: Self.defaultAPNsEnvironment
            )
        } catch PushError.apnsEnvironmentMismatch {
            try await upsertDevice(
                relay: relay,
                hookID: hookID,
                manageToken: manageToken,
                deviceToken: deviceToken,
                environment: Self.fallbackAPNsEnvironment
            )
        }
    }

    private func createHook(relay: URL, deviceToken: String, environment: String) async throws -> CreateHookResponse {
        let url = relay.appending(path: "v1/hooks")
        let body: [String: String] = [
            "deviceToken": deviceToken,
            "environment": environment,
            "platform": Self.platformName,
        ]
        return try await sendRelayRequest(method: "POST", url: url, bearer: nil, body: body)
    }

    private func setWebhookSecret(relay: URL, hookID: String, manageToken: String, signingSecret: String) async throws {
        let url = relay.appending(path: "v1/hooks/\(hookID)/secret")
        let _: EmptyRelayResponse = try await sendRelayRequest(
            method: "PUT",
            url: url,
            bearer: manageToken,
            body: ["signingSecret": signingSecret]
        )
    }

    private func upsertDevice(
        relay: URL,
        hookID: String,
        manageToken: String,
        deviceToken: String,
        environment: String
    ) async throws {
        let url = relay.appending(path: "v1/hooks/\(hookID)/devices")
        let body: [String: String] = [
            "deviceToken": deviceToken,
            "environment": environment,
            "platform": Self.platformName,
        ]
        let _: EmptyRelayResponse = try await sendRelayRequest(method: "PUT", url: url, bearer: manageToken, body: body)
    }

    private func removeDeviceFromRelay(
        relay: URL,
        hookID: String,
        manageToken: String,
        deviceToken: String
    ) async throws -> Bool {
        let url = relay.appending(path: "v1/hooks/\(hookID)/devices")
        let response: RemoveDeviceResponse = try await sendRelayRequest(
            method: "DELETE",
            url: url,
            bearer: manageToken,
            body: ["deviceToken": deviceToken]
        )
        return response.deletedHook ?? false
    }

    private func deleteHookOnRelay(relay: URL, hookID: String, manageToken: String) async throws {
        let url = relay.appending(path: "v1/hooks/\(hookID)")
        let _: EmptyRelayResponse = try await sendRelayRequest(method: "DELETE", url: url, bearer: manageToken, body: Optional<[String: String]>.none)
    }

    private struct EmptyRelayResponse: Decodable {}

    private func sendRelayRequest<Body: Encodable, Response: Decodable>(
        method: String,
        url: URL,
        bearer: String?,
        body: Body?
    ) async throws -> Response {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Stacks/1.0", forHTTPHeaderField: "User-Agent")
        if let bearer {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }

        let config = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PushError.relayFailed("Invalid response from push relay.")
        }

        if (200..<300).contains(http.statusCode) {
            return try JSONDecoder().decode(Response.self, from: data)
        }

        let err = try? JSONDecoder().decode(RelayErrorBody.self, from: data)
        if http.statusCode == 404 {
            throw PushError.hookNotFound
        }
        if http.statusCode == 403, err?.reason == "BadDeviceToken" || err?.reason == "BadEnvironmentKeyInToken" {
            throw PushError.apnsEnvironmentMismatch
        }
        let message = err?.error ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
        throw PushError.relayFailed(message)
    }
}

enum PushError: LocalizedError {
    case apnsTimeout
    case hookNotFound
    case apnsEnvironmentMismatch
    case relayFailed(String)

    var errorDescription: String? {
        switch self {
        case .apnsTimeout:
            "Apple Push didn't return a device token in time. Make sure you're running on a signed device with Push Notifications enabled."
        case .hookNotFound:
            "The push registration expired and needs to be re-created."
        case .apnsEnvironmentMismatch:
            "Apple Push rejected the device token for this environment."
        case .relayFailed(let message):
            "Push relay error: \(message)"
        }
    }
}
