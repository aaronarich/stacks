#if os(macOS)
import Foundation
import Observation
import Sparkle

/// Owns Sparkle's updater controller on Mac and exposes reactive state for the menu bar and Settings.
@Observable
final class AppUpdater {
    private let controller: SPUStandardUpdaterController
    private var canCheckObservation: NSKeyValueObservation?

    private(set) var canCheckForUpdates = false
    var automaticallyChecksForUpdates: Bool {
        didSet {
            if controller.updater.automaticallyChecksForUpdates != automaticallyChecksForUpdates {
                controller.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
            }
        }
    }
    var automaticallyDownloadsUpdates: Bool {
        didSet {
            if controller.updater.automaticallyDownloadsUpdates != automaticallyDownloadsUpdates {
                controller.updater.automaticallyDownloadsUpdates = automaticallyDownloadsUpdates
            }
        }
    }

    init() {
        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        self.controller = controller
        self.automaticallyChecksForUpdates = controller.updater.automaticallyChecksForUpdates
        self.automaticallyDownloadsUpdates = controller.updater.automaticallyDownloadsUpdates

        // Sparkle updates `canCheckForUpdates` via KVO; mirror it into @Observable storage for SwiftUI.
        self.canCheckObservation = controller.updater.observe(
            \.canCheckForUpdates,
            options: [.initial, .new]
        ) { [weak self] updater, _ in
            let canCheck = updater.canCheckForUpdates
            Task { @MainActor [weak self] in
                self?.canCheckForUpdates = canCheck
            }
        }
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }
}
#endif
