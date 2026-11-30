import Foundation
import os
import Security
import UserNotifications

/// Fetches email metadata directly from Resend on-device when an opaque APNs wake-up arrives.
///
/// The push relay only forwards `{ inbox_id, thread_id, email_id }`; this extension reads the
/// user's Resend API key from the shared Keychain access group, fetches the message locally,
/// and fills in the banner (sender's name, their address, the subject) without any email content
/// crossing the relay or APNs.
final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private struct DeliveryBox: @unchecked Sendable {
        let handler: (UNNotificationContent) -> Void
        let content: UNMutableNotificationContent
    }

    private struct DeliveryState: Sendable {
        var pending: DeliveryBox?
        var activeTask: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: DeliveryState())

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        let mutable = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()

        let userInfo = mutable.userInfo
        guard let inboxID = userInfo["inbox_id"] as? String, !inboxID.isEmpty,
              let threadID = userInfo["thread_id"] as? String, !threadID.isEmpty,
              let emailID = userInfo["email_id"] as? String, !emailID.isEmpty else {
            contentHandler(mutable)
            return
        }

        // Normalize keys so the main app's notification delegate can open the thread on tap.
        mutable.userInfo["inboxID"] = inboxID
        mutable.userInfo["threadID"] = threadID
        mutable.userInfo["emailID"] = emailID
        mutable.threadIdentifier = threadID
        mutable.categoryIdentifier = "stacks.mail"

        guard let apiKey = SharedKeychain.readResendAPIKey(), !apiKey.isEmpty else {
            contentHandler(mutable)
            return
        }

        let box = DeliveryBox(handler: contentHandler, content: mutable)
        state.withLock { $0.pending = box }

        let task = Task { [weak self] in
            let email = await ResendNotificationFetcher.fetchEmail(
                apiKey: apiKey,
                inboxID: inboxID,
                threadID: threadID,
                emailID: emailID
            )
            self?.finish(with: email)
        }
        state.withLock { $0.activeTask = task }
    }

    override func serviceExtensionTimeWillExpire() {
        let task = state.withLock { state -> Task<Void, Never>? in
            let t = state.activeTask
            state.activeTask = nil
            return t
        }
        task?.cancel()
        finish(with: nil)
    }

    private func finish(with email: FetchedMail?) {
        let delivery = state.withLock { state -> DeliveryBox? in
            let box = state.pending
            state.pending = nil
            state.activeTask = nil
            return box
        }
        guard let delivery else { return }
        if let email {
            Self.apply(email: email, to: delivery.content)
        }
        delivery.handler(delivery.content)
    }

    private static func apply(email: FetchedMail, to content: UNMutableNotificationContent) {
        let sender = Sender(parsing: email.from)
        let subject = (email.subject ?? "")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let plainBody = cleanPlainText(text: email.text, html: email.html)

        // Detect verification codes (OTP-Token header first, then heuristic) for AutoFill + Copy Code.
        if let otp = extractOTP(headers: email.headers, subject: subject, body: plainBody) {
            content.title = sender.title
            content.subtitle = ""
            if let host = otp.originHost {
                content.body = "\(otp.code) is your verification code for \(host)."
            } else {
                content.body = "\(otp.code) is your verification code."
            }
            content.categoryIdentifier = "stacks.otp"
            content.userInfo["otpCode"] = otp.code
            return
        }

        // Who it's from and what it's about, nothing else. The body stays out of the banner: the
        // start of most mail is preheader filler, link addresses or leftover markup, and it read
        // as raw data on the lock screen.
        content.title = sender.title
        content.subtitle = sender.subtitle
        content.body = subject.isEmpty ? "No subject" : subject
        content.categoryIdentifier = "stacks.mail"
    }

    /// The two sender lines of a banner: the name, and under it the address.
    private struct Sender {
        let title: String
        let subtitle: String

        /// Longer addresses are cut in the middle so the domain, the part worth reading, stays.
        private static let addressLimit = 36

        init(parsing raw: String?) {
            let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var name = ""
            var address = trimmed
            if let open = trimmed.lastIndex(of: "<"), let close = trimmed.lastIndex(of: ">"), open < close {
                address = trimmed[trimmed.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
                name = trimmed[..<open]
                    .trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    .trimmingCharacters(in: .whitespaces)
            }
            let shortAddress = Self.shortened(address)
            if !name.isEmpty, name.caseInsensitiveCompare(address) != .orderedSame {
                title = name
                subtitle = shortAddress
            } else {
                // No name to show, so the address is the headline and isn't repeated under it.
                title = shortAddress.isEmpty ? "New Mail" : shortAddress
                subtitle = ""
            }
        }

        private static func shortened(_ address: String) -> String {
            guard address.count > addressLimit else { return address }
            guard let at = address.lastIndex(of: "@") else {
                return String(address.prefix(addressLimit - 1)) + "…"
            }
            let domain = address[at...]
            let room = addressLimit - domain.count - 1
            // A domain that fills the line by itself leaves nothing to keep but the front.
            guard room >= 3 else { return String(address.prefix(addressLimit - 1)) + "…" }
            return String(address[..<at].prefix(room)) + "…" + domain
        }
    }

    private static func cleanPlainText(text: String?, html: String?) -> String {
        let source: String
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            source = text
        } else if let html, !html.isEmpty {
            // Strip style/script blocks and tags for a readable preview without WebKit overhead.
            source = html
                .replacing(#/(?is)<(style|script)[^>]*>.*?</\1>/#, with: " ")
                .replacing(#/<[^>]+>/#, with: " ")
                .replacing("&nbsp;", with: " ")
                .replacing("&amp;", with: "&")
                .replacing("&lt;", with: "<")
                .replacing("&gt;", with: ">")
                .replacing("&quot;", with: "\"")
                .replacing("&#39;", with: "'")
        } else {
            return ""
        }

        return source
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    // MARK: - Lightweight OTP extraction (mirrors OTPCode.swift without pulling UIKit/SwiftUI)

    private struct ExtractedOTP {
        let code: String
        let originHost: String?
    }

    private static func extractOTP(headers: [String: String], subject: String, body: String) -> ExtractedOTP? {
        if let raw = headers["otp-token"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let parts = raw.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if let first = parts.first {
                let code = first.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if (4...16).contains(code.count), !code.contains(where: \.isWhitespace) {
                    var host: String?
                    for param in parts.dropFirst() {
                        let kv = param.split(separator: "=", maxSplits: 1)
                        if kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces).lowercased() == "origin" {
                            let val = kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                            host = URL(string: val)?.host()?.lowercased()
                                ?? URL(string: "https://" + val)?.host()?.lowercased()
                        }
                    }
                    return ExtractedOTP(code: code, originHost: host)
                }
            }
        }

        let sample = "\(subject)\n\(String(body.prefix(2500)))"
        let lower = sample.lowercased()
        let cues = [
            "verification code", "one-time", "one time", "passcode", "security code",
            "login code", "sign-in code", "sign in code", "authentication code", "2fa", "two-factor", "otp",
        ]
        guard cues.contains(where: lower.contains) else { return nil }

        let patterns: [Regex<(Substring, Substring)>] = [
            #/(?i)(?:verification|security|login|sign[-\s]?in|authentication|one[-\s]?time|pass|otp|pin|your|this|the)\s+(?:code|pin|passcode|otp)\s*(?:is\b|:|#)?\s*([0-9]{4,8}|[0-9]{3}[-\s][0-9]{3})\b/#,
            #/(?i)(?:^|[^A-Za-z0-9$€£#])([0-9]{4,8}|[0-9]{3}[-\s][0-9]{3})\s+is\s+your\s+(?:[\w-]+\s+){0,3}(?:code|pin|passcode|otp)\b/#,
        ]
        for pattern in patterns {
            if let match = sample.firstMatch(of: pattern) {
                let digits = String(match.output.1).filter(\.isNumber)
                if (4...8).contains(digits.count) {
                    return ExtractedOTP(code: digits, originHost: nil)
                }
            }
        }
        return nil
    }
}

// MARK: - Shared Keychain Reader

private enum SharedKeychain {
    static func readResendAPIKey() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.aaronrich.Stacks",
            kSecAttrAccount as String: "resend-api-key",
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let key = String(data: data, encoding: .utf8) else {
            return nil
        }
        return key
    }
}

// MARK: - Minimal Resend Fetcher

private struct FetchedMail: Sendable {
    let from: String?
    let subject: String?
    let text: String?
    let html: String?
    let headers: [String: String]
}

private enum ResendNotificationFetcher {
    private static let baseURL = URL(string: "https://api.resend.com")!

    private struct ReceivedEmailResponse: Decodable {
        let from: String?
        let subject: String?
        let text: String?
        let html: String?
        let headers: [String: HeaderValue]?
    }

    private struct ThreadEmailsPage: Decodable {
        struct Item: Decodable {
            let id: String
            let from: String?
            let subject: String?
            let text: String?
            let html: String?
        }
        let data: [Item]
    }

    private enum HeaderValue: Decodable {
        case one(String), many([String]), other

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let s = try? container.decode(String.self) {
                self = .one(s)
            } else if let list = try? container.decode([String].self) {
                self = .many(list)
            } else {
                self = .other
            }
        }

        var text: String {
            switch self {
            case .one(let s): s
            case .many(let list): list.joined(separator: ", ")
            case .other: ""
            }
        }
    }

    static func fetchEmail(
        apiKey: String,
        inboxID: String,
        threadID: String,
        emailID: String
    ) async -> FetchedMail? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        // 1. Primary: GET /emails/receiving/{emailID} returns from, subject, text, html, and raw headers in one call.
        if let received: ReceivedEmailResponse = await get(
            session: session,
            apiKey: apiKey,
            path: ["emails", "receiving", emailID]
        ) {
            var loweredHeaders: [String: String] = [:]
            for (k, v) in received.headers ?? [:] { loweredHeaders[k.lowercased()] = v.text }
            return FetchedMail(
                from: received.from,
                subject: received.subject,
                text: received.text,
                html: received.html,
                headers: loweredHeaders
            )
        }

        // 2. Fallback: GET /inboxes/{inboxID}/threads/{threadID}/emails
        if let page: ThreadEmailsPage = await get(
            session: session,
            apiKey: apiKey,
            path: ["inboxes", inboxID, "threads", threadID, "emails"]
        ), let match = page.data.first(where: { $0.id == emailID }) ?? page.data.last {
            return FetchedMail(
                from: match.from,
                subject: match.subject,
                text: match.text,
                html: match.html,
                headers: [:]
            )
        }

        return nil
    }

    private static func get<T: Decodable>(
        session: URLSession,
        apiKey: String,
        path: [String]
    ) async -> T? {
        let url = path.reduce(baseURL) { $0.appending(component: $1) }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Stacks/1.0", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}
