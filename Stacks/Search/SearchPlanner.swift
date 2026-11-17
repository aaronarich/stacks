import ClaudeForFoundationModels
import Foundation
import FoundationModels

/// How to look for the email someone described: keyword searches to try, plus optional filters.
nonisolated struct SearchPlan: Sendable {
    /// Alternative searches. Each is a few words that must all appear in the email.
    var keywordSets: [String]
    var sender: String?
    /// `YYYY-MM-DD`.
    var startDate: String?
    var endDate: String?

    var hasFilters: Bool { sender != nil || startDate != nil || endDate != nil }

    /// One line telling the user what was actually searched.
    var summary: String {
        var parts = [keywordSets.map { "“\($0)”" }.joined(separator: ", ")]
        if let sender { parts.append("from \(sender)") }
        if let startDate { parts.append("since \(startDate)") }
        if let endDate { parts.append("until \(endDate)") }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

nonisolated enum SearchPlanError: LocalizedError {
    case noModel
    case nothingToSearch

    var errorDescription: String? {
        switch self {
        case .noModel: "AI search needs Apple Intelligence turned on, or a Claude API key in Settings."
        case .nothingToSearch: "The AI couldn't turn that into a search. Try describing the email differently."
        }
    }
}

/// Turns a description ("the receipt for my developer membership last week") into searches that
/// Resend's keyword search can run. Resend only finds emails containing every word typed, so the
/// model's job is picking words likely to be in the email, with synonyms as alternatives.
/// On-device model first; Claude if it's unavailable or fails and a key is set.
nonisolated struct SearchPlanner: Sendable {
    let claudeAPIKey: String?

    func plan(for description: String) async throws -> SearchPlan {
        var firstError: Error?
        if case .available = SystemLanguageModel.default.availability {
            do {
                return try await run(SystemLanguageModel.default, description)
            } catch {
                firstError = error
            }
        }
        if let claudeAPIKey {
            let claude = ClaudeLanguageModel(name: .opus5_5, auth: .apiKey(claudeAPIKey), fixedEffort: .low, fallbacks: .serverDefault)
            return try await run(claude, description)
        }
        throw firstError ?? SearchPlanError.noModel
    }

    private func run(_ model: some LanguageModel, _ description: String) async throws -> SearchPlan {
        let session = LanguageModelSession(model: model, instructions: instructions)
        let response = try await session.respond(to: "Description: \(description.prefix(300))", schema: try schema())

        func field(_ name: String) -> String? {
            let value = (try? response.content.value(String.self, forProperty: name))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty || ["none", "n/a", "null"].contains(value.lowercased()) ? nil : value
        }
        func date(_ name: String) -> String? {
            field(name).flatMap { $0.wholeMatch(of: #/\d{4}-\d{2}-\d{2}/#) != nil ? $0 : nil }
        }

        var seen = Set<String>()
        let keywordSets = ["search1", "search2", "search3"]
            .compactMap(field)
            // Strip search operators the model might invent, and keep each search short.
            .map { $0.replacing(#/["()\-:]/#, with: " ").split(whereSeparator: \.isWhitespace).prefix(5).joined(separator: " ") }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        guard !keywordSets.isEmpty else { throw SearchPlanError.nothingToSearch }

        return SearchPlan(
            keywordSets: keywordSets,
            sender: field("sender").map { String($0.prefix(60)) },
            startDate: date("startDate"),
            endDate: date("endDate")
        )
    }

    private var instructions: String {
        """
        You help find an email in someone's mailbox. They describe the email; you write searches \
        for a mail search engine.

        The engine only finds emails that contain EVERY word of a search, so each search must be \
        one to three plain words that would literally appear in the email's subject or body. \
        No filler words, no punctuation. Give up to three searches that use different words for \
        the same thing (for example "receipt", "invoice", "order confirmation"), most likely first.

        sender: a name, company, or domain, only if the description says who sent it. Otherwise empty.
        startDate and endDate: YYYY-MM-DD, only if the description mentions when. Otherwise empty.
        Today is \(Date.now.formatted(.iso8601.year().month().day())).
        """
    }

    private func schema() throws -> GenerationSchema {
        func text(_ name: String, _ description: String) -> DynamicGenerationSchema.Property {
            .init(name: name, description: description, schema: DynamicGenerationSchema(type: String.self))
        }
        let root = DynamicGenerationSchema(name: "SearchPlan", properties: [
            text("search1", "Most likely search: 1-3 words that appear in the email"),
            text("search2", "Alternative wording, or empty"),
            text("search3", "Another alternative, or empty"),
            text("sender", "Who sent it, or empty"),
            text("startDate", "Earliest date YYYY-MM-DD, or empty"),
            text("endDate", "Latest date YYYY-MM-DD, or empty"),
        ])
        return try GenerationSchema(root: root, dependencies: [])
    }
}
