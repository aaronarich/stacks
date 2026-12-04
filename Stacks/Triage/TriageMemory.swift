import Foundation

/// One time you filed a thread by hand (drag, menu, or ⌘K). `laneID` is `nil` when you put it
/// back in Inbox. When the move undid an automatic sort, `correctedFromLaneID` records which lane
/// the sorter had wrongly picked so future prompts and lane descriptions learn the boundary.
nonisolated struct FilingExample: Codable, Hashable, Sendable {
    let sender: String
    let subject: String
    let laneID: String?
    let date: Date
    var correctedFromLaneID: String? = nil
}

/// What Stacks remembers about sorting one inbox. Saved on this device and mirrored through iCloud.
nonisolated struct TriageMemory: Codable, Hashable, Sendable {
    private static let maxExamples = 300
    /// How many of a sender's latest filings must agree before they become a rule.
    private static let ruleWindow = 3

    /// Inbox threads that were already looked at, so they aren't sorted again on every refresh
    /// and mail you put back in Inbox stays there. `nil` until the first refresh.
    var handled: Set<String>?
    /// Your own filing, oldest first. The AI's moves are never recorded here.
    var examples: [FilingExample] = []
    /// Senders whose mail you marked as spam: their mail goes to Spam without asking a model.
    /// Optional so memory saved before this existed still loads.
    var spamSenders: Set<String>?
    /// Senders you rescued from Spam: nothing from them is ever marked as spam automatically.
    var trustedSenders: Set<String>?

    func isSpammer(_ sender: String) -> Bool { spamSenders?.contains(sender.lowercased()) ?? false }
    func isTrusted(_ sender: String) -> Bool { trustedSenders?.contains(sender.lowercased()) ?? false }

    /// Your latest word on a sender wins.
    mutating func recordSpam(_ isSpam: Bool, sender: String) {
        let sender = sender.lowercased()
        guard !sender.isEmpty else { return }
        if isSpam {
            spamSenders = (spamSenders ?? []).union([sender])
            trustedSenders?.remove(sender)
        } else {
            trustedSenders = (trustedSenders ?? []).union([sender])
            spamSenders?.remove(sender)
        }
    }

    /// Where a sender stands: `true` for spam, `false` for trusted, `nil` for neither.
    func spamStatus(of sender: String) -> Bool? {
        isSpammer(sender) ? true : isTrusted(sender) ? false : nil
    }

    /// Puts a sender back where they stood, for Undo.
    mutating func setSpamStatus(_ status: Bool?, sender: String) {
        if let status {
            recordSpam(status, sender: sender)
        } else {
            spamSenders?.remove(sender.lowercased())
            trustedSenders?.remove(sender.lowercased())
        }
    }

    /// Combines this device's memory with iCloud's: everything either one knows.
    func merged(with remote: TriageMemory) -> TriageMemory {
        var result = self
        if let theirs = remote.handled { result.handled = (handled ?? []).union(theirs) }
        // If the two devices disagree about a sender, trusting them is the safer reading.
        let trusted = (trustedSenders ?? []).union(remote.trustedSenders ?? [])
        let spammers = (spamSenders ?? []).union(remote.spamSenders ?? []).subtracting(trusted)
        result.trustedSenders = trusted.isEmpty ? nil : trusted
        result.spamSenders = spammers.isEmpty ? nil : spammers
        let known = Set(examples)
        result.examples = Array(
            (examples + remote.examples.filter { !known.contains($0) })
                .sorted { $0.date < $1.date }
                .suffix(Self.maxExamples)
        )
        return result
    }

    @discardableResult
    mutating func record(
        sender: String,
        subject: String,
        laneID: String?,
        correctedFromLaneID: String? = nil
    ) -> FilingExample {
        let example = FilingExample(
            sender: sender.lowercased(),
            subject: String(subject.prefix(120)),
            laneID: laneID,
            date: .now,
            correctedFromLaneID: correctedFromLaneID
        )
        examples.append(example)
        if examples.count > Self.maxExamples { examples.removeFirst(examples.count - Self.maxExamples) }
        return example
    }

    /// Takes back a filing that was undone, so the sorter doesn't learn from it.
    mutating func forget(_ example: FilingExample) {
        if let index = examples.lastIndex(of: example) { examples.remove(at: index) }
    }

    func hasHistory(sender: String) -> Bool {
        examples.contains { $0.sender == sender.lowercased() }
    }

    /// The lane this sender's mail goes to, if your recent filing of them all points at one lane.
    /// Mixed filing (or putting their mail back in Inbox) means no rule: the models decide.
    func lane(forSender sender: String, validLanes: Set<String>) -> String? {
        let recent = examples.filter { $0.sender == sender.lowercased() }.suffix(Self.ruleWindow)
        guard let laneID = recent.last?.laneID, validLanes.contains(laneID),
              recent.allSatisfy({ $0.laneID == laneID }) else { return nil }
        return laneID
    }

    /// Past filing to show the models: this sender first, then their domain, then AI corrections,
    /// then the most recent. Used directly as a fallback when sentence embeddings aren't available.
    func examples(relevantTo sender: String, validLanes: Set<String>, limit: Int) -> [FilingExample] {
        let sender = sender.lowercased()
        let domain = sender.split(separator: "@").last.map { "@" + $0 }
        func rank(_ example: FilingExample) -> Int {
            if example.sender == sender { return example.correctedFromLaneID != nil ? 0 : 1 }
            if let domain, example.sender.hasSuffix(domain) { return example.correctedFromLaneID != nil ? 2 : 3 }
            if example.correctedFromLaneID != nil { return 4 }
            return 5
        }
        return examples
            .filter { $0.laneID == nil || validLanes.contains($0.laneID!) }
            .reversed()
            .enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .prefix(limit)
            .map(\.element)
    }
}
