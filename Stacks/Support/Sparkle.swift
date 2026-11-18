import SwiftUI

/// A handful of sparkles that fly out from the middle and fade. Stacks' one bit of showing off:
/// it plays on a card when the sorter files it. Purely decorative, so it's hidden from
/// accessibility and skipped entirely under Reduce Motion.
struct SparkleBurst: View {
    var color: Color = .yellow
    @State private var flown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Fixed directions and sizes look deliberate; random ones look like noise at this count.
    private static let sparks: [(angle: Double, distance: CGFloat, size: CGFloat, delay: Double)] = [
        (-150, 54, 13, 0.00), (-95, 40, 9, 0.06), (-40, 58, 15, 0.02),
        (15, 46, 10, 0.09), (70, 38, 8, 0.04), (140, 50, 12, 0.07),
    ]

    var body: some View {
        if !reduceMotion {
            ZStack {
                ForEach(Array(Self.sparks.enumerated()), id: \.offset) { index, spark in
                    let radians = spark.angle * .pi / 180
                    Image(systemName: "sparkle")
                        .font(.system(size: spark.size, weight: .bold))
                        .foregroundStyle(index.isMultiple(of: 2) ? color : .yellow)
                        .shadow(color: (index.isMultiple(of: 2) ? color : .yellow).opacity(0.8), radius: 4)
                        .offset(
                            x: flown ? cos(radians) * spark.distance : 0,
                            y: flown ? sin(radians) * spark.distance : 0
                        )
                        .scaleEffect(flown ? 1 : 0.2)
                        .rotationEffect(.degrees(flown ? 90 : 0))
                        .opacity(flown ? 0 : 1)
                        .animation(.easeOut(duration: 1.1).delay(spark.delay), value: flown)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear { flown = true }
        }
    }
}

extension View {
    /// Lifts a card slightly under the pointer (Mac and iPad trackpads).
    func liftsOnHover() -> some View { modifier(HoverLift()) }
}

private struct HoverLift: ViewModifier {
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .shadow(color: .black.opacity(hovering ? 0.16 : 0.05), radius: hovering ? 7 : 1.5, y: hovering ? 4 : 1)
            .offset(y: hovering && !reduceMotion ? -1.5 : 0)
            .animation(.smooth(duration: 0.28), value: hovering)
            .onHover { hovering = $0 }
    }
}
