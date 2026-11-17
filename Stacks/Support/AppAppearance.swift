import SwiftUI

/// Light, dark, or whatever the system is set to. Chosen in Settings.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    static let key = "appAppearance"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

extension View {
    /// Applies the chosen appearance. On the Mac it's set on the app, so every window (board,
    /// popped-out emails, Settings) follows and "System" tracks the system again immediately.
    func appAppearance() -> some View { modifier(AppAppearanceModifier()) }
}

private struct AppAppearanceModifier: ViewModifier {
    @AppStorage(AppAppearance.key) private var appearance: AppAppearance = .system

    func body(content: Content) -> some View {
        #if os(macOS)
        content.onChange(of: appearance, initial: true) {
            NSApp.appearance = switch appearance {
            case .system: nil
            case .light: NSAppearance(named: .aqua)
            case .dark: NSAppearance(named: .darkAqua)
            }
        }
        #else
        content.preferredColorScheme(appearance.colorScheme)
        #endif
    }
}
