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
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    Text(email.map { $0.subject?.isEmpty == false ? $0.subject! : "(no subject)" } ?? " ")
                        .font(.system(size: 18, weight: .semibold))
                        .lineSpacing(2)
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    ReaderCloseButton(action: onClose)
                }
                HStack {
                    Label("iCloud archive", systemImage: "archivebox")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.blue.opacity(colorScheme == .dark ? 0.18 : 0.14), in: Capsule())
                        .overlay { Capsule().strokeBorder(Color.blue.opacity(0.32), lineWidth: 0.75) }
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
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .background(alignment: .top) {
                EllipticalGradient(
                    colors: [Color.blue.opacity(colorScheme == .dark ? 0.18 : 0.08), Color.blue.opacity(0)],
                    center: UnitPoint(x: 0.22, y: 0),
                    startRadiusFraction: 0,
                    endRadiusFraction: 0.72
                )
                .allowsHitTesting(false)
            }
            .clipped()

            Rectangle()
                .fill(.primary.opacity(colorScheme == .dark ? 0.07 : 0.08))
                .frame(height: 1)

            if let email {
                MessageView(email: email, accentColor: .blue, isLatest: true, carded: true)
                    .padding(14)
            } else if let loadError {
                ContentUnavailableView("Couldn't load this message", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color.readerSurface)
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
