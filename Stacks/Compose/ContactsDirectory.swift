import Contacts
import Observation
import SwiftUI

/// One addressable person from Apple Contacts or your recent mail history.
nonisolated struct ContactEntry: Identifiable, Hashable, Sendable {
    var id: String { email.lowercased() }
    let name: String
    let email: String
    let fromAppleContacts: Bool

    /// Ready to drop into a To / Cc / Bcc field: `Name <email>` when a name is known, else `email`.
    var formatted: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != email.lowercased() else { return email }
        let safeName = trimmed.replacing("\"", with: "")
        return "\(safeName) <\(email)>"
    }
}

/// Native Apple Contacts (`Contacts.framework`) lookup for composing emails, combined with
/// recent senders/recipients from Stacks so autocomplete works even without Contacts access.
@Observable
final class ContactsDirectory {
    static let shared = ContactsDirectory()

    private(set) var appleContacts: [ContactEntry] = []
    private(set) var authStatus: CNAuthorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
    private(set) var isLoading = false
    @ObservationIgnored private var hasLoaded = false

    /// True when the user hasn't been asked for Contacts access yet.
    var canRequestAccess: Bool { authStatus == .notDetermined }

    var isAuthorized: Bool {
        #if os(iOS)
        authStatus == .authorized || authStatus == .limited
        #else
        authStatus == .authorized
        #endif
    }

    /// Loads Apple Contacts in the background if permission was already granted. Never prompts.
    func loadIfAuthorized() async {
        authStatus = CNContactStore.authorizationStatus(for: .contacts)
        guard isAuthorized, !hasLoaded, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        appleContacts = await Self.fetchAppleContacts()
        hasLoaded = true
    }

    /// Prompts for Apple Contacts access (when not yet decided) and loads email addresses.
    func requestAccessAndLoad() async {
        let store = CNContactStore()
        _ = try? await store.requestAccess(for: .contacts)
        authStatus = CNContactStore.authorizationStatus(for: .contacts)
        guard isAuthorized else { return }
        hasLoaded = false
        await loadIfAuthorized()
    }

    /// Returns ranked recipient suggestions for the trailing token currently being typed.
    func suggestions(
        for input: String,
        recentSenders: [String: String],
        threads: [ThreadSummary],
        limit: Int = 6
    ) -> [ContactEntry] {
        let query = Self.trailingToken(in: input).lowercased()
        guard !query.isEmpty else { return [] }

        let existing = Set(
            ComposeFormat.parseAddresses(Self.prefixBeforeTrailingToken(in: input))
                .map { EmailAddress(parsing: $0).address.lowercased() }
        )

        // Merge Apple Contacts first so full contact names take precedence over raw mail addresses.
        var byEmail: [String: ContactEntry] = [:]
        for entry in appleContacts {
            let key = entry.email.lowercased()
            if byEmail[key] == nil { byEmail[key] = entry }
        }
        for (address, name) in recentSenders {
            let key = address.lowercased()
            if byEmail[key] == nil {
                byEmail[key] = ContactEntry(name: name, email: address, fromAppleContacts: false)
            }
        }
        for thread in threads {
            if let sender = thread.sender, !sender.address.isEmpty {
                let key = sender.address.lowercased()
                if byEmail[key] == nil {
                    byEmail[key] = ContactEntry(name: sender.name ?? "", email: sender.address, fromAppleContacts: false)
                }
            }
        }

        var scored: [(score: Int, entry: ContactEntry)] = []
        for (key, entry) in byEmail where !existing.contains(key) {
            let nameLower = entry.name.lowercased()
            let score: Int?
            if nameLower.hasPrefix(query) {
                score = entry.fromAppleContacts ? 0 : 1
            } else if key.hasPrefix(query) {
                score = entry.fromAppleContacts ? 2 : 3
            } else if nameLower.split(whereSeparator: \.isWhitespace).contains(where: { $0.hasPrefix(query) }) {
                score = entry.fromAppleContacts ? 4 : 5
            } else if nameLower.contains(query) || key.contains(query) {
                score = entry.fromAppleContacts ? 6 : 7
            } else {
                score = nil
            }
            if let score { scored.append((score, entry)) }
        }

        return scored
            .sorted { a, b in
                if a.score != b.score { return a.score < b.score }
                return (a.entry.name.isEmpty ? a.entry.email : a.entry.name)
                    .localizedCaseInsensitiveCompare(b.entry.name.isEmpty ? b.entry.email : b.entry.name) == .orderedAscending
            }
            .prefix(limit)
            .map(\.entry)
    }

    /// Replaces the partial token after the last comma with the picked contact, ready for the next.
    static func applying(_ entry: ContactEntry, to raw: String) -> String {
        let prefix = prefixBeforeTrailingToken(in: raw)
        if prefix.isEmpty {
            return "\(entry.formatted), "
        }
        return "\(prefix), \(entry.formatted), "
    }

    static func trailingToken(in raw: String) -> String {
        let piece = raw.split(separator: ",", omittingEmptySubsequences: false).last.map(String.init) ?? raw
        return piece.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func prefixBeforeTrailingToken(in raw: String) -> String {
        guard let comma = raw.lastIndex(of: ",") else { return "" }
        return raw[..<comma].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @concurrent
    private static func fetchAppleContacts() async -> [ContactEntry] {
        let store = CNContactStore()
        let keys: [CNKeyDescriptor] = [
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactNicknameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
        ]
        let request = CNContactFetchRequest(keysToFetch: keys)
        var results: [ContactEntry] = []
        var seen = Set<String>()
        try? store.enumerateContacts(with: request) { contact, _ in
            guard !contact.emailAddresses.isEmpty else { return }
            let formattedName = CNContactFormatter.string(from: contact, style: .fullName)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallbackName = contact.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = formattedName.isEmpty ? fallbackName : formattedName
            for labeled in contact.emailAddresses {
                let email = (labeled.value as String).trimmingCharacters(in: .whitespacesAndNewlines)
                let key = email.lowercased()
                guard !email.isEmpty, email.contains("@"), seen.insert(key).inserted else { continue }
                results.append(ContactEntry(name: name, email: email, fromAppleContacts: true))
            }
        }
        return results
    }
}

/// Compact recipient autocomplete bar shown directly beneath an active To / Cc / Bcc field.
struct RecipientSuggestionsStrip: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Binding var text: String
    let horizontalPadding: CGFloat

    private let directory = ContactsDirectory.shared

    var body: some View {
        let token = ContactsDirectory.trailingToken(in: text)
        let matches = directory.suggestions(for: text, recentSenders: model.senderNames, threads: model.threads)

        if !token.isEmpty && (!matches.isEmpty || directory.canRequestAccess) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(matches) { entry in
                        Button {
                            text = ContactsDirectory.applying(entry, to: text)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: entry.fromAppleContacts ? "person.crop.circle.fill" : "envelope.fill")
                                    #if os(iOS)
                                    .font(.caption)
                                    #else
                                    .font(.system(size: 10.5))
                                    #endif
                                    .foregroundStyle(entry.fromAppleContacts ? Color.accentColor : Color.secondary)
                                if !entry.name.isEmpty {
                                    Text(entry.name)
                                        #if os(iOS)
                                        .font(.footnote.weight(.semibold))
                                        #else
                                        .font(.system(size: 11.5, weight: .semibold))
                                        #endif
                                        .foregroundStyle(.primary)
                                }
                                Text(entry.email)
                                    #if os(iOS)
                                    .font(.footnote)
                                    #else
                                    .font(.system(size: 11))
                                    #endif
                                    .foregroundStyle(.secondary)
                            }
                            .lineLimit(1)
                            .fixedSize()
                            #if os(iOS)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            #else
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            #endif
                            .background(.primary.opacity(colorScheme == .dark ? 0.09 : 0.06), in: Capsule())
                            .overlay {
                                Capsule().strokeBorder(.primary.opacity(colorScheme == .dark ? 0.12 : 0.09), lineWidth: 0.75)
                            }
                        }
                        .buttonStyle(.plain)
                    }

                    if directory.canRequestAccess {
                        Button {
                            Task { await directory.requestAccessAndLoad() }
                        } label: {
                            Label("Use Apple Contacts", systemImage: "person.crop.circle.badge.plus")
                                #if os(iOS)
                                .font(.system(.footnote, design: .rounded, weight: .medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                #else
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                #endif
                                .lineLimit(1)
                                .fixedSize()
                                .foregroundStyle(Color.accentColor)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Suggest people from your Apple Contacts as you type")
                    }
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, 6)
            }
            .background(.primary.opacity(colorScheme == .dark ? 0.025 : 0.02))
            .task { await directory.loadIfAuthorized() }
        }
    }
}
