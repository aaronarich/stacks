import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("refreshInterval") private var interval: RefreshInterval = .fifteenMinutes
    @AppStorage("boardTextScale") private var boardTextScale = 1.0
    @AppStorage("readerTextScale") private var readerTextScale = 1.0
    @AppStorage("smartDarkEmails") private var smartDarkEmails = true
    @AppStorage(AppModel.autoSortKey) private var autoSort = true
    @AppStorage(AppAppearance.key) private var appearance: AppAppearance = .system
    @AppStorage("autoLoadImages") private var autoLoadImages = true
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
                        ForEach(model.inboxes) { inbox in
                            Text(inbox.displayName).tag(inbox.id)
                        }
                    }

                    Picker("Open Stacks to", selection: Binding(
                        get: { model.defaultInboxID ?? "" },
                        set: { model.defaultInboxID = $0.isEmpty ? nil : $0 }
                    )) {
                        Text("Last used inbox").tag("")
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
            } header: {
                Text("Sorting")
            } footer: {
                Text("New mail is sorted as it arrives. Senders you've filed before go straight to the same lane; everything else is read by the on-device model. Mail already in Inbox is only sorted when you choose Sort Inbox.")
            }

            Section {
                Toggle("Show images in emails", isOn: $autoLoadImages)
                TextField("Proxy address", text: $proxyURL, prompt: Text("https://stacks-proxy.example.workers.dev"))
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
            } header: {
                Text("Privacy")
            } footer: {
                Text("Stacks downloads images itself, with no cookies, and skips tracking pixels. With a privacy proxy (your own Cloudflare Worker, in the project's Proxy folder), images are fetched by the proxy and tracking links are unwrapped by it, so senders don't see your IP address. Without one, senders can see your IP address when images load.")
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
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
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
