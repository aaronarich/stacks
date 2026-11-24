import SwiftUI

/// "Lane Light", the board's look: everything takes its light from its lane's color rather than
/// from the system accent. Unread mail carries a glowing dot, a lane's color pools at the top
/// of its column, and mail that's filed travels to its lane as a point of light and blooms where
/// it lands. The older, color-agnostic pieces (halo, shimmer, travelling border) are in
/// `Glow.swift`. Everything here respects Reduce Motion.

/// A dot of a lane's color that gives off a little light. Marks unread mail and heads each lane.
struct GlowDot: View {
    let color: Color
    var size: CGFloat = 7

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .shadow(color: color.opacity(0.9), radius: size * 0.55)
    }
}

/// The lane's color pooled as light at the top of its column. It flares when mail lands.
struct LanePool: View {
    let color: Color
    /// Goes up each time mail lands in the lane.
    let landings: Int
    /// How long after `landings` changes the flare should start, so it meets the arriving card.
    let delay: Double

    private struct Flare {
        var strength = 0.0
        var stretch = 1.0
    }

    var body: some View {
        ZStack(alignment: .top) {
            pool(opacity: 0.3)
            pool(opacity: 0.7)
                .keyframeAnimator(initialValue: Flare(), trigger: landings) { light, flare in
                    light
                        .scaleEffect(x: 1, y: flare.stretch, anchor: .top)
                        .opacity(flare.strength)
                } keyframes: { _ in
                    KeyframeTrack(\.strength) {
                        LinearKeyframe(0, duration: max(delay, 0.01))
                        LinearKeyframe(1, duration: 0.12)
                        CubicKeyframe(0, duration: 1.4)
                    }
                    KeyframeTrack(\.stretch) {
                        LinearKeyframe(1, duration: max(delay, 0.01))
                        LinearKeyframe(2.2, duration: 0.12)
                        CubicKeyframe(1, duration: 1.4)
                    }
                }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Half an ellipse of light hanging from the top edge, as wide as the lane.
    private func pool(opacity: Double) -> some View {
        EllipticalGradient(
            colors: [color.opacity(opacity), color.opacity(0)],
            center: .top,
            startRadiusFraction: 0,
            endRadiusFraction: 0.5
        )
        .frame(height: 230)
    }
}

/// A point of light on its way from where a card was to the lane it was filed into.
struct Comet: Identifiable {
    let id = UUID()
    let from: CGPoint
    let to: CGPoint
    let color: Color
}

/// Draws a `Comet` and flies it along an arc, once. Positions are in the space it's placed in.
struct CometView: View {
    let comet: Comet
    static let duration = 0.6

    private struct Flight {
        /// 0 at the start of the trip, 1 at the end.
        var along = 0.0
        /// How far above the straight line it is: 0 on the line, 1 at the top of the arc.
        var lift = 0.0
        var opacity = 0.0
    }

    @State private var launched = false

    var body: some View {
        let from = comet.from
        let to = comet.to
        // Longer trips arc higher, within reason.
        let rise = min(90, max(36, abs(to.x - from.x) * 0.2))
        let heading: CGFloat = to.x >= from.x ? 1 : -1

        ZStack {
            // A tail trailing behind the head.
            Capsule()
                .fill(LinearGradient(colors: [comet.color.opacity(0), comet.color], startPoint: heading > 0 ? .leading : .trailing, endPoint: heading > 0 ? .trailing : .leading))
                .frame(width: 84, height: 4)
                .blur(radius: 1.5)
                .offset(x: -44 * heading)
            Circle()
                .fill(.white)
                .frame(width: 11, height: 11)
                .overlay { Circle().strokeBorder(comet.color, lineWidth: 2.5).padding(-2.5) }
                .shadow(color: comet.color, radius: 7)
                .shadow(color: comet.color, radius: 16)
        }
        .keyframeAnimator(initialValue: Flight(), trigger: launched) { light, flight in
            light
                .scaleEffect(0.6 + 0.55 * flight.lift)
                .opacity(flight.opacity)
                .position(
                    x: from.x + (to.x - from.x) * flight.along,
                    y: from.y + (to.y - from.y) * flight.along - rise * flight.lift
                )
        } keyframes: { _ in
            KeyframeTrack(\.along) {
                CubicKeyframe(1, duration: Self.duration)
            }
            KeyframeTrack(\.lift) {
                CubicKeyframe(1, duration: Self.duration / 2)
                CubicKeyframe(0, duration: Self.duration / 2)
            }
            KeyframeTrack(\.opacity) {
                LinearKeyframe(1, duration: Self.duration * 0.14)
                LinearKeyframe(1, duration: Self.duration * 0.72)
                LinearKeyframe(0, duration: Self.duration * 0.14)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { launched = true }
    }
}

/// Where the board's cards and lanes were last seen, so a card that's filed can send a comet
/// from the spot it left. A plain class on purpose: frames change on every scroll frame, and
/// nothing should redraw because of them.
final class BoardFlights {
    /// Card frames by thread ID, in the board's coordinate space. Kept after a card goes, since
    /// that's exactly when its last position is wanted.
    var cards: [String: CGRect] = [:]
    /// Lane frames by `Column.id`, in the same space.
    var lanes: [String: CGRect] = [:]
    /// Cards a drag just dropped. They were carried by hand, so they get no comet and land at once.
    var carried: Set<String> = []
}

extension View {
    /// A ring and halo of `color` around a card that just landed, fading after a moment.
    func arrivalBloom(_ color: Color, cornerRadius: CGFloat = 12, isActive: Bool) -> some View {
        modifier(ArrivalBloom(color: color, cornerRadius: cornerRadius, isActive: isActive))
    }

    /// A small bounce each time `value` goes up (a count that just grew).
    func pops(onIncreaseOf value: Int) -> some View { modifier(PopsOnIncrease(value: value)) }

    /// Fades and rises into focus after a delay that grows with `index`, so a list deals in from
    /// the top. Only rows made while `isActive` (the list has just appeared) do it; mail that
    /// turns up later uses its own transition.
    func dealsIn(index: Int, isActive: Bool) -> some View { modifier(DealsIn(index: index, isActive: isActive)) }
}

private struct ArrivalBloom: ViewModifier {
    let color: Color
    let cornerRadius: CGFloat
    let isActive: Bool

    func body(content: Content) -> some View {
        content
            .overlay {
                if isActive {
                    ZStack {
                        RoundedRectangle(cornerRadius: cornerRadius)
                            .strokeBorder(color, lineWidth: 3)
                            .blur(radius: 7)
                        RoundedRectangle(cornerRadius: cornerRadius)
                            .strokeBorder(color.opacity(0.85), lineWidth: 1.5)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .softGlow(color, cornerRadius: cornerRadius, radius: 16, opacity: isActive ? 0.6 : 0)
            // Quick to light, slow to fade.
            .animation(.easeOut(duration: isActive ? 0.3 : 1.6), value: isActive)
    }
}

private struct PopsOnIncrease: ViewModifier {
    let value: Int
    @State private var bumps = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .keyframeAnimator(initialValue: 1.0, trigger: bumps) { view, scale in
                view.scaleEffect(scale)
            } keyframes: { _ in
                KeyframeTrack {
                    SpringKeyframe(1.5, duration: 0.12)
                    SpringKeyframe(1.0, duration: 0.5, spring: .bouncy)
                }
            }
            .onChange(of: value) { old, new in
                if new > old, !reduceMotion { bumps += 1 }
            }
    }
}

private struct DealsIn: ViewModifier {
    let index: Int
    @State private var shown: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(index: Int, isActive: Bool) {
        self.index = index
        _shown = State(initialValue: !isActive)
    }

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .blur(radius: shown ? 0 : 4)
            .offset(y: shown ? 0 : 10)
            .onAppear {
                guard !shown else { return }
                // Past a screenful the delay stops growing, so a long list isn't kept waiting.
                let delay = Double(min(index, 14)) * 0.045
                withAnimation(reduceMotion ? nil : .spring(duration: 0.5, bounce: 0.1).delay(delay)) { shown = true }
            }
    }
}

/// A card as light: drawn in, out of focus and bright. What a card turns into as it leaves and
/// what it comes out of as it lands.
private struct AsLight: ViewModifier {
    let scale: Double
    let blur: Double
    let brightness: Double
    let opacity: Double

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale)
            .blur(radius: blur)
            .brightness(brightness)
            .opacity(opacity)
    }
}

extension AnyTransition {
    /// How a card comes and goes. Leaving, it draws in and dissolves into light; landing, it
    /// unfolds out of a point of light with a little spring. `delayed` holds the landing back
    /// until the comet from where it left has arrived.
    static func filed(delayed: Bool) -> AnyTransition {
        let solid = AsLight(scale: 1, blur: 0, brightness: 0, opacity: 1)
        return .asymmetric(
            insertion: .modifier(active: AsLight(scale: 0.3, blur: 10, brightness: 0.6, opacity: 0), identity: solid)
                .animation(.spring(duration: 0.55, bounce: 0.35).delay(delayed ? CometView.duration - 0.08 : 0)),
            removal: .modifier(active: AsLight(scale: 0.86, blur: 8, brightness: 0.5, opacity: 0), identity: solid)
                .animation(.easeIn(duration: 0.35))
        )
    }
}
