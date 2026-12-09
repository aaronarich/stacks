import SwiftUI
#if os(macOS)
import AppKit
#endif

@main
struct StacksApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(StacksAppDelegate.self) private var appDelegate
    #else
    @NSApplicationDelegateAdaptor(StacksMacAppDelegate.self) private var macAppDelegate
    #endif
    #if os(macOS)
    @State private var updater = AppUpdater()
    #endif
    @State private var model = AppModel()
    @State private var actions = ActionsModel()
    @State private var archive = ArchiveModel()
    @AppStorage("readerTextScale") private var readerTextScale = 1.0

    init() {
        DiagnosticsLog.start()
        NetworkMonitor.shared.start()
        OTPNotifier.shared.configure()
        PushManager.shared.startIfEnabled()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                // DeepLinkHandler reads ActionsModel, so it must sit inside the environment injection.
                .modifier(DeepLinkHandler())
                .environment(model)
                .environment(actions)
                .environment(archive)
                #if os(macOS)
                .containerBackground(Color.canvasBackground, for: .window)
                .titlebarDoubleClickFillsWindow()
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1320, height: 840)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
            }
            ComposeCommands(model: model)
            UndoCommands(model: model)
            PaletteCommands()
            LaneCommands()
            CommandGroup(after: .toolbar) {
                Button("Bigger Email Text") { readerTextScale = TextScale.clamp(readerTextScale + TextScale.step) }
                    .keyboardShortcut("=")
                Button("Smaller Email Text") { readerTextScale = TextScale.clamp(readerTextScale - TextScale.step) }
                    .keyboardShortcut("-")
                Button("Actual Size") { readerTextScale = 1 }
                    .keyboardShortcut("0")
            }
            CommandMenu("Inbox") {
                Button("Refresh & Sort") {
                    Task {
                        await model.refreshAndSort()
                        await actions.syncReminders(force: true)
                    }
                }
                .keyboardShortcut("r")
                .disabled(model.isRefreshing)
                Button("Sort Inbox") { Task { await model.sortInbox() } }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(model.sortProgress != nil)
                Divider()
                if model.inboxes.count > 1 {
                    Toggle("All Inboxes", isOn: Binding(
                        get: { model.isUnified },
                        set: { if $0 { Task { await model.switchInbox(to: AppModel.allInboxesID) } } }
                    ))
                    .keyboardShortcut("0", modifiers: [.command, .option])
                }
                ForEach(Array(model.inboxes.prefix(9).enumerated()), id: \.element.id) { index, inbox in
                    Toggle(inbox.displayName, isOn: Binding(
                        get: { inbox.id == model.selectedInboxID },
                        set: { if $0 { Task { await model.switchInbox(to: inbox.id) } } }
                    ))
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
                }
            }
        }
        #else
        // A hardware keyboard's ⌘Z and ⇧⌘Z on iPad and iPhone.
        .commands { UndoCommands(model: model) }
        #endif

        #if os(macOS)
        WindowGroup("Email", for: ThreadRef.self) { $ref in
            if let ref {
                ThreadWindow(ref: ref)
                    .environment(model)
                    .environment(actions)
                    .containerBackground(Color.canvasBackground, for: .window)
            }
        }
        .defaultSize(width: 780, height: 860)
        .handlesExternalEvents(matching: [])

        WindowGroup("Original Headers", for: OriginalEmailRef.self) { $ref in
            if let ref {
                OriginalEmailWindow(ref: ref)
                    .environment(model)
                    .containerBackground(Color.canvasBackground, for: .window)
            }
        }
        .defaultSize(width: 820, height: 680)
        .handlesExternalEvents(matching: [])

        Settings {
            SettingsView()
                .environment(model)
                .environment(actions)
                .environment(archive)
                .environment(updater)
                .frame(width: 520)
        }
        #endif
    }
}

#if os(macOS)
private final class StacksMacAppDelegate: NSObject, NSApplicationDelegate {
    func application(
        _ application: NSApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        PushManager.shared.didRegister(deviceToken: deviceToken)
    }

    func application(
        _ application: NSApplication,
        didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        PushManager.shared.didFailToRegister(error: error)
    }

    func application(
        _ application: NSApplication,
        didReceiveRemoteNotification userInfo: [String: Any]
    ) {
        Task {
            _ = await PushManager.shared.handleRemoteNotification(userInfo: userInfo)
        }
    }
}

private struct ComposeCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Message") { model.openNewCompose() }
                .keyboardShortcut("n")
                .disabled(!model.hasResendKey || model.composeDefaultInboxID == nil)
        }
    }
}
#endif
