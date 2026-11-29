import SwiftUI

struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var apiKey = ""
    @State private var isConnecting = false

    var body: some View {
        @Bindable var model = model

        VStack(spacing: 28) {
            VStack(spacing: 16) {
                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    Color.orange.opacity(colorScheme == .dark ? 0.22 : 0.14),
                                    Color.blue.opacity(colorScheme == .dark ? 0.14 : 0.08),
                                    .clear,
                                ],
                                center: .center,
                                startRadius: 12,
                                endRadius: 72
                            )
                        )
                        .frame(width: 144, height: 144)

                    Image("BrandIcon")
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 88, height: 88)
                        .clipShape(RoundedRectangle(cornerRadius: 21, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 21, style: .continuous)
                                .strokeBorder(.white.opacity(colorScheme == .dark ? 0.16 : 0.5), lineWidth: 0.75)
                        }
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.14), radius: 16, y: 8)
                }

                VStack(spacing: 6) {
                    Text("Stacks")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .tracking(-0.5)
                    Text("A calmer inbox for Resend, organized into self-sorting lanes.")
                        .font(.system(.subheadline, design: .rounded))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                SecureField("Resend API key (re_…)", text: $apiKey)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .onSubmit(connect)
                Text("Use a **Full access** key. Sending-only keys can't read inboxes. Stored in your Keychain.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Link("Create a key at resend.com/api-keys", destination: URL(string: "https://resend.com/api-keys")!)
                    .font(.system(.footnote, design: .rounded, weight: .medium))
            }
            .frame(maxWidth: 400)

            Button(action: connect) {
                Group {
                    if isConnecting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Connect")
                            .font(.system(.body, design: .rounded, weight: .semibold))
                    }
                }
                .frame(minWidth: 132)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .buttonBorderShape(.roundedRectangle(radius: 12))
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
