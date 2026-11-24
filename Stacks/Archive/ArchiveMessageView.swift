import QuickLook
import SwiftUI

/// One archived message in the reader. Uses the same message view as live mail, so images,
/// links, dark mode and text size behave identically.
struct ArchiveMessageView: View {
    let id: String
    var onClose: () -> Void

    @State private var email: ThreadEmail?
    @State private var loadError: String?
    @State private var preview: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    Text(email.map { $0.subject?.isEmpty == false ? $0.subject! : "(no subject)" } ?? " ")
                        .font(.title3.bold())
                        .textSelection(.enabled)
                    Spacer()
                    Button("Close", systemImage: "xmark", action: onClose)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Close (Esc)")
                }
                HStack {
                    Label("iCloud archive", systemImage: "archivebox")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.22), in: Capsule())
                        .help("A copy of old mail kept on this device. It can be read and searched, not moved or sorted.")
                    Spacer()
                }
                if let email, !email.attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(email.attachments, id: \.id) { attachment in
                                Button {
                                    preview = ArchiveStore.attachmentURL(messageID: id, index: attachment.id, filename: attachment.filename ?? "")
                                } label: {
                                    Label(attachment.filename ?? "Attachment", systemImage: "paperclip")
                                        .lineLimit(1)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }
            .padding(16)

            Divider()

            if let email {
                MessageView(email: email)
            } else if let loadError {
                ContentUnavailableView("Couldn't load this message", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color.canvasBackground)
        .quickLookPreview($preview)
        .task(id: id) {
            email = nil
            loadError = nil
            do {
                email = try await ArchiveStore.shared.message(id: id)
            } catch is CancellationError {
            } catch {
                loadError = error.localizedDescription
            }
        }
    }
}
