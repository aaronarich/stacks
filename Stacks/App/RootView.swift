import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#endif

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(ActionsModel.self) private var actions
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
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
                model.syncFromCloud()
                actions.mergeFromCloud()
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
        .onReceive(NotificationCenter.default.publisher(for: NetworkMonitor.didBecomeReachable)) { _ in
            Task { await model.handleNetworkRestored() }
        }
        #if os(macOS)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            model.handleSystemSleep()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            model.handleSystemWake()
        }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: CloudStore.didChange)) { notification in
            CloudStore.handleExternalChange(notification)
            model.mergeFromCloud()
            actions.mergeFromCloud()
        }
        .onReceive(NotificationCenter.default.publisher(for: PushManager.didReceiveMailPush)) { _ in
            Task { await model.refresh() }
        }
        .onAppear {
            if let pending = OTPNotifier.shared.consumePendingThreadTap() {
                openThreadFromNotification(pending)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: OTPNotifier.didTapThreadNotification)) { notification in
            if let pending = OTPNotifier.shared.consumePendingThreadTap() {
                openThreadFromNotification(pending)
            } else if let inboxID = notification.userInfo?["inboxID"] as? String,
                      let threadID = notification.userInfo?["threadID"] as? String {
                openThreadFromNotification(ThreadRef(inboxID: inboxID, threadID: threadID))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: OTPNotifier.didTriggerMailAction)) { notification in
            guard let inboxID = notification.userInfo?["inboxID"] as? String,
                  let threadID = notification.userInfo?["threadID"] as? String,
                  let action = notification.userInfo?["action"] as? String else { return }
            Task { await model.handleNotificationAction(inboxID: inboxID, threadID: threadID, action: action) }
        }
    }

    private func openThreadFromNotification(_ ref: ThreadRef) {
        #if os(macOS)
        openWindow(value: ref)
        #else
        actions.requestThread(ref)
        #endif
        Task { await model.refresh() }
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
