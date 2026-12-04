import Foundation
import NaturalLanguage

/// Ranks past manual filings for few-shot triage prompts by combining deterministic signals
/// (exact sender, same domain, AI corrections, recency) with on-device semantic similarity via
/// Apple's `NaturalLanguage` sentence embeddings.
///
/// Running inside an actor keeps `NLEmbedding` off the main thread and caches normalized vectors
/// across sorting passes so retrieving relevant precedents for a new email takes milliseconds.
actor SemanticPrecedentRanker {
    static let shared = SemanticPrecedentRanker()

    private var didLoadEmbedding = false
    private var embedding: NLEmbedding?
    /// Unit-normalized sentence vectors keyed by `"sender|subject"`.
    private var vectorCache: [String: [Double]] = [:]
    private static let maxCacheEntries = 600

    func rank(
        examples: [FilingExample],
        forSender sender: String,
        subject: String,
        bodyExcerpt: String,
        validLanes: Set<String>,
        limit: Int
    ) -> [FilingExample] {
        let eligible = examples.filter { $0.laneID == nil || validLanes.contains($0.laneID!) }
        guard !eligible.isEmpty else { return [] }

        let normalizedSender = sender.lowercased()
        let domain = normalizedSender.split(separator: "@").last.map { "@" + $0 }
        let queryText = Self.embeddingText(sender: normalizedSender, subject: subject, bodyExcerpt: bodyExcerpt)
        let queryVector = vector(for: queryText, cacheKey: nil)

        let total = max(eligible.count, 1)
        var scored: [(example: FilingExample, score: Double, recencyIndex: Int)] = []
        scored.reserveCapacity(eligible.count)

        for (index, example) in eligible.enumerated() {
            var score = 0.0

            if example.sender == normalizedSender {
                score += 1.0
            } else if let domain, example.sender.hasSuffix(domain) {
                score += 0.45
            }

            if example.correctedFromLaneID != nil {
                // Corrections capture the exact boundary cases the sorter previously got wrong.
                score += 0.30
            }

            if let queryVector {
                let key = "\(example.sender)|\(example.subject)"
                let text = Self.embeddingText(sender: example.sender, subject: example.subject, bodyExcerpt: nil)
                if let candidateVector = vector(for: text, cacheKey: key) {
                    let similarity = Self.dot(queryVector, candidateVector)
                    if similarity > 0 {
                        score += 0.85 * similarity
                    }
                }
            }

            // Gentle recency tie-breaker (eligible is oldest-first).
            score += 0.08 * (Double(index + 1) / Double(total))
            scored.append((example, score, index))
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.recencyIndex > rhs.recencyIndex
            }
            .prefix(limit)
            .map(\.example)
    }

    private func loadEmbeddingIfNeeded() -> NLEmbedding? {
        if !didLoadEmbedding {
            didLoadEmbedding = true
            embedding = NLEmbedding.sentenceEmbedding(for: .english)
        }
        return embedding
    }

    private func vector(for text: String, cacheKey: String?) -> [Double]? {
        if let cacheKey, let cached = vectorCache[cacheKey] { return cached }
        guard !text.isEmpty, let embedding = loadEmbeddingIfNeeded(),
              let raw = embedding.vector(for: text),
              let normalized = Self.normalize(raw) else { return nil }
        if let cacheKey {
            if vectorCache.count >= Self.maxCacheEntries { vectorCache.removeAll(keepingCapacity: true) }
            vectorCache[cacheKey] = normalized
        }
        return normalized
    }

    /// Combines subject, optional body opening, and readable sender tokens (e.g. `billing`, `acme`)
    /// so even terse subjects embed cleanly.
    private static func embeddingText(sender: String, subject: String, bodyExcerpt: String?) -> String {
        var parts: [String] = []
        let trimmedSubject = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSubject.isEmpty { parts.append(trimmedSubject) }

        if let bodyExcerpt {
            let cleanBody = bodyExcerpt
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
                .prefix(220)
            if !cleanBody.isEmpty { parts.append(String(cleanBody)) }
        }

        let senderTokens = sender
            .replacingOccurrences(of: "@", with: " ")
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .filter { token in
                let lower = token.lowercased()
                return lower.count >= 3 && !["com", "net", "org", "mail", "noreply", "no-reply", "info"].contains(lower)
            }
            .prefix(4)
            .joined(separator: " ")
        if !senderTokens.isEmpty { parts.append(senderTokens) }

        return parts.joined(separator: ". ")
    }

    private static func normalize(_ vector: [Double]) -> [Double]? {
        var sumSq = 0.0
        for value in vector { sumSq += value * value }
        let norm = sqrt(sumSq)
        guard norm > 1e-9 else { return nil }
        return vector.map { $0 / norm }
    }

    private static func dot(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count else { return 0 }
        var sum = 0.0
        for i in a.indices { sum += a[i] * b[i] }
        return sum
    }
}
