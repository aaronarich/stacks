import SwiftUI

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
