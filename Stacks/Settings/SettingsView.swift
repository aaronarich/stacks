import SwiftUI
import UserNotifications

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(ArchiveModel.self) private var archive
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @Environment(AppUpdater.self) private var updater
    #endif
    @AppStorage(ArchiveModel.appleIDKey) private var archiveAppleID = ""
    @AppStorage(ArchiveModel.includeAttachmentsKey) private var archiveAttachments = true
    @State private var appPassword = ""
    @State private var hasAppPassword = FeatureFlags.icloudArchive && Keychain.read(.icloudAppPassword) != nil
    @State private var confirmingArchiveDelete = false
    @AppStorage("refreshInterval") private var interval: RefreshInterval = .fifteenMinutes
    @AppStorage("boardTextScale") private var boardTextScale = 1.0
    @AppStorage("readerTextScale") private var readerTextScale = 1.0
    @AppStorage("smartDarkEmails") private var smartDarkEmails = true
    @AppStorage(AppModel.autoSortKey) private var autoSort = true
    @AppStorage(AppModel.alwaysOpenToNewKey) private var alwaysOpenToNew = false
    @AppStorage("aiSpamFilter") private var aiSpamFilter = true
    @AppStorage(ThreadSummarizer.styleKey) private var summaryStyle: SummaryStyle = .adaptive
    @AppStorage(AppAppearance.key) private var appearance: AppAppearance = .system
    @AppStorage("autoLoadImages") private var autoLoadImages = true
    @AppStorage(OTPNotifier.enabledKey) private var otpNotifications = false
    @AppStorage(PushManager.enabledKey) private var pushNotifications = false
    @AppStorage(AppModel.backgroundAITriageKey) private var backgroundAITriage = true
    @AppStorage(PushManager.relayURLKey) private var pushRelayURL = ""
    @State private var showAdvancedPush = false
    @State private var showSenderRules = false
    @State private var vipSenderInput = ""
    @State private var mutedSenderInput = ""
    @State private var senderRuleError: String?
    @State private var notificationDenied = false
    @State private var proxyMode = PrivacyProxy.mode
    @AppStorage(PrivacyProxy.nativeURLKey) private var nativeProxyURL = ""
    @AppStorage(PrivacyProxy.nativeUsernameKey) private var nativeProxyUsername = ""
    @State private var nativeProxyPassword = ""
    @State private var hasNativeProxyPassword = Keychain.read(.nativeProxyPassword) != nil
    @AppStorage(PrivacyProxy.urlKey) private var proxyURL = ""
    @State private var accessSession = PrivacyProxy.currentAccessSession
    @State private var isSigningInProxy = false
    @State private var isTestingProxy = false
    @State private var proxyStatus: String?

    @State private var resendKey = ""
    @State private var anthropicKey = ""
    @State private var hasAnthropicKey = Keychain.read(.anthropicAPIKey) != nil
    @State private var isSavingResend = false
    @AppStorage(DiagnosticsLog.enabledKey) private var diagnosticLogging = false
    @State private var logSummary = DiagnosticsLog.summary()
    @State private var cloudSyncStatus: String?
    @State private var confirmingLogOut = false
    @State private var isLoggingOut = false

    var body: some View {
        Form {
            Section {
                if model.inboxes.count > 1 {
                    Picker("Inbox", selection: Binding(
                        get: { model.selectedInboxID ?? "" },
                        set: { id in
                            Task { await model.switchInbox(to: id) }
                        }
                    )) {
                        Text("All Inboxes").tag(AppModel.allInboxesID)
                        Divider()
                        ForEach(model.inboxes) { inbox in
                            Text(inbox.displayName).tag(inbox.id)
                        }
                    }

                    Picker("Open Stacks to", selection: Binding(
                        get: { model.defaultInboxID ?? "" },
                        set: { model.defaultInboxID = $0.isEmpty ? nil : $0 }
                    )) {
                        Text("Last used inbox").tag("")
                        Text("All Inboxes").tag(AppModel.allInboxesID)
                        Divider()
                        ForEach(model.inboxes) { inbox in
                            Text(inbox.displayName).tag(inbox.id)
                        }
                    }
                } else if let inbox = model.selectedInbox {
                    LabeledContent("Inbox", value: inbox.emailAddress)
                }

                SecureField(model.hasResendKey ? "Replace API key" : "API key (re_…)", text: $resendKey)
                HStack {
                    Button("Save key") {
                        isSavingResend = true
                        Task {
                            if await model.connect(resendAPIKey: resendKey) { resendKey = "" }
                            isSavingResend = false
                        }
                    }
                    .disabled(resendKey.isEmpty || isSavingResend)
                    if model.hasResendKey {
                        Button("Disconnect", role: .destructive) { model.disconnect() }
                    }
                }
            } header: {
                Text("Resend")
            } footer: {
                Text("Needs a Full access key. Stored in your Keychain.")
            }

            Section {
                SecureField(hasAnthropicKey ? "Saved. Enter a new key to replace it" : "API key (sk-ant-…)", text: $anthropicKey)
                HStack {
                    Button("Save key") {
                        Keychain.save(anthropicKey.trimmingCharacters(in: .whitespacesAndNewlines), for: .anthropicAPIKey)
                        anthropicKey = ""
                        hasAnthropicKey = true
                    }
                    .disabled(anthropicKey.isEmpty)
                    if hasAnthropicKey {
                        Button("Remove", role: .destructive) {
                            Keychain.delete(.anthropicAPIKey)
                            hasAnthropicKey = false
                        }
                    }
                }
            } header: {
                Text("Claude")
            } footer: {
                Text("Only used when the on-device model can't decide where a message belongs.")
            }

            Section {
                Toggle("Sort new mail automatically", isOn: $autoSort)
                Toggle("Catch spam while sorting", isOn: $aiSpamFilter)
            } header: {
                Text("Sorting")
            } footer: {
                Text("New mail is sorted as it arrives. Senders you've filed before go straight to the same lane; everything else is read by the on-device model. Mail already in Inbox is only sorted when you choose Sort Inbox.\n\nWith spam catching on, the sorter also moves obvious junk to Spam, along with anything from a sender you've marked as spam. Mail it only suspects stays in Inbox with a “Spam?” mark. Choosing Not Spam on a message stops its sender being treated as spam again.")
            }

            Section {
                Picker("Summary style", selection: $summaryStyle) {
                    ForEach(SummaryStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                Text(summaryStyle.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Summaries")
            } footer: {
                Text("Email summaries only run on demand when you choose Summarize in an email (⇧⌘U on Mac). Uses Apple Intelligence on-device first, falling back to Claude for long threads.")
            }

            Section {
                Toggle("Always open to New", isOn: $alwaysOpenToNew)
            } header: {
                Text("Startup")
            } footer: {
                Text("Open straight to the New view of unread mail each time you launch or return to Stacks.")
            }

            Section {
                Toggle("Show images in emails", isOn: $autoLoadImages)
                Picker("Privacy proxy", selection: $proxyMode) {
                    ForEach(PrivacyProxy.Mode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .onChange(of: proxyMode) { _, newMode in
                    UserDefaults.standard.set(newMode.rawValue, forKey: PrivacyProxy.modeKey)
                    proxyStatus = nil
                }

                switch proxyMode {
                case .off:
                    EmptyView()
                case .native:
                    TextField("Proxy address", text: $nativeProxyURL, prompt: Text(verbatim: "socks5://127.0.0.1:1080"))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                    TextField("Username (optional)", text: $nativeProxyUsername)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                    SecureField(hasNativeProxyPassword ? "Password saved. Enter a new one to replace it" : "Password (optional)", text: $nativeProxyPassword)
                    HStack {
                        Button("Save password") {
                            Keychain.save(nativeProxyPassword.trimmingCharacters(in: .whitespacesAndNewlines), for: .nativeProxyPassword)
                            nativeProxyPassword = ""
                            hasNativeProxyPassword = true
                            proxyStatus = nil
                        }
                        .disabled(nativeProxyPassword.isEmpty)
                        Button("Test") {
                            proxyStatus = "Testing…"
                            let password = nativeProxyPassword.isEmpty ? Keychain.read(.nativeProxyPassword) : nativeProxyPassword
                            Task {
                                proxyStatus = await PrivacyProxy.testNative(
                                    urlText: nativeProxyURL,
                                    username: nativeProxyUsername,
                                    password: password
                                )
                            }
                        }
                        .disabled(nativeProxyURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if hasNativeProxyPassword {
                            Button("Remove", role: .destructive) {
                                Keychain.delete(.nativeProxyPassword)
                                hasNativeProxyPassword = false
                                proxyStatus = nil
                            }
                        }
                        if let proxyStatus {
                            Text(proxyStatus).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                case .worker:
                    TextField("Proxy address", text: $proxyURL, prompt: Text(verbatim: "https://stacks-proxy.aarich.dev"))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                    if let session = accessSession {
                        HStack(spacing: 6) {
                            Image(systemName: session.isExpired ? "exclamationmark.triangle.fill" : "checkmark.shield.fill")
                                .foregroundStyle(session.isExpired ? .orange : .green)
                            Text(accessSessionSummary(session))
                                .font(.caption)
                                .foregroundStyle(session.isExpired ? .orange : .secondary)
                        }
                    }
                    #if os(iOS)
                    Button(signInButtonTitle) {
                        signInCloudflareProxy()
                    }
                    .disabled(PrivacyProxy.normalized(proxyURL) == nil || isSigningInProxy)

                    if accessSession != nil {
                        Button {
                            testCloudflareProxy()
                        } label: {
                            HStack {
                                Text("Test Connection")
                                Spacer()
                                if isTestingProxy {
                                    ProgressView().controlSize(.small)
                                }
                            }
                        }
                        .disabled(PrivacyProxy.normalized(proxyURL) == nil || isSigningInProxy || isTestingProxy)

                        Button("Sign Out", role: .destructive) {
                            PrivacyProxy.signOutAccess()
                            accessSession = nil
                            proxyStatus = nil
                        }
                        .disabled(isSigningInProxy || isTestingProxy)
                    }
                    #else
                    HStack {
                        Button(signInButtonTitle) {
                            signInCloudflareProxy()
                        }
                        .disabled(PrivacyProxy.normalized(proxyURL) == nil || isSigningInProxy)

                        if accessSession != nil {
                            Button("Test") {
                                testCloudflareProxy()
                            }
                            .disabled(PrivacyProxy.normalized(proxyURL) == nil || isSigningInProxy || isTestingProxy)

                            Spacer()

                            Button("Sign Out", role: .destructive) {
                                PrivacyProxy.signOutAccess()
                                accessSession = nil
                                proxyStatus = nil
                            }
                            .disabled(isSigningInProxy || isTestingProxy)
                        }
                    }
                    #endif
                    if let proxyStatus {
                        HStack(spacing: 6) {
                            if proxyStatus.hasPrefix("Connected") {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            }
                            Text(proxyStatus)
                                .font(.caption)
                                .foregroundStyle(proxyStatus.hasPrefix("Connected") ? .primary : .secondary)
                        }
                    }
                }
            } header: {
                Text("Privacy")
            } footer: {
                Text("Stacks works with no proxy: it downloads images itself with no cookies, skips tracking pixels, and strips common tracking parameters from links you click. To hide your IP address from senders too, route image downloads through an HTTP, HTTPS, or SOCKS5 proxy, or sign in to a self-hosted Cloudflare Worker protected by Cloudflare Access (which also unwraps click-tracking redirects).")
            }
            .onAppear { accessSession = PrivacyProxy.currentAccessSession }

            if FeatureFlags.icloudArchive {
                Section {
                    TextField("iCloud Mail address", text: $archiveAppleID, prompt: Text(verbatim: "you@icloud.com"))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        #endif
                    SecureField(hasAppPassword ? "Password saved. Enter a new one to replace it" : "App-specific password", text: $appPassword)
                    HStack {
                        Button("Save password") {
                            Keychain.save(appPassword.trimmingCharacters(in: .whitespacesAndNewlines), for: .icloudAppPassword)
                            appPassword = ""
                            hasAppPassword = true
                        }
                        .disabled(appPassword.isEmpty)
                        if hasAppPassword {
                            Button("Remove", role: .destructive) {
                                Keychain.delete(.icloudAppPassword)
                                hasAppPassword = false
                            }
                        }
                    }
                    Toggle("Include attachments", isOn: $archiveAttachments)

                    HStack {
                        if archive.isImporting {
                            Button("Stop") { archive.stopImport() }
                        } else {
                            Button("Import Mail") { archive.startImport() }
                                .disabled(archiveAppleID.isEmpty || !hasAppPassword)
                            // Forgets how far each folder got. Without it, a run that wrongly thought a
                            // folder was done could only be undone by deleting an archive that's empty.
                            Button("Import Everything Again") {
                                archive.resetCheckpoints()
                                archive.startImport()
                            }
                            .disabled(archiveAppleID.isEmpty || !hasAppPassword)
                            .fixedSize()
                        }
                        if let count = archive.messageCount, count > 0 {
                            Spacer()
                            Button("Delete Archive…", role: .destructive) { confirmingArchiveDelete = true }
                                .disabled(archive.isImporting)
                        }
                    }
                    .confirmationDialog("Delete the mail archive from this device?", isPresented: $confirmingArchiveDelete) {
                        Button("Delete Archive", role: .destructive) {
                            Task { await archive.deleteArchive() }
                        }
                    } message: {
                        Text("Your iCloud mailbox isn't affected. You can import it again later.")
                    }
                    // On its own line: beside the buttons it squeezed their titles into "Import Everythi…".
                    if let count = archive.messageCount, count > 0 {
                        Text("\(count.formatted()) messages · \(archive.sizeOnDisk.formatted(.byteCount(style: .file))) on this device")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    switch archive.importState {
                    case .idle:
                        EmptyView()
                    case .running(let progress):
                        VStack(alignment: .leading, spacing: 4) {
                            if progress.total > 0 {
                                ProgressView(value: Double(progress.done), total: Double(progress.total))
                                Text("\(progress.done) of \(progress.total) · \(progress.mailbox)")
                            } else {
                                Text("Counting messages… \(progress.mailbox)")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    case .finished(let summary):
                        Text(summary).font(.caption).foregroundStyle(.secondary)
                    case .failed(let message):
                        Text(message).font(.caption).foregroundStyle(.red)
                    }
                } header: {
                    Text("iCloud Mail Archive")
                } footer: {
                    Text("Copies your iCloud mail onto this device so ⌘K can search it and Stacks can open it. The copy stays on this device; your iCloud mailbox is only read, never changed. Create the password at account.apple.com → Sign-In and Security → App-Specific Passwords. A large mailbox takes a while; keep Stacks open, and if it stops, Import Mail carries on where it left off.")
                }
                .task { await archive.refreshCount() }
            }

            Section {
                Picker("Appearance", selection: $appearance) {
                    ForEach(AppAppearance.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                LabeledContent("Board text") {
                    TextScaleSlider(value: $boardTextScale)
                }
                LabeledContent("Email text") {
                    TextScaleSlider(value: $readerTextScale)
                }
                Toggle("Smart dark mode for emails", isOn: $smartDarkEmails)
            } header: {
                Text("Appearance")
            } footer: {
                Text("Email text also responds to ⌘= / ⌘− / ⌘0. Smart dark mode recolors light-only emails when your Mac is in Dark Mode; use the sun button on a message to see its original colors.")
            }

            Section {
                Picker("Check for new mail", selection: $interval) {
                    ForEach(RefreshInterval.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
            } header: {
                Text("Refresh")
            } footer: {
                Text("Stacks always checks when you open it. Longer intervals save battery.")
            }

            Section {
                Toggle(isOn: Binding(
                    get: { pushNotifications },
                    set: { enabled in
                        Task {
                            if enabled {
                                let ok = await model.enablePushNotifications()
                                pushNotifications = ok
                                let status = await OTPNotifier.shared.authorizationStatus()
                                notificationDenied = (status == .denied)
                            } else {
                                pushNotifications = false
                                await model.disablePushNotifications()
                            }
                        }
                    }
                )) {
                    HStack(spacing: 8) {
                        Text("Push notifications for new mail")
                        if PushManager.shared.isBusy {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(!model.hasResendKey || PushManager.shared.isBusy)

                if let status = PushManager.shared.statusMessage {
                    HStack(spacing: 6) {
                        if PushManager.shared.isRegistered && !PushManager.shared.isBusy {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let error = PushManager.shared.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Toggle("Verification code notifications", isOn: Binding(
                    get: { otpNotifications },
                    set: { enabled in
                        if enabled {
                            Task {
                                let granted = await OTPNotifier.shared.requestAuthorization()
                                otpNotifications = granted
                                notificationDenied = !granted
                            }
                        } else {
                            otpNotifications = false
                            notificationDenied = false
                        }
                    }
                ))
                if notificationDenied {
                    Text("Notifications are turned off for Stacks in System Settings.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                if model.hasResendKey {
                    Toggle(isOn: Binding(
                        get: { model.notifiesInbox },
                        set: { model.setNotifiesInbox($0) }
                    )) {
                        Label("Inbox (unsorted mail)", systemImage: "tray")
                    }

                    ForEach(model.lanes) { lane in
                        Toggle(isOn: Binding(
                            get: { model.notifies(forLane: lane.id) },
                            set: { model.setNotifies($0, forLane: lane.id) }
                        )) {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(Color(hex: lane.colorHex))
                                    .frame(width: 9, height: 9)
                                Text(lane.name)
                            }
                        }
                    }

                    if pushNotifications && !model.hasAnyStackNotificationEnabled {
                        Text("No stacks or VIP senders selected — only verification codes will notify until you enable one above.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    DisclosureGroup(isExpanded: $showSenderRules) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("VIP senders (always notify)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                TextField("alice@example.com or @domain.com", text: $vipSenderInput)
                                    .autocorrectionDisabled()
                                    #if os(iOS)
                                    .textInputAutocapitalization(.never)
                                    .keyboardType(.emailAddress)
                                    #endif
                                    .onSubmit { addVIPSender() }
                                Button("Add") { addVIPSender() }
                                    .disabled(vipSenderInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                            ForEach(model.vipSenders, id: \.self) { rule in
                                HStack {
                                    Image(systemName: "star.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.yellow)
                                    Text(rule)
                                        .font(.subheadline)
                                    Spacer()
                                    Button(role: .destructive) {
                                        model.removeVIPSender(rule)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            Divider()

                            Text("Muted senders (never notify)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                TextField("alerts@example.com or @domain.com", text: $mutedSenderInput)
                                    .autocorrectionDisabled()
                                    #if os(iOS)
                                    .textInputAutocapitalization(.never)
                                    .keyboardType(.emailAddress)
                                    #endif
                                    .onSubmit { addMutedSender() }
                                Button("Add") { addMutedSender() }
                                    .disabled(mutedSenderInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                            ForEach(model.mutedSenders, id: \.self) { rule in
                                HStack {
                                    Image(systemName: "bell.slash.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Text(rule)
                                        .font(.subheadline)
                                    Spacer()
                                    Button(role: .destructive) {
                                        model.removeMutedSender(rule)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            if let senderRuleError {
                                Text(senderRuleError)
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(.vertical, 4)
                    } label: {
                        HStack {
                            Text("VIP & muted senders")
                            let total = model.vipSenders.count + model.mutedSenders.count
                            if total > 0 {
                                Spacer()
                                Text("\(total)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Toggle("Sort unknown senders in background", isOn: $backgroundAITriage)
                    Text("Uses AI to classify first-time senders when a silent push arrives. Automatically pauses in Low Power Mode to protect battery.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                DisclosureGroup("Push relay (advanced)", isExpanded: $showAdvancedPush) {
                    TextField("Relay address", text: $pushRelayURL, prompt: Text(verbatim: PushManager.defaultRelayURL))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .disabled(pushNotifications || PushManager.shared.isBusy)
                }
            } header: {
                Text("Notifications")
            } footer: {
                Text("Incoming mail wakes Stacks silently in the background to fetch and sort the message on-device—your Resend API key and email content never leave your device. Notifications only appear for verification codes and the stacks you enable above.")
            }
            .task {
                let status = await OTPNotifier.shared.authorizationStatus()
                notificationDenied = (status == .denied)
                if status == .denied { otpNotifications = false }
            }

            Section {
                HStack(spacing: 8) {
                    Image(systemName: CloudStore.isAvailable ? "checkmark.icloud.fill" : "icloud.slash")
                        .foregroundStyle(CloudStore.isAvailable ? .green : .secondary)
                    Text(CloudStore.isAvailable ? "iCloud Sync active" : "Sign in to iCloud in System Settings to sync")
                        .foregroundStyle(CloudStore.isAvailable ? .primary : .secondary)
                }
                if CloudStore.isAvailable {
                    LabeledContent("Note attachments") {
                        Text(NoteFiles.isUsingCloud ? "iCloud Drive" : "This device only")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("Sync Now") {
                            model.syncFromCloud()
                            cloudSyncStatus = "Synced at \(Date.now.formatted(date: .omitted, time: .shortened))"
                        }
                        if let cloudSyncStatus {
                            Spacer()
                            Text(cloudSyncStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("iCloud Sync")
            } footer: {
                Text("Syncs your lane settings, sorting memory, notes, merged threads, note attachments, and saved API keys across your Mac and iPhone.")
            }

            #if os(macOS)
            Section {
                Toggle("Check for updates automatically", isOn: Binding(
                    get: { updater.automaticallyChecksForUpdates },
                    set: { updater.automaticallyChecksForUpdates = $0 }
                ))
                Toggle("Download updates automatically", isOn: Binding(
                    get: { updater.automaticallyDownloadsUpdates },
                    set: { updater.automaticallyDownloadsUpdates = $0 }
                ))
                .disabled(!updater.automaticallyChecksForUpdates)
                HStack {
                    Button("Check for Updates…") { updater.checkForUpdates() }
                        .disabled(!updater.canCheckForUpdates)
                    Spacer()
                    Text(appVersionText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Updates")
            } footer: {
                Text("Downloads signed updates from GitHub Releases and installs them when you relaunch.")
            }
            #endif

            Section {
                Toggle("Diagnostic logging", isOn: Binding(
                    get: { diagnosticLogging },
                    set: { enabled in
                        diagnosticLogging = enabled
                        DiagnosticsLog.setEnabled(enabled)
                        logSummary = DiagnosticsLog.summary()
                    }
                ))
                if diagnosticLogging || logSummary.totalBytes > 0 {
                    LabeledContent("Recorded logs") {
                        Text(diagnosticsSummaryText)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    #if os(iOS)
                    ShareLink(
                        item: DiagnosticsReport(),
                        preview: SharePreview("Stacks Diagnostics")
                    ) {
                        Label("Export Logs", systemImage: "square.and.arrow.up")
                    }
                    Button("Clear Logs", role: .destructive) {
                        DiagnosticsLog.clear()
                        logSummary = DiagnosticsLog.summary()
                    }
                    .disabled(logSummary.totalBytes == 0)
                    #else
                    HStack {
                        ShareLink(
                            item: DiagnosticsReport(),
                            preview: SharePreview("Stacks Diagnostics")
                        ) {
                            Label("Export Logs", systemImage: "square.and.arrow.up")
                        }
                        Spacer()
                        Button("Clear Logs", role: .destructive) {
                            DiagnosticsLog.clear()
                            logSummary = DiagnosticsLog.summary()
                        }
                        .disabled(logSummary.totalBytes == 0)
                    }
                    #endif
                }
            } header: {
                Text("Diagnostics")
            } footer: {
                Text("Off by default. Turn on when troubleshooting an issue to record recent errors, app events, and crash reports on this device. Nothing is sent automatically.")
            }
            .onAppear { logSummary = DiagnosticsLog.summary() }

            if model.hasResendKey {
                Section {
                    Button(role: .destructive) {
                        confirmingLogOut = true
                    } label: {
                        HStack {
                            Text(isLoggingOut ? "Logging out…" : "Log Out")
                            if isLoggingOut {
                                Spacer()
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(isLoggingOut)
                    .confirmationDialog("Log out of Stacks?", isPresented: $confirmingLogOut) {
                        Button("Log Out", role: .destructive) {
                            isLoggingOut = true
                            Task {
                                await model.logOut()
                                resendKey = ""
                                anthropicKey = ""
                                hasAnthropicKey = false
                                nativeProxyPassword = ""
                                hasNativeProxyPassword = false
                                proxyMode = .off
                                accessSession = nil
                                proxyStatus = nil
                                cloudSyncStatus = nil
                                logSummary = DiagnosticsLog.summary()
                                isLoggingOut = false
                                dismiss()
                            }
                        }
                    } message: {
                        Text("Removes your saved API keys, privacy proxy settings, push registration, local cache, and preferences from this device. Your emails in Resend aren't affected.")
                    }
                } footer: {
                    Text("Clears all settings and credentials on this device and returns to the welcome screen.")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
    }

    private func signInCloudflareProxy() {
        isSigningInProxy = true
        proxyStatus = nil
        Task {
            do {
                let session = try await CloudflareAccessAuth.signIn(urlText: proxyURL)
                accessSession = session
                isTestingProxy = true
                proxyStatus = await PrivacyProxy.test(urlText: proxyURL)
                isTestingProxy = false
            } catch CloudflareAccessAuth.AuthError.cancelled {
                proxyStatus = nil
            } catch {
                proxyStatus = error.localizedDescription
            }
            isSigningInProxy = false
        }
    }

    private func testCloudflareProxy() {
        isTestingProxy = true
        proxyStatus = "Testing…"
        Task {
            proxyStatus = await PrivacyProxy.test(urlText: proxyURL)
            isTestingProxy = false
        }
    }

    private var signInButtonTitle: String {
        if isSigningInProxy { return "Signing in…" }
        guard let session = accessSession else { return "Sign in with Cloudflare" }
        return session.isExpired ? "Sign in again" : "Refresh Sign-In"
    }

    private func accessSessionSummary(_ session: PrivacyProxy.AccessSession) -> String {
        let who = session.email ?? "Signed in"
        if session.isExpired {
            return "\(who) · session expired"
        }
        if let expiresAt = session.expiresAt {
            return "\(who) · expires \(expiresAt.formatted(date: .abbreviated, time: .omitted))"
        }
        return who
    }

    private var diagnosticsSummaryText: String {
        let size = logSummary.totalBytes.formatted(.byteCount(style: .file))
        if logSummary.crashReportCount == 0 {
            return size
        }
        let crashes = logSummary.crashReportCount == 1 ? "1 crash report" : "\(logSummary.crashReportCount) crash reports"
        return "\(size) · \(crashes)"
    }

    private func addVIPSender() {
        if model.addVIPSender(vipSenderInput) {
            vipSenderInput = ""
            senderRuleError = nil
        } else {
            senderRuleError = "Enter an email address (alice@example.com) or domain (@example.com)."
        }
    }

    private func addMutedSender() {
        if model.addMutedSender(mutedSenderInput) {
            mutedSenderInput = ""
            senderRuleError = nil
        } else {
            senderRuleError = "Enter an email address (alerts@example.com) or domain (@example.com)."
        }
    }

    #if os(macOS)
    private var appVersionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "0.1"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "Version \(version) (\(build))"
    }
    #endif
}

private struct TextScaleSlider: View {
    @Binding var value: Double

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "textformat.size.smaller")
            Slider(value: $value, in: TextScale.range, step: TextScale.step)
                .frame(minWidth: 140)
            Image(systemName: "textformat.size.larger")
            Text(value, format: .percent.precision(.fractionLength(0)))
                .monospacedDigit()
                .frame(width: 44, alignment: .trailing)
                .foregroundStyle(.secondary)
        }
        .labelsHidden()
    }
}
