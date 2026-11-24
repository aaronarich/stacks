import SwiftUI

struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @State private var apiKey = ""
    @State private var isConnecting = false

    var body: some View {
        @Bindable var model = model

        VStack(spacing: 24) {
            Image(systemName: "square.stack.3d.up.fill")
                .font(.system(size: 56))
                .foregroundStyle(.tint)
                .symbolEffect(.bounce, options: .nonRepeating)

            VStack(spacing: 8) {
                Text("Welcome to Stacks")
                    .font(.system(.largeTitle, weight: .bold))
                Text("Connect your Resend account to pull in your inbox.")
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                SecureField("Resend API key (re_…)", text: $apiKey)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(connect)
                Text("Use a **Full access** key. Sending-only keys can't read inboxes. It's stored in your Keychain.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Link("Create a key at resend.com/api-keys", destination: URL(string: "https://resend.com/api-keys")!)
                    .font(.footnote)
            }
            .frame(maxWidth: 420)

            Button(action: connect) {
                if isConnecting {
                    ProgressView().controlSize(.small)
                } else {
                    Text("Connect")
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(apiKey.trimmingCharacters(in: .whitespaces).isEmpty || isConnecting)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.canvasBackground)
        .alert("Couldn't connect", isPresented: .init(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alertDismissesWithKeys(isShowing: model.errorMessage != nil) { model.errorMessage = nil }
    }

    private func connect() {
        guard !isConnecting else { return }
        isConnecting = true
        Task {
            if await model.connect(resendAPIKey: apiKey) { apiKey = "" }
            isConnecting = false
        }
    }
}
