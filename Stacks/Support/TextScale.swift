import SwiftUI

extension EnvironmentValues {
    /// Multiplier for board text (cards and lane headers). Set in Settings.
    @Entry var boardTextScale: Double = 1
}

enum TextScale {
    static let range = 0.8...1.8
    static let step = 0.1

    static func clamp(_ value: Double) -> Double {
        min(max((value * 10).rounded() / 10, range.lowerBound), range.upperBound)
    }
}

extension Font {
    /// A text style scaled by `scale`. macOS ignores Dynamic Type, so on the Mac this uses the
    /// system's point size for each style. On iOS, Dynamic Type handles sizing instead.
    ///
    /// Mail text (senders, subjects) is plain San Francisco; `.rounded` is for what Stacks says
    /// about it (lane names, counts, chips). No serifs.
    static func scaled(_ style: Font.TextStyle, _ scale: Double, weight: Font.Weight? = nil, design: Font.Design = .default) -> Font {
        #if os(macOS)
        let base: Double = switch style {
        case .largeTitle: 26
        case .title: 22
        case .title2: 17
        case .title3: 15
        case .headline, .body: 13
        case .callout: 12
        case .subheadline: 11
        case .footnote, .caption, .caption2: 10
        @unknown default: 13
        }
        let resolvedWeight = weight ?? (style == .headline ? .bold : .regular)
        return .system(size: base * scale, weight: resolvedWeight, design: design)
        #else
        // iOS: Dynamic Type handles text size, but its styles run large for a board of cards,
        // so each is stepped down one size (a subject in "callout" is drawn as "subheadline").
        let smaller: Font.TextStyle = switch style {
        case .largeTitle: .title
        case .title: .title2
        case .title2: .title3
        case .title3: .headline
        case .headline, .body: .callout
        case .callout: .subheadline
        case .subheadline: .footnote
        case .footnote: .caption
        default: style
        }
        return .system(smaller, design: design, weight: weight)
        #endif
    }
}
