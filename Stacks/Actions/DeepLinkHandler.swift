import SwiftUI

/// Opens `stacks://thread/<inbox>/<thread>` links (from Reminders and Calendar).
/// On the Mac the email opens in its own window; on iOS the board selects it.
struct DeepLinkHandler: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(ActionsModel.self) private var actions
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    func body(content: Content) -> some View {
        content
            .onOpenURL { url in
                guard model.hasResendKey, let target = DeepLink.parse(url) else { return }
                let ref = ThreadRef(inboxID: target.inboxID, threadID: target.threadID)
                #if os(macOS)
                openWindow(value: ref)
                #else
                actions.requestThread(ref)
                #endif
            }
            // Deliver links to the existing board window instead of opening another one.
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
    }
}
