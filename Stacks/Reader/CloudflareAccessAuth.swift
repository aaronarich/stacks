import AuthenticationServices
import Foundation
import Security
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Runs the browser-based Cloudflare Access sign-in flow via `ASWebAuthenticationSession` and
/// saves the returned Access JWT to the Keychain.
@MainActor
final class CloudflareAccessAuth: NSObject, ASWebAuthenticationPresentationContextProviding {
    enum AuthError: LocalizedError {
        case invalidProxyURL
        case cancelled
        case invalidCallback
        case stateMismatch
        case keychainFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .invalidProxyURL: "Enter a valid https proxy address first."
            case .cancelled: "Sign-in was cancelled."
            case .invalidCallback: "Didn't receive a valid token back from the proxy."
            case .stateMismatch: "Sign-in state didn't match. Please try again."
            case .keychainFailed(let status): "Couldn't save the Cloudflare session to Keychain (\(status))."
            }
        }
    }

    private var activeSession: ASWebAuthenticationSession?

    static func signIn(urlText: String) async throws -> PrivacyProxy.AccessSession {
        guard let baseURL = PrivacyProxy.normalized(urlText) else {
            throw AuthError.invalidProxyURL
        }
        return try await signIn(baseURL: baseURL)
    }

    static func signIn(baseURL: URL) async throws -> PrivacyProxy.AccessSession {
        let coordinator = CloudflareAccessAuth()
        return try await coordinator.run(baseURL: baseURL)
    }

    private func run(baseURL: URL) async throws -> PrivacyProxy.AccessSession {
        let state = Self.randomState()
        var components = URLComponents(url: baseURL.appending(path: "auth/app"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "state", value: state)]
        guard let authURL = components?.url else { throw AuthError.invalidProxyURL }

        let callbackURL: URL = try await withCheckedThrowingContinuation { continuation in
            let session = Self.makeSession(url: authURL, callbackURLScheme: "stacks", continuation: continuation)
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.activeSession = session
            if !session.start() {
                self.activeSession = nil
                continuation.resume(throwing: AuthError.invalidCallback)
            }
        }
        self.activeSession = nil

        // The Worker returns parameters in the URL fragment so the JWT never lands in server logs.
        let fragment = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.percentEncodedFragment ?? ""
        var parser = URLComponents()
        parser.percentEncodedQuery = fragment
        let items = Dictionary(
            (parser.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } },
            uniquingKeysWith: { _, latest in latest }
        )

        guard items["state"] == state else { throw AuthError.stateMismatch }
        guard let token = items["token"], !token.isEmpty else { throw AuthError.invalidCallback }

        let status = Keychain.save(token, for: .proxyAccessToken)
        guard status == errSecSuccess else { throw AuthError.keychainFailed(status) }
        Keychain.delete(.proxyToken)

        let session = PrivacyProxy.AccessSession.parse(
            token: token,
            fallbackEmail: items["email"],
            fallbackExp: items["exp"].flatMap(TimeInterval.init)
        )
        DiagnosticsLog.record(.info, category: "PrivacyProxy", "Signed in with Cloudflare Access")
        return session
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if os(iOS)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        if let keyWindow = activeScene?.windows.first(where: \.isKeyWindow) ?? activeScene?.windows.first {
            return keyWindow
        }
        return ASPresentationAnchor()
        #else
        return NSApp.keyWindow ?? NSApp.windows.first ?? ASPresentationAnchor()
        #endif
    }

    /// Constructed in a `nonisolated` context because `ASWebAuthenticationSession` delivers its
    /// completion callback on a background XPC queue on macOS (`SafariLaunchAgent`), which would
    /// trip Swift 6's `@MainActor` runtime assertion if the closure were created on `MainActor`.
    nonisolated private static func makeSession(
        url: URL,
        callbackURLScheme: String,
        continuation: CheckedContinuation<URL, any Error>
    ) -> ASWebAuthenticationSession {
        ASWebAuthenticationSession(url: url, callbackURLScheme: callbackURLScheme) { url, error in
            if let error {
                if let authErr = error as? ASWebAuthenticationSessionError,
                   authErr.code == .canceledLogin {
                    continuation.resume(throwing: AuthError.cancelled)
                } else {
                    continuation.resume(throwing: error)
                }
                return
            }
            guard let url else {
                continuation.resume(throwing: AuthError.invalidCallback)
                return
            }
            continuation.resume(returning: url)
        }
    }

    private static func randomState() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
