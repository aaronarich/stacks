import SwiftUI

/// A lane as a beacon shows it.
struct LaneBeaconItem: Identifiable, Equatable {
    /// `Column.id`.
    let id: String
    let title: String
    let color: Color
    let unread: Int
}

/// Beacons on the left or right edge of the board for lanes with unread mail that are scrolled
/// out of view on that side: a pill naming the lane and its count, over a halo of the lane's
/// own color leaking in from where the lane is. A beacon ripples when more mail lands in its
/// lane, and clicking it scrolls there. They go as their lanes come into view.
///
/// This lives in its own modifier so the scroll position (which changes every frame) only
/// re-renders the beacons, not the whole board.
extension View {
    /// Apply to the horizontal `ScrollView` holding the lanes. Each lane inside must call
    /// `reportsLaneFrame(_:)`, and the scroll content must define the `"board"` coordinate space.
    func laneBeacons(_ items: [LaneBeaconItem], onPick: @escaping (String) -> Void) -> some View {
        modifier(LaneBeacons(items: items, onPick: onPick))
    }

    /// Tells the enclosing `laneBeacons` where this lane is, in the scroll content's space.
    func reportsLaneFrame(_ column: Column) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(key: LaneFramesKey.self, value: [column.id: proxy.frame(in: .named(LaneBeacons.space))])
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

private struct LaneBeacons: ViewModifier {
    static let space = "board"

    let items: [LaneBeaconItem]
    let onPick: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var laneFrames: [String: CGRect] = [:]
    /// The part of the scroll content that's showing, in the content's own coordinates.
    @State private var visible = CGRect.zero

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(LaneFramesKey.self) { laneFrames = $0 }
            .onScrollGeometryChange(for: CGRect.self) { $0.visibleRect } action: { _, rect in visible = rect }
            .overlay(alignment: .leading) { stack(.leading) }
            .overlay(alignment: .trailing) { stack(.trailing) }
    }

    /// Lanes with unread mail that are mostly out of view past this edge, nearest first.
    private func hidden(past edge: HorizontalEdge) -> [LaneBeaconItem] {
        guard visible.width > 0 else { return [] }
        return items.filter { item in
            guard item.unread > 0, let frame = laneFrames[item.id], frame.width > 0 else { return false }
            guard (frame.midX < visible.midX) == (edge == .leading) else { return false }
            let showing = max(0, min(frame.maxX, visible.maxX) - max(frame.minX, visible.minX))
            // A lane you can see a good part of doesn't need pointing at.
            return showing / frame.width < 0.4
        }
    }

    private func stack(_ edge: HorizontalEdge) -> some View {
        let beacons = hidden(past: edge)
        return VStack(alignment: edge == .leading ? .leading : .trailing, spacing: 14) {
            ForEach(beacons) { item in
                Beacon(item: item, edge: edge) { onPick(item.id) }
                    .transition(reduceMotion ? .opacity : .move(edge: edge == .leading ? .leading : .trailing).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.45, bounce: 0.3), value: beacons.map(\.id))
    }
}

private struct Beacon: View {
    let item: LaneBeaconItem
    let edge: HorizontalEdge
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    /// Goes up each time more mail lands in the lane, which plays the ripple and the nudge.
    @State private var pings = 0
    @State private var swelled = false
    @State private var hovering = false

    private var shouldBreathe: Bool {
        !reduceMotion && scenePhase == .active && !PowerState.shared.isLowPowerMode
    }

    private struct Ripple {
        var scale = 1.0
        var opacity = 0.0
    }

    /// Toward the middle of the board.
    private var inward: CGFloat { edge == .leading ? 1 : -1 }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if edge == .leading { chevron }
                GlowDot(color: item.color)
                Text(item.title)
                    .lineLimit(1)
                Text("\(item.unread)")
                    .fontWeight(.heavy)
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(item.unread)))
                    .animation(.snappy, value: item.unread)
                    .pops(onIncreaseOf: item.unread)
                if edge == .trailing { chevron }
            }
            .font(.system(.callout, design: .rounded, weight: .bold))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(item.color.opacity(0.55), lineWidth: 1) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .overlay { ripple }
        .background { halo }
        .offset(x: hovering && !reduceMotion ? 5 * inward : 0)
        .keyframeAnimator(initialValue: 0.0, trigger: pings) { pill, nudge in
            pill.offset(x: nudge)
        } keyframes: { _ in
            KeyframeTrack {
                CubicKeyframe(12 * inward, duration: 0.22)
                SpringKeyframe(0, duration: 0.6, spring: .bouncy)
            }
        }
        .padding(edge == .leading ? .leading : .trailing, 10)
        .animation(.spring(duration: 0.35, bounce: 0.4), value: hovering)
        .onHover { hovering = $0 }
        .onChange(of: item.unread) { old, new in
            if new > old, !reduceMotion { pings += 1 }
        }
        .onChange(of: shouldBreathe, initial: true) { _, active in
            if active {
                withAnimation(.easeInOut(duration: 4.2).repeatForever(autoreverses: true)) {
                    swelled = true
                }
            } else {
                withAnimation(.easeOut(duration: 0.25)) {
                    swelled = false
                }
            }
        }
        .help("\(item.unread) new in \(item.title). Click to scroll there.")
        .accessibilityLabel("\(item.title), \(item.unread) new, off screen")
    }

    private var chevron: some View {
        Image(systemName: edge == .leading ? "chevron.left" : "chevron.right")
            .font(.system(.caption2, weight: .heavy))
            .foregroundStyle(.secondary)
    }

    /// The lane's light leaking in past the edge, slowly breathing. Centred beyond the pill,
    /// toward the edge, so the window cuts it off like light through a door.
    private var halo: some View {
        EllipticalGradient(
            colors: [item.color.opacity(colorScheme == .dark ? 0.55 : 0.4), item.color.opacity(0)],
            center: .center,
            startRadiusFraction: 0,
            endRadiusFraction: 0.5
        )
        .frame(width: 260, height: 150)
        .offset(x: -70 * inward)
        .scaleEffect(swelled ? 1.06 : 0.94)
        .opacity(swelled ? 0.95 : 0.55)
        // In dark mode it's added to what's beneath, so it reads as light, not a film.
        .blendMode(colorScheme == .dark ? .plusLighter : .normal)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// A ring that spreads from the pill and fades, once per ping.
    private var ripple: some View {
        Capsule()
            .strokeBorder(item.color, lineWidth: 2)
            .keyframeAnimator(initialValue: Ripple(), trigger: pings) { ring, ripple in
                ring
                    .scaleEffect(x: ripple.scale, y: 1 + (ripple.scale - 1) * 2.4)
                    .opacity(ripple.opacity)
            } keyframes: { _ in
                KeyframeTrack(\.scale) {
                    MoveKeyframe(1)
                    CubicKeyframe(1.5, duration: 1)
                }
                KeyframeTrack(\.opacity) {
                    MoveKeyframe(0.9)
                    CubicKeyframe(0, duration: 1)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
