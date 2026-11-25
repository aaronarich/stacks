import Foundation
import Observation

/// Live Low Power Mode and thermal state, observed so speculative background work and continuous
/// motion step back when battery or thermals are constrained.
@Observable
final class PowerState {
    static let shared = PowerState()

    private(set) var isLowPowerMode: Bool
    private(set) var thermalState: ProcessInfo.ThermalState

    var isThermallyConstrained: Bool {
        thermalState == .serious || thermalState == .critical
    }

    /// True when speculative background work (prefetching, automatic AI scanning) should defer.
    var shouldConservePower: Bool {
        isLowPowerMode || isThermallyConstrained
    }

    private init() {
        isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        thermalState = ProcessInfo.processInfo.thermalState

        NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            Task { @MainActor [weak self] in
                self?.isLowPowerMode = lowPower
            }
        }

        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let state = ProcessInfo.processInfo.thermalState
            Task { @MainActor [weak self] in
                self?.thermalState = state
            }
        }
    }
}
