import SwiftUI
import UserNotifications

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(ArchiveModel.self) private var archive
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
    @AppStorage(AppAppearance.key) private var appearance: AppAppearance = .system
    @AppStorage("autoLoadImages") private var autoLoadImages = true
    @AppStorage(OTPNotifier.enabledKey) private var otpNotifications = false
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
    @State private var logSummary = DiagnosticsLog.summary()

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
                    TextField("Proxy address", text: $nativeProxyURL, prompt: Text("socks5://127.0.0.1:1080"))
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
                    TextField("Proxy address", text: $proxyURL, prompt: Text("https://stacks-proxy.aarich.dev"))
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
                    TextField("iCloud Mail address", text: $archiveAppleID, prompt: Text("you@icloud.com"))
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
            } header: {
                Text("Notifications")
            } footer: {
                Text("Posts a local notification with a Copy Code button when a new verification code arrives while Stacks is running, so macOS and iOS AutoFill can suggest it.")
            }
            .task {
                let status = await OTPNotifier.shared.authorizationStatus()
                notificationDenied = (status == .denied)
                if status == .denied { otpNotifications = false }
            }

            Section {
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
            } header: {
                Text("Diagnostics")
            } footer: {
                Text("Keeps recent errors, app lifecycle events, and Apple crash reports on this device so you can share them when troubleshooting. Nothing is sent automatically.")
            }
            .onAppear { logSummary = DiagnosticsLog.summary() }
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
