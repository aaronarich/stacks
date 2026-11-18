import Foundation

/// Plain text of an email for the models: the text part if there is one, otherwise the HTML
/// with styles, scripts, and tags stripped.
nonisolated enum EmailText {
    static func plain(_ email: ThreadEmail) -> String {
        plain(text: email.text, html: email.html)
    }

    static func plain(text: String?, html: String?) -> String {
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return tidy(text)
        }
        guard let html else { return "" }

        var text = html
            .replacing(#/(?is)<(style|script|head|title)\b.*?</\1\s*>/#, with: " ")
            .replacing(#/(?i)<br\s*/?>|</(p|div|tr|li|h[1-6])\s*>/#, with: "\n")
            .replacing(#/<[^>]+>/#, with: " ")
        for (entity, character) in [("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&rsquo;", "'"), ("&zwnj;", "")] {
            text = text.replacingOccurrences(of: entity, with: character, options: .caseInsensitive)
        }
        return tidy(text)
    }

    /// Collapse runs of spaces and blank lines.
    private static func tidy(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" }).joined(separator: " ") }
            .split(whereSeparator: \.isEmpty)
            .map { $0.joined(separator: "\n") }
            .joined(separator: "\n\n")
    }
}
