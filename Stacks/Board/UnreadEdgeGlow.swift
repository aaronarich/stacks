import SwiftUI

/// A very soft blue glow on the left or right edge of the board when a lane with unread mail is
/// scrolled out of view on that side. The glow follows the scroll: it fades as the lane slides
/// into view and is gone once the lane is fully showing.
///
/// This lives in its own modifier so the scroll position (which changes every frame) only
/// re-renders the glow, not the whole board.
extension View {
    /// Apply to the horizontal `ScrollView` holding the lanes. Each lane inside must call
    /// `reportsLaneFrame(_:)`, and the scroll content must define the `"board"` coordinate space.
    func unreadEdgeGlow(unread: Set<Column>) -> some View {
        modifier(UnreadEdgeGlow(unread: Set(unread.map(\.id))))
    }

    /// Tells the enclosing `unreadEdgeGlow` where this lane is, in the scroll content's space.
    func reportsLaneFrame(_ column: Column) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(key: LaneFramesKey.self, value: [column.id: proxy.frame(in: .named(UnreadEdgeGlow.space))])
            }
        }
    }
}

/// Keyed by `Column.id`, since the preference machinery wants plain value types.
private struct LaneFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

private struct UnreadEdgeGlow: ViewModifier {
    static let space = "board"

    /// `Column.id`s of the lanes holding unread mail.
    let unread: Set<String>
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var laneFrames: [String: CGRect] = [:]
    /// The part of the scroll content that's showing, in the content's own coordinates.
    @State private var visible = CGRect.zero

    func body(content: Content) -> some View {
        let left = strength(on: .leading)
        let right = strength(on: .trailing)

        content
            .onPreferenceChange(LaneFramesKey.self) { laneFrames = $0 }
            .onScrollGeometryChange(for: CGRect.self) { $0.visibleRect } action: { _, rect in visible = rect }
            .overlay(alignment: .leading) { glow(.leading, left) }
            .overlay(alignment: .trailing) { glow(.trailing, right) }
            // Scrolling drives the strength; the slow easing makes it swell in and fade out like
            // mist, and a new unread lane appearing off-screen fades in. Reduce Motion gets no
            // easing and no drifting.
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.9), value: left)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.9), value: right)
    }

    /// 0 (nothing unread hidden on this side) to 1 (an unread lane is completely out of view).
    /// Squared, so a lane that's mostly showing only leaves a faint hint.
    private func strength(on edge: HorizontalEdge) -> Double {
        guard visible.width > 0 else { return 0 }
        var strongest = 0.0
        for id in unread {
            guard let frame = laneFrames[id], frame.width > 0 else { continue }
            guard (frame.midX < visible.midX) == (edge == .leading) else { continue }
            let showing = max(0, min(frame.maxX, visible.maxX) - max(frame.minX, visible.minX))
            let hidden = max(0, 1 - showing / frame.width)
            strongest = max(strongest, hidden * hidden)
        }
        return strongest
    }

    /// Light peeking in from the hidden side: a soft ellipse of blue centred on the window's edge,
    /// brightest in the last couple of points and gone within a thumb's width, tapering to
    /// nothing toward the top and bottom. A wide faint halo and a tight bright core breathe and
    /// drift slightly out of step, which is what makes it feel alive rather than painted on.
    /// In dark mode it's added to what's beneath (so it reads as light, not a grey film).
    private func glow(_ edge: HorizontalEdge, _ strength: Double) -> some View {
        let center: UnitPoint = edge == .leading ? .leading : .trailing
        let blue = Color(red: 0.22, green: 0.55, blue: 1)

        /// Half an ellipse hugging the edge, reaching `depth` points into the window.
        func light(depth: CGFloat, peak: Double) -> some View {
            EllipticalGradient(
                stops: [
                    .init(color: blue.opacity(peak), location: 0),
                    .init(color: blue.opacity(peak * 0.38), location: 0.3),
                    .init(color: blue.opacity(peak * 0.1), location: 0.65),
                    .init(color: blue.opacity(0), location: 1),
                ],
                center: center,
                startRadiusFraction: 0,
                endRadiusFraction: 0.5
            )
            .frame(width: depth * 2)
        }

        return TimelineView(.animation(minimumInterval: 1.0 / 30, paused: strength == 0 || reduceMotion)) { timeline in
            let time = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
            GeometryReader { proxy in
                let height = proxy.size.height
                ZStack(alignment: Alignment(horizontal: edge == .leading ? .leading : .trailing, vertical: .center)) {
                    light(depth: 46, peak: 0.2)
                        .frame(height: height * (0.74 + 0.05 * sin(time * 0.5)))
                        .offset(y: height * 0.025 * sin(time * 0.23))
                        .opacity(0.8 + 0.2 * sin(time * 0.7))
                    light(depth: 13, peak: 0.6)
                        .frame(height: height * (0.5 + 0.06 * sin(time * 0.62 + 1.7)))
                        .offset(y: height * 0.04 * sin(time * 0.31 + 0.9))
                        .opacity(0.75 + 0.25 * sin(time * 0.9 + 2.1))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge == .leading ? .leading : .trailing)
            }
        }
        .frame(width: 92)
        .blendMode(colorScheme == .dark ? .plusLighter : .normal)
        .opacity(strength)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
