import Foundation
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(ActionsModel.self) private var actions
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("refreshInterval") private var interval: RefreshInterval = .fifteenMinutes
    @State private var wasInBackground = false
    @State private var backgroundedAt: Date?

    private struct PollSchedule: Equatable {
        let interval: RefreshInterval
        let isActive: Bool
    }

    var body: some View {
        Group {
            if model.hasResendKey {
                BoardView()
            } else {
                OnboardingView()
            }
        }
        // Refresh when returning from the background (or after a longer focus lapse) without
        // firing redundant passes on brief `.inactive` flickers (Control Center, Face ID) or launch.
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                DiagnosticsLog.record(.info, category: "Lifecycle", "Scene became active")
                if wasInBackground {
                    let away = backgroundedAt.map { Date.now.timeIntervalSince($0) } ?? .infinity
                    wasInBackground = false
                    backgroundedAt = nil
                    if away >= 5 {
                        Task { await model.refreshIfStale(minimumAge: 10) }
                    }
                } else {
                    Task { await model.refreshIfStale(minimumAge: 60) }
                }
            case .background:
                wasInBackground = true
                backgroundedAt = .now
                DiagnosticsLog.record(.info, category: "Lifecycle", "Scene moved to background")
                model.pauseBackgroundWork()
                actions.pauseBackgroundWork()
                #if os(iOS)
                EmailWebView.releaseWarmView()
                #endif
            default:
                break
            }
        }
        .appAppearance()
        .task(id: PollSchedule(interval: interval, isActive: scenePhase == .active)) { await poll() }
        .onReceive(NotificationCenter.default.publisher(for: CloudStore.didChange)) { _ in
            model.mergeFromCloud()
        }
    }

    private func poll() async {
        guard scenePhase == .active, let duration = interval.duration else { return }
        let intervalSeconds = Double(interval.rawValue * 60)
        while !Task.isCancelled {
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, scenePhase == .active else { return }
            await model.refreshIfStale(minimumAge: intervalSeconds * 0.8)
        }
    }
}
