import SwiftUI

/// Unsent drafts saved in Resend for the open inbox. Clicking one resumes it in `ComposeSheet`.
struct DraftsList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    @State private var filter = ""

    private var isCompact: Bool {
        #if os(iOS)
        sizeClass == .compact
        #else
        false
        #endif
    }

    private var matching: [InboxDraft] {
        let words = filter.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return model.drafts }
        return model.drafts.filter { draft in
            let text = "\(draft.subject ?? "") \(draft.to.joined(separator: " ")) \(draft.snippet)".lowercased()
            return words.allSatisfy(text.contains)
        }
    }

    var body: some View {
        let shown = matching

        VStack(spacing: 0) {
            header
            Divider()

            if model.loadingDrafts && model.drafts.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = model.draftsError, model.drafts.isEmpty {
                ContentUnavailableView {
                    Label("Couldn't load drafts", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") {
                        Task { await model.loadDrafts() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if shown.isEmpty {
                QuietEmptyState(
                    title: filter.isEmpty ? "No drafts" : "No matching drafts",
                    detail: filter.isEmpty
                        ? "Start a new message (⌘N) or reply to an email; unfinished messages save to Resend Drafts automatically."
                        : "Nothing in Drafts matches that filter.",
                    systemImage: filter.isEmpty ? "doc.text" : "magnifyingglass"
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(shown) { draft in
                            draftRow(draft)
                        }
                    }
                    .padding(.horizontal, isCompact ? 12 : 16)
                    .padding(.vertical, isCompact ? 8 : 16)
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
                }
                .refreshable { await model.loadDrafts() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.canvasBackground)
        .task(id: model.selectedInboxID) { await model.loadDrafts() }
    }

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text").foregroundStyle(.secondary)
                Text("Drafts").font(.system(.title2, design: .rounded, weight: .bold))
                if !model.drafts.isEmpty {
                    Text("\(model.drafts.count)")
                        .font(.system(.subheadline, design: .rounded, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                if model.loadingDrafts && !model.drafts.isEmpty {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                if !isCompact, !model.drafts.isEmpty || !filter.isEmpty {
                    filterField
                        .frame(maxWidth: 240)
                }
                Button {
                    Task { await model.loadDrafts() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.loadingDrafts)
                .help("Refresh drafts")

                Button {
                    model.openNewCompose()
                } label: {
                    if isCompact {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 13, weight: .semibold))
                    } else {
                        Label("New Message", systemImage: "square.and.pencil")
                            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            if isCompact, !model.drafts.isEmpty || !filter.isEmpty {
                filterField
            }
        }
        .padding(.horizontal, isCompact ? 16 : 20)
        .padding(.vertical, 12)
    }

    private var filterField: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary)
            TextField("Filter drafts", text: $filter)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
            if !filter.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { filter = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.fill.tertiary, in: Capsule())
    }

    private func draftRow(_ draft: InboxDraft) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(draft.isReply ? "Reply" : "Draft")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(draft.isReply ? Color.blue : Color.orange)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background((draft.isReply ? Color.blue : Color.orange).opacity(0.16), in: Capsule())

                    if let badge = model.inboxBadge(for: model.inboxID(forDraft: draft.id)) {
                        InboxBadge(
                            label: badge.label,
                            colorHex: badge.colorHex,
                            fullAddress: model.inbox(forDraft: draft.id)?.emailAddress
                        )
                    }

                    Text(draft.to.isEmpty ? (draft.isReply ? "Thread reply" : "No recipients") : "To \(draft.to.joined(separator: ", "))")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(draft.to.isEmpty ? .secondary : .primary)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    if let date = draft.updatedAt ?? draft.createdAt {
                        Text(date.mailboxStyle)
                            .font(.system(.caption, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                Text(draft.subject?.isEmpty == false ? draft.subject! : "(no subject)")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.9))
                    .lineLimit(1)

                if !draft.snippet.isEmpty {
                    Text(draft.snippet)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                if !draft.attachments.isEmpty {
                    Label("\(draft.attachments.count) attachment\(draft.attachments.count == 1 ? "" : "s")", systemImage: "paperclip")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Button(role: .destructive) {
                Task { await model.deleteDraft(id: draft.id) }
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(.primary.opacity(colorScheme == .dark ? 0.06 : 0.05), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Delete draft")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.primary.opacity(colorScheme == .dark ? 0.07 : 0.07), lineWidth: 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture {
            Task { await model.resumeDraft(draft) }
        }
        .contextMenu {
            Button("Resume Draft", systemImage: "square.and.pencil") {
                Task { await model.resumeDraft(draft) }
            }
            Button("Delete Draft", systemImage: "trash", role: .destructive) {
                Task { await model.deleteDraft(id: draft.id) }
            }
        }
    }
}
