import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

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
    @AppStorage("aiSpamFilter") private var aiSpamFilter = true
    @AppStorage(AppAppearance.key) private var appearance: AppAppearance = .system
    @AppStorage("autoLoadImages") private var autoLoadImages = true
    @AppStorage(DebugLog.enabledKey) private var debugLogging = false
    @State private var showingDebugLog = false
    @State private var diagnosticReport = ""
    @State private var debugLogBytes: Int64 = 0
    @State private var hasCrashReport = false
    @State private var copiedDiagnostics = false
    @State private var proxyMode = PrivacyProxy.mode
    @AppStorage(PrivacyProxy.nativeURLKey) private var nativeProxyURL = ""
    @AppStorage(PrivacyProxy.nativeUsernameKey) private var nativeProxyUsername = ""
    @State private var nativeProxyPassword = ""
    @State private var hasNativeProxyPassword = Keychain.read(.nativeProxyPassword) != nil
    @AppStorage(PrivacyProxy.urlKey) private var proxyURL = ""
    @State private var proxyToken = ""
    @State private var hasProxyToken = Keychain.read(.proxyToken) != nil
    @State private var proxyStatus: String?

    @State private var resendKey = ""
    @State private var anthropicKey = ""
    @State private var hasAnthropicKey = Keychain.read(.anthropicAPIKey) != nil
    @State private var isSavingResend = false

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
                    TextField("Worker address", text: $proxyURL, prompt: Text("https://your-proxy.example.com"))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                    SecureField(hasProxyToken ? "Token saved. Enter a new one to replace it" : "Proxy token", text: $proxyToken)
                    HStack {
                        Button("Save token") {
                            Keychain.save(proxyToken.trimmingCharacters(in: .whitespacesAndNewlines), for: .proxyToken)
                            proxyToken = ""
                            hasProxyToken = true
                            proxyStatus = nil
                        }
                        .disabled(proxyToken.isEmpty)
                        Button("Test") {
                            proxyStatus = "Testing…"
                            Task { proxyStatus = await PrivacyProxy.test(urlText: proxyURL, token: Keychain.read(.proxyToken) ?? "") }
                        }
                        .disabled(proxyURL.isEmpty || !hasProxyToken)
                        if hasProxyToken {
                            Button("Remove", role: .destructive) {
                                Keychain.delete(.proxyToken)
                                hasProxyToken = false
                                proxyStatus = nil
                            }
                        }
                        if let proxyStatus {
                            Text(proxyStatus).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("Privacy")
            } footer: {
                Text("Stacks works with no proxy: it downloads images itself with no cookies, skips tracking pixels, and strips common tracking parameters from links you click. To hide your IP address from senders too, optionally route image downloads through an HTTP, HTTPS, or SOCKS5 proxy (using Apple's native network stack), or deploy the optional Cloudflare Worker in the Proxy folder to also unwrap click-tracking redirects.")
            }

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
                Toggle("Debug logging", isOn: $debugLogging)
                    .onChange(of: debugLogging) { _, enabled in
                        DebugLog.setEnabled(enabled)
                        refreshDiagnostics()
                    }

                if hasCrashReport {
                    Label("Crash report captured from a previous session", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                if debugLogBytes > 0 {
                    Text("Saved log: \(debugLogBytes.formatted(.byteCount(style: .file)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button("View Diagnostic Log") {
                    refreshDiagnostics()
                    showingDebugLog = true
                }

                Button(copiedDiagnostics ? "Copied" : "Copy Diagnostic Report") {
                    copyDiagnostics()
                }

                ShareLink("Share Diagnostic Report", item: diagnosticReport)

                if debugLogBytes > 0 {
                    Button("Clear Diagnostic Logs", role: .destructive) {
                        DebugLog.clear()
                        refreshDiagnostics()
                    }
                }
            } header: {
                Text("Diagnostics")
            } footer: {
                Text("Records UI actions and crash stack traces on this device so crashes can be diagnosed. Never logs email bodies, subjects, addresses, or API keys.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .onAppear { refreshDiagnostics() }
        .sheet(isPresented: $showingDebugLog) {
            DebugLogSheet(
                report: $diagnosticReport,
                copied: copiedDiagnostics,
                onRefresh: refreshDiagnostics,
                onCopy: copyDiagnostics,
                onClear: {
                    DebugLog.clear()
                    refreshDiagnostics()
                }
            )
        }
    }

    private func refreshDiagnostics() {
        debugLogBytes = DebugLog.logByteCount()
        hasCrashReport = DebugLog.hasCrashReport
        diagnosticReport = DebugLog.buildDiagnosticReport()
    }

    private func copyDiagnostics() {
        refreshDiagnostics()
        #if os(iOS)
        UIPasteboard.general.string = diagnosticReport
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(diagnosticReport, forType: .string)
        #endif
        copiedDiagnostics = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copiedDiagnostics = false
        }
    }
}

private struct DebugLogSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var report: String
    let copied: Bool
    let onRefresh: () -> Void
    let onCopy: () -> Void
    let onClear: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(report)
                    .font(.system(.caption2, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("Diagnostic Log")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItemGroup(placement: .cancellationAction) {
                    Button("Clear", role: .destructive, action: onClear)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(copied ? "Copied" : "Copy", action: onCopy)
                    ShareLink(item: report) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    Button("Done") { dismiss() }
                }
            }
            .onAppear(perform: onRefresh)
        }
        #if os(macOS)
        .frame(minWidth: 580, minHeight: 440)
        #endif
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
