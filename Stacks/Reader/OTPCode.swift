import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// A one-time verification code extracted from an inbound email — either from the proposed
/// `OTP-Token` header (`OTP-Token: "123456"; origin="https://example.com"`) or heuristically
/// from the subject and body when the sender doesn't include the header yet.
nonisolated struct OTPCode: Sendable, Hashable {
    enum Source: Sendable, Hashable {
        case header
        case message
    }

    let code: String
    /// Host from `OTP-Token`'s `origin` parameter (e.g. `example.com`), when provided.
    let originHost: String?
    let source: Source

    // MARK: - OTP-Token header parsing

    /// Parses the `OTP-Token` header (lowercased keys, as returned by `ResendClient.receivedHeaders`).
    /// Supports RFC 8941 structured strings (`"123456"; origin="https://example.com"`) as well as
    /// unquoted values.
    static func parse(headers: [String: String]) -> OTPCode? {
        guard let raw = headers["otp-token"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }

        let parts = raw.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let first = parts.first, !first.isEmpty else { return nil }

        let rawCode = unquote(first)
        guard isValidCode(rawCode, strict: false) else { return nil }

        var originHost: String?
        for param in parts.dropFirst() {
            let kv = param.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let key = kv[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if key == "origin" {
                let value = unquote(kv[1].trimmingCharacters(in: .whitespacesAndNewlines))
                originHost = extractHost(from: value)
            }
        }

        return OTPCode(code: normalizeCode(rawCode), originHost: originHost, source: .header)
    }

    // MARK: - Subject / body fallback extraction

    static func extract(from email: ThreadEmail) -> OTPCode? {
        guard email.direction == "inbound" else { return nil }
        return extract(subject: email.subject, body: EmailText.plain(email))
    }

    static func extract(subject: String?, body: String) -> OTPCode? {
        let subjectText = (subject ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let bodySample = String(body.prefix(3500))
        let combined = "\(subjectText)\n\(bodySample)"

        guard hasOTPContext(in: combined) else { return nil }

        // 1. Subject line often puts the code front and center ("482910 is your code", "Code: 482910").
        if !subjectText.isEmpty, let code = extractFromLine(subjectText, requireContext: false) {
            return OTPCode(code: code, originHost: nil, source: .message)
        }

        // 2. Inline phrase + code anywhere in the opening body text.
        if let code = extractInline(from: bodySample) {
            return OTPCode(code: code, originHost: nil, source: .message)
        }

        // 3. Standalone code on its own line within 3 lines after a verification-code cue
        //    (the standard layout for Cloudflare Access, GitHub, Google, Stripe, etc.).
        if let code = extractStandaloneAfterCue(from: bodySample) {
            return OTPCode(code: code, originHost: nil, source: .message)
        }

        return nil
    }

    private static let strongContextCues = [
        "verification code", "verify your", "one-time", "one time", "passcode",
        "security code", "login code", "log in code", "log-in code",
        "sign-in code", "sign in code", "signin code",
        "authentication code", "auth code", "2fa", "two-factor", "two factor",
        "confirmation code", "access code", "temporary code", "single-use code",
        "pin code", "one-time pin", "one time pin", "your pin",
        "enter this code", "enter the code", "use this code", "use the code",
        "your code is", "your code:", "code is:", "otp",
    ]

    private static let promoRejectCues = [
        "promo code", "discount code", "coupon code", "referral code", "gift code", "voucher code",
    ]

    private static func hasOTPContext(in text: String) -> Bool {
        let lower = text.lowercased()
        let hasStrong = strongContextCues.contains { lower.contains($0) }
        guard hasStrong else { return false }
        // Don't mistake a marketing email with "use this code" + "promo code" for a login OTP.
        let looksLikePromo = promoRejectCues.contains { lower.contains($0) }
        if looksLikePromo {
            let authOnly = ["verification code", "one-time", "one time", "passcode", "security code",
                            "login code", "sign-in code", "sign in code", "authentication code", "2fa", "two-factor", "otp"]
            return authOnly.contains { lower.contains($0) }
        }
        return true
    }

    private static func extractFromLine(_ line: String, requireContext: Bool) -> String? {
        if let inline = extractInline(from: line) { return inline }
        guard !requireContext else { return nil }
        // Subject like "482910 - Cloudflare Access" or "[App] 482-910"
        for match in line.matches(of: #/(?:^|[^A-Za-z0-9$€£#])(\d{6,8}|\d{3}[-\s]\d{3})\b/#) {
            let candidate = String(match.output.1)
            if isAcceptableNumericCandidate(candidate, in: line, range: match.range) {
                return normalizeCode(candidate)
            }
        }
        return nil
    }

    private static func extractInline(from text: String) -> String? {
        // Code immediately after a cue: "verification code is 482910", "PIN: 482-910", "code: A1B2C3"
        let afterPattern = #/(?i)(?:verification|security|login|log[-\s]?in|sign[-\s]?in|authentication|auth|confirmation|access|one[-\s]?time|temporary|single[-\s]?use|pass|otp|pin|your|this|the)\s+(?:code|pin|passcode|token|otp)\s*(?:is\b|:|#)?\s*([0-9]{4,8}|[0-9]{3}[-\s][0-9]{3}|[A-Z0-9]{6,8})\b/#
        for match in text.matches(of: afterPattern) {
            let raw = String(match.output.1)
            if isAcceptableCandidate(raw, in: text, range: match.range, explicitCue: true) {
                return normalizeCode(raw)
            }
        }

        // Code before a cue: "482910 is your verification code"
        let beforePattern = #/(?i)(?:^|[^A-Za-z0-9$€£#])([0-9]{4,8}|[0-9]{3}[-\s][0-9]{3}|[A-Z0-9]{6,8})\s+is\s+your\s+(?:[\w-]+\s+){0,3}(?:code|pin|passcode|otp|token)\b/#
        for match in text.matches(of: beforePattern) {
            let raw = String(match.output.1)
            if isAcceptableCandidate(raw, in: text, range: match.range, explicitCue: true) {
                return normalizeCode(raw)
            }
        }

        return nil
    }

    private static func extractStandaloneAfterCue(from text: String) -> String? {
        let lines = text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var linesSinceCue = Int.max
        for line in lines {
            // Check if this line itself is a standalone code right after a cue.
            if linesSinceCue <= 3 {
                let cleaned = line.trimmingCharacters(in: CharacterSet(charactersIn: ".•·:[]()"))
                if cleaned.wholeMatch(of: #/^([0-9]{4,8}|[0-9]{3}[-\s][0-9]{3}|[0-9]{4}[-\s][0-9]{4}|[A-Z0-9]{6,8})$/#) != nil,
                   isAcceptableCandidate(cleaned, in: line, range: line.startIndex..<line.endIndex, explicitCue: false) {
                    return normalizeCode(cleaned)
                }
            }

            let lower = line.lowercased()
            if strongContextCues.contains(where: lower.contains)
                || lower.contains("code")
                || lower.contains("pin")
                || lower.contains("passcode") {
                linesSinceCue = 1
            } else if linesSinceCue < Int.max {
                linesSinceCue += 1
            }
        }
        return nil
    }

    private static func isAcceptableCandidate(_ raw: String, in text: String, range: Range<String.Index>, explicitCue: Bool) -> Bool {
        let digits = raw.filter(\.isNumber)
        let letters = raw.filter(\.isLetter)
        // Alphanumeric codes must contain at least 2 digits and uppercase letters (never normal words).
        if !letters.isEmpty {
            guard digits.count >= 2, raw == raw.uppercased() else { return false }
            return isValidCode(raw, strict: true)
        }
        return isAcceptableNumericCandidate(raw, in: text, range: range, explicitCue: explicitCue)
    }

    private static func isAcceptableNumericCandidate(_ raw: String, in text: String, range: Range<String.Index>, explicitCue: Bool = false) -> Bool {
        let digits = raw.filter(\.isNumber)
        guard (4...8).contains(digits.count) else { return false }

        // Avoid years (e.g. 2026) when 4 digits unless directly after an explicit "code is" cue.
        if digits.count == 4, !explicitCue, let year = Int(digits), (1990...2099).contains(year) {
            return false
        }

        // Look at up to 24 characters immediately before the match to filter out addresses,
        // order numbers, currency amounts, and phone numbers.
        let prefixStart = text.index(range.lowerBound, offsetBy: -24, limitedBy: text.startIndex) ?? text.startIndex
        let before = text[prefixStart..<range.lowerBound].lowercased()
        let rejectPrefixes = ["order #", "order ", "invoice #", "invoice ", "ticket #", "case #", "box ", "po box", "p.o. box", "tel:", "phone"]
        if rejectPrefixes.contains(where: before.contains) { return false }
        if before.hasSuffix("$") || before.hasSuffix("€") || before.hasSuffix("£") { return false }
        // US state + 5-digit ZIP code (e.g. "sc 29602").
        if digits.count == 5, before.firstMatch(of: #/(?:^|[\s,])(?:[a-z]{2})\s+$/#) != nil {
            return false
        }

        return true
    }

    private static func isValidCode(_ code: String, strict: Bool) -> Bool {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (4...16).contains(trimmed.count) else { return false }
        guard trimmed.contains(where: { $0.isNumber || $0.isLetter }) else { return false }
        if strict {
            return !trimmed.contains(where: \.isNewline)
        }
        return !trimmed.contains(where: \.isWhitespace)
    }

    private static func normalizeCode(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Collapse formatted numeric codes like "123-456" or "123 456" to "123456" for clean paste.
        if trimmed.allSatisfy({ $0.isNumber || $0 == "-" || $0 == " " }) {
            return trimmed.filter(\.isNumber)
        }
        return trimmed
    }

    private static func unquote(_ text: String) -> String {
        guard text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") else { return text }
        let inner = text.dropFirst().dropLast()
        return inner
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    private static func extractHost(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let host = URL(string: trimmed)?.host(), !host.isEmpty {
            return host.lowercased()
        }
        if let host = URL(string: "https://" + trimmed)?.host(), !host.isEmpty {
            return host.lowercased()
        }
        return nil
    }
}

/// Copies a verification code to the system clipboard on macOS or iOS.
enum OTPClipboard {
    static func copy(_ code: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        #else
        UIPasteboard.general.string = code
        #endif
    }
}

/// Compact one-tap "Copy 123456" pill shown on recent OTP cards, New rows, and the reader banner.
struct CopyOTPPill: View {
    let otp: OTPCode
    var accentColor: Color = .accentColor
    var compact = false
    @Environment(\.colorScheme) private var colorScheme
    @State private var copied = false

    var body: some View {
        Button {
            OTPClipboard.copy(otp.code)
            withAnimation(.snappy(duration: 0.2)) { copied = true }
            Task {
                try? await Task.sleep(for: .seconds(2))
                withAnimation(.smooth(duration: 0.2)) { copied = false }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: copied ? "checkmark" : "key.fill")
                    .font(.system(size: compact ? 10 : 11, weight: .semibold))
                Text(copied ? "Copied" : otp.code)
                    .font(.system(compact ? .caption : .subheadline, design: .monospaced, weight: .semibold))
                if !copied, !compact, let host = otp.originHost {
                    Text("· \(host)")
                        .font(.system(.caption, design: .rounded, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .foregroundStyle(copied ? Color.green : accentColor)
            .padding(.horizontal, compact ? 9 : 11)
            .padding(.vertical, compact ? 4 : 6)
            .background(
                (copied ? Color.green : accentColor).opacity(colorScheme == .dark ? 0.18 : 0.13),
                in: Capsule()
            )
            .overlay {
                Capsule().strokeBorder(
                    (copied ? Color.green : accentColor).opacity(colorScheme == .dark ? 0.42 : 0.32),
                    lineWidth: 0.75
                )
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(otp.originHost.map { "Copy verification code \(otp.code) for \($0)" } ?? "Copy verification code \(otp.code)")
        .accessibilityLabel(copied ? "Copied code \(otp.code)" : "Copy verification code \(otp.code)")
    }
}
