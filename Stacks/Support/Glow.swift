import SwiftUI

/// Stacks' soft light: halos, a highlight travelling a border, a shimmer, and a gentle breath. Everything
/// here is quiet on purpose (low opacity, heavy blur, slow) and continuous motion only runs
/// while something is happening. Reduce Motion gets the light without the movement.
enum Aurora {
    /// The colors of the travelling highlight, tail to head.
    static let colors: [Color] = [
        Color(red: 0.36, green: 0.62, blue: 1),
        Color(red: 0.62, green: 0.5, blue: 1),
        Color(red: 0.95, green: 0.55, blue: 0.85),
        Color(red: 0.4, green: 0.85, blue: 0.95),
    ]

    /// Clear for most of the way round, then a tail that builds through the colors to a bright
    /// head and drops off quickly.
    static let stops: [Gradient.Stop] = [
        .init(color: .clear, location: 0),
        .init(color: .clear, location: 0.5),
        .init(color: colors[0].opacity(0.35), location: 0.68),
        .init(color: colors[1].opacity(0.8), location: 0.84),
        .init(color: colors[2], location: 0.93),
        .init(color: .white.opacity(0.9), location: 0.965),
        .init(color: .clear, location: 1),
    ]
}

extension View {
    /// A blurred halo of `color` behind the view, spilling a little past its edges.
    /// Nothing is drawn at zero opacity, so idle cards cost nothing.
    func softGlow(_ color: Color, cornerRadius: CGFloat = 10, radius: CGFloat = 9, opacity: Double) -> some View {
        background {
            if opacity > 0 {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(color)
                    .blur(radius: radius)
                    .opacity(opacity)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
    }

    /// A highlight that travels slowly around the border, like light catching a rim: a short
    /// arc of color with long soft tails, the rest of the border left alone. Shown while
    /// `isActive` (a search running); fades in and out.
    func auroraBorder(_ shape: some InsettableShape, isActive: Bool) -> some View {
        modifier(AuroraBorder(shape: shape, isActive: isActive))
    }

    /// A band of light sweeping across text while work is in progress. The text dims a little
    /// so the sweep reads as brightness passing through it, in light and dark mode alike.
    func shimmers(_ isActive: Bool = true) -> some View {
        modifier(Shimmer(isActive: isActive))
    }

    /// A halo that slowly swells and settles, for something worth a quiet celebration.
    func breathingGlow(_ color: Color) -> some View {
        modifier(BreathingGlow(color: color))
    }
}

private struct AuroraBorder<S: InsettableShape>: ViewModifier {
    let shape: S
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private static var frameInterval: Double {
        #if os(iOS)
        1.0 / 30
        #else
        1.0 / 60
        #endif
    }

    func body(content: Content) -> some View {
        let paused = reduceMotion || scenePhase != .active || PowerState.shared.isLowPowerMode
        content
            .overlay {
                if isActive {
                    TimelineView(.animation(minimumInterval: Self.frameInterval, paused: paused)) { timeline in
                        let time = paused ? 0 : timeline.date.timeIntervalSinceReferenceDate
                        let gradient = AngularGradient(stops: Aurora.stops, center: .center, angle: .degrees(time * 110))
                        ZStack {
                            shape.strokeBorder(gradient, lineWidth: 5).blur(radius: 6).opacity(0.7)
                            shape.strokeBorder(gradient, lineWidth: 1.25)
                        }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.5), value: isActive)
    }
}

private struct Shimmer: ViewModifier {
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private static var frameInterval: Double {
        #if os(iOS)
        1.0 / 30
        #else
        1.0 / 60
        #endif
    }

    func body(content: Content) -> some View {
        if isActive, !reduceMotion, scenePhase == .active, !PowerState.shared.isLowPowerMode {
            content
                .opacity(0.5)
                .overlay {
                    TimelineView(.animation(minimumInterval: Self.frameInterval)) { timeline in
                        // One pass every 2.4 seconds, with a rest between passes.
                        let cycle = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.4) / 1.7
                        let phase = min(1, cycle)
                        let eased = phase * phase * (3 - 2 * phase)
                        GeometryReader { proxy in
                            let band = max(40, proxy.size.width * 0.6)
                            LinearGradient(colors: [.clear, .primary, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: band)
                                .offset(x: -band + eased * (proxy.size.width + band))
                        }
                    }
                    .mask { content }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
        } else {
            content
        }
    }
}

private struct BreathingGlow: ViewModifier {
    let color: Color
    @State private var swelled = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var shouldBreathe: Bool {
        !reduceMotion && scenePhase == .active && !PowerState.shared.isLowPowerMode
    }

    func body(content: Content) -> some View {
        // Animate scale and opacity on a fixed-radius blurred copy instead of animating
        // `.shadow(radius:)`, which forces Core Animation to re-blur every frame.
        content
            .background {
                content
                    .foregroundStyle(color)
                    .blur(radius: 10)
                    .scaleEffect(swelled ? 1.16 : 0.92)
                    .opacity(swelled ? 0.62 : 0.26)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .onChange(of: shouldBreathe, initial: true) { _, active in
                if active {
                    withAnimation(.easeInOut(duration: 2.6).repeatForever(autoreverses: true)) {
                        swelled = true
                    }
                } else {
                    withAnimation(.easeOut(duration: 0.25)) {
                        swelled = false
                    }
                }
            }
    }
}
