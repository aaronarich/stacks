import SwiftUI

/// Marked `nonisolated` because UIKit, AppKit, and SwiftUI's render graph resolve dynamic color
/// providers off the main thread; under Swift 6 default `MainActor` isolation, an implicitly
/// main-actor-isolated provider closure crashes with `_dispatch_assert_queue_fail`.
nonisolated extension Color {
    /// Parses `#RRGGBB` (Resend's label color format).
    init(hex: String) {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let value = UInt32(digits, radix: 16) ?? 0x8D8D8D
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    /// A color with its own step for dark mode (chart series are picked for each surface).
    init(light: String, dark: String) {
        #if os(macOS)
        self.init(nsColor: NSColor(name: nil) { appearance in
            NSColor(Color(hex: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light))
        })
        #else
        self.init(uiColor: UIColor { traits in
            UIColor(Color(hex: traits.userInterfaceStyle == .dark ? dark : light))
        })
        #endif
    }

    /// Deep window/canvas backdrop: obsidian in dark mode so Lane Light glows read cleanly,
    /// native window backdrop in light mode.
    static let canvasBackground: Color = {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(Color(hex: "#0D0D0F"))
                : .windowBackgroundColor
        })
        #else
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(Color(hex: "#0A0A0C"))
                : .systemGroupedBackground
        })
        #endif
    }()

    /// Slightly lifted surface for the floating reader drawer and message windows.
    static let readerSurface: Color = {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(Color(hex: "#101013"))
                : .windowBackgroundColor
        })
        #else
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(Color(hex: "#0D0D10"))
                : .systemBackground
        })
        #endif
    }()

    static let cardBackground: Color = {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(Color(hex: "#1C1C20"))
                : .controlBackgroundColor
        })
        #else
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(Color(hex: "#1A1A1E"))
                : .secondarySystemGroupedBackground
        })
        #endif
    }()

    static let columnBackground: Color = {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(Color(hex: "#131316"))
                : .underPageBackgroundColor
        })
        #else
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(Color(hex: "#121215"))
                : .systemGroupedBackground
        })
        #endif
    }()
}

nonisolated enum LanePalette {
    static let colors = [
        "#E5484D", "#F76B15", "#FFC53D", "#46A758", "#12A594",
        "#0090FF", "#3E63DD", "#8E4EC6", "#D6409F", "#8D8D8D",
    ]
}

nonisolated extension Date {
    /// "3:42 PM" today, "Mon" this week, "Nov 2" otherwise.
    var mailboxStyle: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(self) {
            return formatted(date: .omitted, time: .shortened)
        }
        if let days = calendar.dateComponents([.day], from: self, to: .now).day, days < 7 {
            return formatted(.dateTime.weekday(.abbreviated))
        }
        return formatted(.dateTime.month(.abbreviated).day())
    }
}
