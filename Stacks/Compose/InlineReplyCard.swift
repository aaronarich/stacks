import SwiftUI
import UniformTypeIdentifiers

/// Inline reply / reply-all / forward card that sits right below the latest message card inside
/// the Mac reader drawer (Direction 1). Rimmed in the lane's color so it feels like the next
/// message card in the conversation, with a pop-out button (`⤢`) to promote to the full sheet.
struct InlineReplyCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme

    let inboxID: String
    let threadID: String
    let targetEmail: ThreadEmail
    let laneColor: Color
    let initialKind: ReplyKind
    let onPopOut: (ComposeSeed.ThreadReply) -> Void
    let onDismiss: () -> Void
    let onSent: () -> Void

    @State private var kind: ReplyKind
    @State private var toText = ""
    @State private var ccText = ""
    @State private var bccText = ""
    @State private var showCcBcc = false
    @State private var bodyText = ""
    @State private var attachments: [OutgoingAttachment] = []
    @State private var draftID: String?
    @State private var draftStatus: String?
    @State private var isSending = false
    @State private var inlineError: String?
    @State private var pickingFiles = false
    @State private var autoSaveTask: Task<Void, Never>?
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case to, cc, bcc, body }

    init(
        inboxID: String,
        threadID: String,
        targetEmail: ThreadEmail,
        laneColor: Color,
        initialKind: ReplyKind,
        onPopOut: @escaping (ComposeSeed.ThreadReply) -> Void,
        onDismiss: @escaping () -> Void,
        onSent: @escaping () -> Void
    ) {
        self.inboxID = inboxID
        self.threadID = threadID
        self.targetEmail = targetEmail
        self.laneColor = laneColor
        self.initialKind = initialKind
        self.onPopOut = onPopOut
        self.onDismiss = onDismiss
        self.onSent = onSent
        _kind = State(initialValue: initialKind)
    }

    private var myAddress: String? {
        model.inboxes.first { $0.id == inboxID }?.emailAddress ?? model.selectedInbox?.emailAddress
    }

    private var recipientSummary: String {
        switch kind {
        case .reply:
            let primary = EmailAddress(parsing: targetEmail.replyTo.first ?? targetEmail.from)
            return "To \(primary.displayName)"
        case .replyAll:
            let all = ComposeFormat.replyAllRecipients(for: targetEmail, myAddress: myAddress)
            let primary = EmailAddress(parsing: all.primary).displayName
            if all.cc.isEmpty { return "To \(primary)" }
            return "To \(primary) +\(all.cc.count)"
        case .forward:
            return "Forward thread"
        }
    }

    private var canSend: Bool {
        guard !isSending else { return false }
        if kind == .forward {
            return !ComposeFormat.parseAddresses(toText).isEmpty
        }
        return !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var totalAttachmentBytes: Int {
        attachments.reduce(0) { $0 + $1.size }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            if kind == .forward || showCcBcc {
                recipientFields
            }
            editorArea
            if let inlineError {
                Text(inlineError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }
            footerBar
        }
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(laneColor.opacity(colorScheme == .dark ? 0.48 : 0.42), lineWidth: 1)
        }
        .shadow(
            color: laneColor.opacity(colorScheme == .dark ? 0.14 : 0.08),
            radius: 16,
            y: 4
        )
        .onAppear {
            focusedField = kind == .forward ? .to : .body
        }
        .task { await ContactsDirectory.shared.loadIfAuthorized() }
        .onChange(of: initialKind) { _, updated in
            kind = updated
            if updated == .forward { focusedField = .to } else { focusedField = .body }
        }
        .onChange(of: kind) { _, updated in
            inlineError = nil
            if updated == .forward { focusedField = .to } else { focusedField = .body }
        }
        .onChange(of: bodyText) { scheduleAutoSave() }
        .onChange(of: ccText) { scheduleAutoSave() }
        .onChange(of: bccText) { scheduleAutoSave() }
        .onChange(of: attachments) { scheduleAutoSave() }
        .onDisappear { autoSaveTask?.cancel() }
        .fileImporter(
            isPresented: $pickingFiles,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            handleFileSelection(result)
        }
        .dropDestination(for: URL.self) { urls, _ in
            addFiles(urls)
            return !urls.isEmpty
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                ForEach(ReplyKind.allCases) { option in
                    let active = option == kind
                    Button {
                        kind = option
                    } label: {
                        Text(option.title)
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(active ? .primary : .secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                .primary.opacity(active ? (colorScheme == .dark ? 0.16 : 0.1) : 0),
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(.primary.opacity(colorScheme == .dark ? 0.06 : 0.05), in: RoundedRectangle(cornerRadius: 8))

            Text(recipientSummary)
                .font(.system(size: 12, design: .rounded))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            Button(showCcBcc ? "Hide Cc/Bcc" : "Cc/Bcc") {
                withAnimation(.smooth(duration: 0.18)) { showCcBcc.toggle() }
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)

            Button {
                popOut()
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(.primary.opacity(colorScheme == .dark ? 0.06 : 0.05), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Open in full compose sheet")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.primary.opacity(colorScheme == .dark ? 0.025 : 0.02))
        .overlay(alignment: .bottom) {
            Rectangle().fill(.primary.opacity(colorScheme == .dark ? 0.07 : 0.07)).frame(height: 1)
        }
    }

    private var recipientFields: some View {
        VStack(spacing: 0) {
            if kind == .forward {
                fieldRow(label: "To", placeholder: "recipient@example.com", text: $toText, field: .to)
                if focusedField == .to {
                    RecipientSuggestionsStrip(text: $toText, horizontalPadding: 14)
                }
                fieldDivider
            }
            if showCcBcc {
                fieldRow(label: "Cc", placeholder: "Add Cc…", text: $ccText, field: .cc)
                if focusedField == .cc {
                    RecipientSuggestionsStrip(text: $ccText, horizontalPadding: 14)
                }
                fieldDivider
                fieldRow(label: "Bcc", placeholder: "Add Bcc…", text: $bccText, field: .bcc)
                if focusedField == .bcc {
                    RecipientSuggestionsStrip(text: $bccText, horizontalPadding: 14)
                }
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(.primary.opacity(colorScheme == .dark ? 0.07 : 0.07)).frame(height: 1)
        }
    }

    private var fieldDivider: some View {
        Rectangle()
            .fill(.primary.opacity(colorScheme == .dark ? 0.05 : 0.06))
            .frame(height: 1)
            .padding(.leading, 14)
    }

    private func fieldRow(label: String, placeholder: String, text: Binding<String>, field: Field) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 30, alignment: .leading)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .autocorrectionDisabled()
                .focused($focusedField, equals: field)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    private var editorArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                if bodyText.isEmpty {
                    Text(kind == .forward ? "Add a note (optional)…" : "Write a reply…")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 2)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $bodyText)
                    .font(.system(size: 13.5))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 108, maxHeight: 240)
                    .focused($focusedField, equals: .body)
            }

            if !attachments.isEmpty {
                AttachmentChipStrip(attachments: attachments) { id in
                    attachments.removeAll { $0.id == id }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            Button {
                pickingFiles = true
            } label: {
                Label("Attach", systemImage: "paperclip")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary.opacity(0.85))
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(.primary.opacity(colorScheme == .dark ? 0.08 : 0.06), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isSending)

            if let draftStatus {
                Text(draftStatus)
                    .font(.system(size: 11.5, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button("Discard") {
                discard()
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(height: 28)
            .disabled(isSending)

            Button {
                send()
            } label: {
                HStack(spacing: 5) {
                    if isSending {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Send")
                        Text("⌘↩").opacity(0.75)
                    }
                }
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(height: 28)
                .background(
                    (canSend ? laneColor : Color.secondary.opacity(0.4)),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .keyboardShortcut(.return, modifiers: .command)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.primary.opacity(colorScheme == .dark ? 0.03 : 0.025))
        .overlay(alignment: .top) {
            Rectangle().fill(.primary.opacity(colorScheme == .dark ? 0.07 : 0.07)).frame(height: 1)
        }
    }

    private func popOut() {
        autoSaveTask?.cancel()
        let seed = ComposeSeed.ThreadReply(
            inboxID: inboxID,
            threadID: threadID,
            email: targetEmail,
            kind: kind,
            to: toText,
            cc: ccText,
            bcc: bccText,
            subject: ComposeFormat.prefixedSubject(targetEmail.subject, kind: kind),
            body: bodyText,
            attachments: attachments,
            draftID: draftID
        )
        onPopOut(seed)
    }

    private func discard() {
        autoSaveTask?.cancel()
        if let id = draftID {
            Task { await model.deleteDraft(id: id, inboxID: inboxID, quiet: true) }
        }
        onDismiss()
    }

    private func scheduleAutoSave() {
        // Forward isn't a Resend thread-reply draft type; auto-save Reply & Reply All drafts.
        guard kind != .forward else { return }
        let trimmed = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        autoSaveTask?.cancel()
        autoSaveTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, !isSending else { return }
            draftStatus = "Saving draft…"
            let cc = ComposeFormat.parseAddresses(ccText)
            let bcc = ComposeFormat.parseAddresses(bccText)
            let subject = ComposeFormat.prefixedSubject(targetEmail.subject, kind: kind)
            do {
                let saved = try await model.saveDraft(
                    inboxID: inboxID,
                    draftID: draftID,
                    to: [],
                    cc: cc,
                    bcc: bcc,
                    subject: subject,
                    body: bodyText,
                    threadID: threadID,
                    replyToEmailID: targetEmail.id,
                    attachments: attachments
                )
                draftID = saved.id
                draftStatus = "Draft saved · Resend"
            } catch {
                draftStatus = nil
            }
        }
    }

    private func send() {
        autoSaveTask?.cancel()
        inlineError = nil

        let to = ComposeFormat.parseAddresses(toText)
        let cc = ComposeFormat.parseAddresses(ccText)
        let bcc = ComposeFormat.parseAddresses(bccText)
        let allAddresses = (kind == .forward ? to : []) + cc + bcc
        let invalid = ComposeFormat.invalidAddresses(in: allAddresses)
        if !invalid.isEmpty {
            inlineError = "Check recipient address: \(invalid[0])"
            return
        }
        if kind == .forward, to.isEmpty {
            inlineError = "Add at least one recipient to forward to."
            return
        }

        isSending = true
        Task {
            do {
                switch kind {
                case .reply, .replyAll:
                    try await model.sendReply(
                        inboxID: inboxID,
                        threadID: threadID,
                        emailID: targetEmail.id,
                        draftID: draftID,
                        replyAll: kind == .replyAll,
                        cc: cc,
                        bcc: bcc,
                        subject: nil,
                        body: bodyText,
                        attachments: attachments
                    )
                case .forward:
                    try await model.sendForward(
                        inboxID: inboxID,
                        threadID: threadID,
                        emailID: targetEmail.id,
                        draftID: draftID,
                        to: to,
                        cc: cc,
                        bcc: bcc,
                        body: bodyText,
                        attachments: attachments
                    )
                }
                isSending = false
                onSent()
            } catch {
                isSending = false
                inlineError = error.localizedDescription
            }
        }
    }

    private func handleFileSelection(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else { return }
        addFiles(urls)
    }

    private func addFiles(_ urls: [URL]) {
        inlineError = nil
        var runningSize = totalAttachmentBytes
        for url in urls {
            do {
                let item = try OutgoingAttachment.load(from: url)
                if runningSize + item.size > OutgoingAttachment.maxTotalBytes {
                    inlineError = "Attachments can total at most 25 MB."
                    break
                }
                runningSize += item.size
                attachments.append(item)
            } catch {
                inlineError = "Couldn't read \(url.lastPathComponent)."
            }
        }
    }
}

/// Shared attachment pill strip used by both `InlineReplyCard` and `ComposeSheet`.
struct AttachmentChipStrip: View {
    let attachments: [OutgoingAttachment]
    let onRemove: (UUID) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(attachments) { file in
                    HStack(spacing: 6) {
                        Image(systemName: "paperclip")
                            #if os(iOS)
                            .font(.caption)
                            #else
                            .font(.system(size: 10.5))
                            #endif
                            .foregroundStyle(.secondary)
                        Text(file.filename)
                            #if os(iOS)
                            .font(.footnote.weight(.medium))
                            #else
                            .font(.system(size: 11.5, weight: .medium))
                            #endif
                            .lineLimit(1)
                        Text(file.size.formatted(.byteCount(style: .file)))
                            #if os(iOS)
                            .font(.system(.caption, design: .rounded))
                            #else
                            .font(.system(size: 10.5, design: .rounded))
                            #endif
                            .foregroundStyle(.secondary)
                        Button {
                            onRemove(file.id)
                        } label: {
                            Image(systemName: "xmark")
                                #if os(iOS)
                                .font(.system(size: 10, weight: .bold))
                                .padding(3)
                                #else
                                .font(.system(size: 9, weight: .bold))
                                #endif
                                .foregroundStyle(.secondary)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .fixedSize()
                    #if os(iOS)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    #else
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    #endif
                    .background(.primary.opacity(colorScheme == .dark ? 0.08 : 0.06), in: RoundedRectangle(cornerRadius: 8))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(.primary.opacity(colorScheme == .dark ? 0.1 : 0.08), lineWidth: 0.75)
                    }
                }
            }
        }
    }
}
