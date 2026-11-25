import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("refreshInterval") private var interval: RefreshInterval = .fifteenMinutes

    var body: some View {
        Group {
            if model.hasResendKey {
                BoardView()
            } else {
                OnboardingView()
            }
        }
        // Always refresh when the app comes to the foreground; otherwise poll at the chosen interval.
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                DiagnosticsLog.record(.info, category: "Lifecycle", "Scene became active")
                Task { await model.refresh() }
            case .background:
                DiagnosticsLog.record(.info, category: "Lifecycle", "Scene moved to background")
                #if os(iOS)
                QuickActionRouter.registerShortcuts()
                #endif
            default:
                break
            }
        }
        .appAppearance()
        .task(id: interval) { await poll() }
        .onReceive(NotificationCenter.default.publisher(for: CloudStore.didChange)) { _ in
            model.mergeFromCloud()
        }
    }

    private func poll() async {
        guard let duration = interval.duration else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            await model.refresh()
        }
    }
}
