import SwiftUI
import UniformTypeIdentifiers

/// Floating Compose sheet for brand-new emails (⌘N), resumed Resend drafts, popped-out replies
/// from `InlineReplyCard`, and iPhone replies/forwards.
struct ComposeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    let seed: ComposeSeed

    @State private var selectedInboxID: String
    @State private var replyContext: ReplyContext?
    @State private var replyKind: ReplyKind = .reply
    @State private var toText = ""
    @State private var ccText = ""
    @State private var bccText = ""
    @State private var showCcBcc = false
    @State private var subjectText = ""
    @State private var bodyText = ""
    @State private var attachments: [OutgoingAttachment] = []
    @State private var existingDraftAttachments: [InboxDraft.Attachment] = []
    @State private var draftID: String?
    @State private var draftStatus: String?
    @State private var isSending = false
    @State private var isSavingDraft = false
    @State private var didFinish = false
    @State private var errorMessage: String?
    @State private var pickingFiles = false
    @State private var autoSaveTask: Task<Void, Never>?
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case to, cc, bcc, subject, body }

    private struct ReplyContext {
        let threadID: String
        let email: ThreadEmail?
        let replyToEmailID: String?
    }

    init(seed: ComposeSeed, defaultInboxID: String) {
        self.seed = seed
        switch seed.mode {
        case .new(let inboxID):
            _selectedInboxID = State(initialValue: inboxID ?? defaultInboxID)
        case .draft(let draft, let inboxID):
            _selectedInboxID = State(initialValue: inboxID)
            _toText = State(initialValue: draft.to.joined(separator: ", "))
            _ccText = State(initialValue: draft.cc.joined(separator: ", "))
            _bccText = State(initialValue: draft.bcc.joined(separator: ", "))
            _showCcBcc = State(initialValue: !draft.cc.isEmpty || !draft.bcc.isEmpty)
            _subjectText = State(initialValue: draft.subject ?? "")
            _bodyText = State(initialValue: draft.editableBody)
            _existingDraftAttachments = State(initialValue: draft.attachments)
            _draftID = State(initialValue: draft.id)
            _draftStatus = State(initialValue: "Resumed from Resend Drafts")
            if let tid = draft.threadId {
                _replyContext = State(initialValue: ReplyContext(threadID: tid, email: nil, replyToEmailID: draft.replyToEmailId))
            }
        case .threadReply(let reply):
            _selectedInboxID = State(initialValue: reply.inboxID)
            _replyContext = State(initialValue: ReplyContext(threadID: reply.threadID, email: reply.email, replyToEmailID: reply.email.id))
            _replyKind = State(initialValue: reply.kind)
            _toText = State(initialValue: reply.to)
            _ccText = State(initialValue: reply.cc)
            _bccText = State(initialValue: reply.bcc)
            _showCcBcc = State(initialValue: !reply.cc.isEmpty || !reply.bcc.isEmpty)
            _subjectText = State(initialValue: reply.subject)
            _bodyText = State(initialValue: reply.body)
            _attachments = State(initialValue: reply.attachments)
            _draftID = State(initialValue: reply.draftID)
        }
    }

    private var isThreadReply: Bool { replyContext != nil }

    private var activeInbox: Inbox? {
        model.inboxes.first { $0.id == selectedInboxID } ?? model.selectedInbox
    }

    private var title: String {
        guard isThreadReply else { return draftID == nil ? "New Message" : "Draft" }
        return replyKind.title
    }

    private var canSend: Bool {
        guard !isSending else { return false }
        if isThreadReply {
            if replyKind == .forward {
                return !ComposeFormat.parseAddresses(toText).isEmpty
            }
            return !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !ComposeFormat.parseAddresses(toText).isEmpty
            && !subjectText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasUnsavedContent: Bool {
        !ComposeFormat.parseAddresses(toText).isEmpty
            || !subjectText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !attachments.isEmpty
    }

    private var totalAttachmentBytes: Int {
        attachments.reduce(0) { $0 + $1.size }
    }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            Divider()
            addressFields
            Divider()
            editorSection
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 8)
            }
            Divider()
            footerBar
        }
        .background(Color.readerSurface)
        #if os(macOS)
        .frame(minWidth: 560, idealWidth: 620, minHeight: 460, idealHeight: 540)
        #endif
        .onAppear {
            if isThreadReply {
                focusedField = replyKind == .forward ? .to : .body
            } else {
                focusedField = toText.isEmpty ? .to : (subjectText.isEmpty ? .subject : .body)
            }
        }
        .task { await ContactsDirectory.shared.loadIfAuthorized() }
        .onChange(of: toText) { scheduleAutoSave() }
        .onChange(of: ccText) { scheduleAutoSave() }
        .onChange(of: bccText) { scheduleAutoSave() }
        .onChange(of: subjectText) { scheduleAutoSave() }
        .onChange(of: bodyText) { scheduleAutoSave() }
        .onChange(of: attachments) { scheduleAutoSave() }
        .onDisappear {
            autoSaveTask?.cancel()
            // On iPhone, swiping down the sheet shouldn't silently drop an unsent message.
            if !didFinish && hasUnsavedContent && !isSending && !(isThreadReply && replyKind == .forward) && draftStatus == nil {
                let to = ComposeFormat.parseAddresses(toText)
                let cc = ComposeFormat.parseAddresses(ccText)
                let bcc = ComposeFormat.parseAddresses(bccText)
                let subject = subjectText
                let body = bodyText
                let files = attachments
                let inbox = selectedInboxID
                let existingID = draftID
                let replyCtx = replyContext
                let app = model
                Task {
                    _ = try? await app.saveDraft(
                        inboxID: inbox,
                        draftID: existingID,
                        to: replyCtx != nil ? [] : to,
                        cc: cc,
                        bcc: bcc,
                        subject: subject,
                        body: body,
                        threadID: replyCtx?.threadID,
                        replyToEmailID: replyCtx?.replyToEmailID,
                        attachments: files
                    )
                }
            }
        }
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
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

    private var isCompactIOS: Bool {
        #if os(iOS)
        return sizeClass == .compact
        #else
        return false
        #endif
    }

    private var compactDraftStatus: String? {
        guard let draftStatus else { return nil }
        if draftStatus.hasPrefix("Saving") { return "Saving…" }
        if draftStatus.hasPrefix("Draft saved") { return "Saved" }
        if draftStatus.hasPrefix("Resumed") { return "Draft" }
        return draftStatus
    }

    private var titleBar: some View {
        VStack(spacing: isCompactIOS ? 10 : 0) {
            HStack(spacing: 12) {
                Text(title)
                    #if os(iOS)
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                    #else
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    #endif
                    .fixedSize()

                if !isCompactIOS, let replyContext, replyContext.email != nil {
                    HStack(spacing: 2) {
                        ForEach(ReplyKind.allCases) { option in
                            let active = option == replyKind
                            Button {
                                replyKind = option
                                subjectText = ComposeFormat.prefixedSubject(replyContext.email?.subject, kind: option)
                            } label: {
                                Text(option.title)
                                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                                    .foregroundStyle(active ? .primary : .secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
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
                }

                Spacer(minLength: 8)

                if let status = isCompactIOS ? compactDraftStatus : draftStatus {
                    Text(status)
                        #if os(iOS)
                        .font(.system(.footnote, design: .rounded))
                        #else
                        .font(.system(size: 11.5, design: .rounded))
                        #endif
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        #if os(iOS)
                        .font(.system(size: 13, weight: .bold))
                        .frame(width: 32, height: 32)
                        #else
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                        #endif
                        .foregroundStyle(.secondary)
                        .background(.primary.opacity(colorScheme == .dark ? 0.1 : 0.07), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
            }

            if isCompactIOS, let replyContext, replyContext.email != nil {
                Picker("Reply mode", selection: Binding(
                    get: { replyKind },
                    set: { option in
                        replyKind = option
                        subjectText = ComposeFormat.prefixedSubject(replyContext.email?.subject, kind: option)
                    }
                )) {
                    ForEach(ReplyKind.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
        }
        .padding(.horizontal, isCompactIOS ? 16 : 18)
        .padding(.vertical, isCompactIOS ? 14 : 12)
        .background(.primary.opacity(colorScheme == .dark ? 0.025 : 0.02))
    }

    private var addressFields: some View {
        #if os(iOS)
        let labelFont: Font = .system(.subheadline, design: .rounded, weight: .medium)
        let fieldFont: Font = .body
        let subjectFont: Font = .body.weight(.medium)
        let labelWidth: CGFloat = 60
        let rowVPad: CGFloat = 12
        let rowHPad: CGFloat = 16
        #else
        let labelFont: Font = .system(size: 12, weight: .medium, design: .rounded)
        let fieldFont: Font = .system(size: 12.5)
        let subjectFont: Font = .system(size: 13, weight: .medium)
        let labelWidth: CGFloat = 48
        let rowVPad: CGFloat = 8
        let rowHPad: CGFloat = 18
        #endif

        return VStack(spacing: 0) {
            // From row
            HStack(spacing: 10) {
                Text("From")
                    .font(labelFont)
                    .foregroundStyle(.secondary)
                    .frame(width: labelWidth, alignment: .leading)
                if !isThreadReply, model.inboxes.count > 1, draftID == nil {
                    Picker("From", selection: $selectedInboxID) {
                        ForEach(model.inboxes) { inbox in
                            Text(inbox.displayName == inbox.emailAddress ? inbox.emailAddress : "\(inbox.displayName) <\(inbox.emailAddress)>")
                                .tag(inbox.id)
                        }
                    }
                    .labelsHidden()
                    #if os(macOS)
                    .pickerStyle(.menu)
                    #endif
                } else if let inbox = activeInbox {
                    Text(inbox.displayName == inbox.emailAddress ? inbox.emailAddress : "\(inbox.displayName) <\(inbox.emailAddress)>")
                        .font(fieldFont)
                        .foregroundStyle(.primary.opacity(0.88))
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal, rowHPad)
            .padding(.vertical, rowVPad)

            rowDivider

            // To row (read-only summary for Reply/Reply All since Resend resolves threading recipients; editable for New/Forward)
            if !isThreadReply || replyKind == .forward {
                HStack(spacing: 10) {
                    Text("To")
                        .font(labelFont)
                        .foregroundStyle(.secondary)
                        .frame(width: labelWidth, alignment: .leading)
                    TextField("recipient@example.com", text: $toText)
                        .textFieldStyle(.plain)
                        .font(fieldFont)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        #endif
                        .focused($focusedField, equals: .to)
                    Button(showCcBcc ? "Hide Cc/Bcc" : "Cc/Bcc") {
                        withAnimation(.smooth(duration: 0.18)) { showCcBcc.toggle() }
                    }
                    .buttonStyle(.plain)
                    #if os(iOS)
                    .font(.system(.footnote, design: .rounded, weight: .semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.primary.opacity(colorScheme == .dark ? 0.08 : 0.06), in: Capsule())
                    #else
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    #endif
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, rowHPad)
                .padding(.vertical, rowVPad)
                if focusedField == .to {
                    RecipientSuggestionsStrip(text: $toText, horizontalPadding: rowHPad)
                }
            } else {
                HStack(spacing: 10) {
                    Text("To")
                        .font(labelFont)
                        .foregroundStyle(.secondary)
                        .frame(width: labelWidth, alignment: .leading)
                    Text(replyRecipientPreview)
                        .font(fieldFont)
                        .foregroundStyle(.primary.opacity(0.88))
                        .lineLimit(1)
                    Spacer()
                    Button(showCcBcc ? "Hide Cc/Bcc" : "Cc/Bcc") {
                        withAnimation(.smooth(duration: 0.18)) { showCcBcc.toggle() }
                    }
                    .buttonStyle(.plain)
                    #if os(iOS)
                    .font(.system(.footnote, design: .rounded, weight: .semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.primary.opacity(colorScheme == .dark ? 0.08 : 0.06), in: Capsule())
                    #else
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    #endif
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, rowHPad)
                .padding(.vertical, rowVPad)
            }

            if showCcBcc {
                rowDivider
                HStack(spacing: 10) {
                    Text("Cc")
                        .font(labelFont)
                        .foregroundStyle(.secondary)
                        .frame(width: labelWidth, alignment: .leading)
                    TextField("Add Cc…", text: $ccText)
                        .textFieldStyle(.plain)
                        .font(fieldFont)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        #endif
                        .focused($focusedField, equals: .cc)
                }
                .padding(.horizontal, rowHPad)
                .padding(.vertical, rowVPad)
                if focusedField == .cc {
                    RecipientSuggestionsStrip(text: $ccText, horizontalPadding: rowHPad)
                }

                rowDivider
                HStack(spacing: 10) {
                    Text("Bcc")
                        .font(labelFont)
                        .foregroundStyle(.secondary)
                        .frame(width: labelWidth, alignment: .leading)
                    TextField("Add Bcc…", text: $bccText)
                        .textFieldStyle(.plain)
                        .font(fieldFont)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        #endif
                        .focused($focusedField, equals: .bcc)
                }
                .padding(.horizontal, rowHPad)
                .padding(.vertical, rowVPad)
                if focusedField == .bcc {
                    RecipientSuggestionsStrip(text: $bccText, horizontalPadding: rowHPad)
                }
            }

            if !isThreadReply || replyKind != .forward {
                rowDivider
                HStack(spacing: 10) {
                    Text("Subject")
                        .font(labelFont)
                        .foregroundStyle(.secondary)
                        .frame(width: labelWidth, alignment: .leading)
                    TextField("Subject", text: $subjectText)
                        .textFieldStyle(.plain)
                        .font(subjectFont)
                        .focused($focusedField, equals: .subject)
                }
                .padding(.horizontal, rowHPad)
                .padding(.vertical, rowVPad)
            }
        }
    }

    private var replyRecipientPreview: String {
        guard let email = replyContext?.email else {
            return toText.isEmpty ? "Thread recipients" : toText
        }
        if replyKind == .replyAll {
            let all = ComposeFormat.replyAllRecipients(for: email, myAddress: activeInbox?.emailAddress)
            let names = ([all.primary] + all.cc).map { EmailAddress(parsing: $0).displayName }
            return names.joined(separator: ", ")
        }
        return EmailAddress(parsing: email.replyTo.first ?? email.from).displayName
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(.primary.opacity(colorScheme == .dark ? 0.06 : 0.07))
            .frame(height: 1)
            .padding(.leading, 18)
    }

    private var editorSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .topLeading) {
                if bodyText.isEmpty {
                    Text(replyKind == .forward && isThreadReply ? "Add a note (optional)…" : "Write your message…")
                        #if os(iOS)
                        .font(.body)
                        .padding(.top, 8)
                        .padding(.leading, 5)
                        #else
                        .font(.system(size: 14))
                        .padding(.top, 2)
                        .padding(.leading, 5)
                        #endif
                        .foregroundStyle(.tertiary)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $bodyText)
                    #if os(iOS)
                    .font(.body)
                    #else
                    .font(.system(size: 14))
                    #endif
                    .scrollContentBackground(.hidden)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .focused($focusedField, equals: .body)
            }

            if let email = replyContext?.email {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(replyKind == .forward ? "Forwarding from" : "Replying to") \(email.sender.displayName) · \(email.receivedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                    if !email.snippet.isEmpty {
                        Text("“\(email.snippet)”")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(colorScheme == .dark ? 0.04 : 0.035), in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.primary.opacity(colorScheme == .dark ? 0.07 : 0.07), lineWidth: 0.75)
                }
            }

            if !existingDraftAttachments.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "paperclip")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("\(existingDraftAttachments.count) attachment\(existingDraftAttachments.count == 1 ? "" : "s") already saved on draft")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if !attachments.isEmpty {
                AttachmentChipStrip(attachments: attachments) { id in
                    attachments.removeAll { $0.id == id }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var footerBar: some View {
        #if os(iOS)
        let btnHeight: CGFloat = 38
        let btnFont: Font = .system(.subheadline, design: .rounded, weight: .medium)
        let sendFont: Font = .system(.subheadline, design: .rounded, weight: .semibold)
        let hPad: CGFloat = 16
        #else
        let btnHeight: CGFloat = 28
        let btnFont: Font = .system(size: 12, weight: .medium, design: .rounded)
        let sendFont: Font = .system(size: 12.5, weight: .semibold, design: .rounded)
        let hPad: CGFloat = 18
        #endif

        return HStack(spacing: isCompactIOS ? 10 : 10) {
            Button {
                pickingFiles = true
            } label: {
                Label("Attach", systemImage: "paperclip")
                    .font(btnFont)
                    .foregroundStyle(.primary.opacity(0.88))
                    .padding(.horizontal, isCompactIOS ? 14 : 10)
                    .frame(height: btnHeight)
                    .background(.primary.opacity(colorScheme == .dark ? 0.09 : 0.06), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isSending)

            if !(isThreadReply && replyKind == .forward) {
                Button {
                    saveDraftNow()
                } label: {
                    Text(isSavingDraft ? "Saving…" : (isCompactIOS ? "Save" : "Save Draft"))
                        .font(btnFont)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, isCompactIOS ? 10 : 8)
                        .frame(height: btnHeight)
                }
                .buttonStyle(.plain)
                .disabled(isSending || isSavingDraft || !hasUnsavedContent)
            }

            Spacer(minLength: 6)

            Button("Discard", role: .destructive) {
                discard()
            }
            .buttonStyle(.plain)
            .font(btnFont)
            .foregroundStyle(.secondary)
            .padding(.horizontal, isCompactIOS ? 10 : 8)
            .frame(height: btnHeight)
            .disabled(isSending)

            Button {
                send()
            } label: {
                HStack(spacing: 5) {
                    if isSending {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Send")
                        #if os(macOS)
                        Text("⌘↩").opacity(0.75)
                        #endif
                    }
                }
                .font(sendFont)
                .foregroundStyle(.white)
                .padding(.horizontal, isCompactIOS ? 20 : 16)
                .frame(height: isCompactIOS ? 38 : 30)
                .background(canSend ? Color.accentColor : Color.secondary.opacity(0.4), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .keyboardShortcut(.return, modifiers: .command)
        }
        .padding(.horizontal, hPad)
        .padding(.vertical, 12)
        .background(.primary.opacity(colorScheme == .dark ? 0.03 : 0.025))
    }

    private func scheduleAutoSave() {
        guard !(isThreadReply && replyKind == .forward), hasUnsavedContent else { return }
        autoSaveTask?.cancel()
        autoSaveTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, !isSending else { return }
            await persistDraft(quiet: true)
        }
    }

    private func saveDraftNow() {
        autoSaveTask?.cancel()
        Task {
            await persistDraft(quiet: false)
        }
    }

    private func persistDraft(quiet: Bool) async {
        guard !isSavingDraft else { return }
        isSavingDraft = true
        draftStatus = "Saving draft…"
        defer { isSavingDraft = false }
        let to = ComposeFormat.parseAddresses(toText)
        let cc = ComposeFormat.parseAddresses(ccText)
        let bcc = ComposeFormat.parseAddresses(bccText)
        do {
            let saved = try await model.saveDraft(
                inboxID: selectedInboxID,
                draftID: draftID,
                to: isThreadReply ? [] : to,
                cc: cc,
                bcc: bcc,
                subject: subjectText,
                body: bodyText,
                threadID: replyContext?.threadID,
                replyToEmailID: replyContext?.replyToEmailID,
                attachments: attachments
            )
            draftID = saved.id
            draftStatus = "Draft saved · Resend"
        } catch {
            draftStatus = nil
            if !quiet { errorMessage = "Couldn't save draft. \(error.localizedDescription)" }
        }
    }

    private func discard() {
        didFinish = true
        autoSaveTask?.cancel()
        if let id = draftID {
            Task { await model.deleteDraft(id: id, inboxID: selectedInboxID, quiet: true) }
        }
        dismiss()
    }

    private func send() {
        autoSaveTask?.cancel()
        errorMessage = nil

        let to = ComposeFormat.parseAddresses(toText)
        let cc = ComposeFormat.parseAddresses(ccText)
        let bcc = ComposeFormat.parseAddresses(bccText)
        let checkList = (!isThreadReply || replyKind == .forward ? to : []) + cc + bcc
        let invalid = ComposeFormat.invalidAddresses(in: checkList)
        if !invalid.isEmpty {
            errorMessage = "Check recipient address: \(invalid[0])"
            return
        }

        isSending = true
        Task {
            do {
                if let replyContext {
                    if let emailID = replyContext.replyToEmailID {
                        switch replyKind {
                        case .reply, .replyAll:
                            try await model.sendReply(
                                inboxID: selectedInboxID,
                                threadID: replyContext.threadID,
                                emailID: emailID,
                                draftID: draftID,
                                replyAll: replyKind == .replyAll,
                                cc: cc,
                                bcc: bcc,
                                subject: subjectText.isEmpty ? nil : subjectText,
                                body: bodyText,
                                attachments: attachments
                            )
                        case .forward:
                            try await model.sendForward(
                                inboxID: selectedInboxID,
                                threadID: replyContext.threadID,
                                emailID: emailID,
                                draftID: draftID,
                                to: to,
                                cc: cc,
                                bcc: bcc,
                                body: bodyText,
                                attachments: attachments
                            )
                        }
                    } else if let draftID {
                        // A resumed reply draft without a replyToEmailID sends via Resend's draft endpoint.
                        try await model.sendNewEmail(
                            inboxID: selectedInboxID,
                            draftID: draftID,
                            to: to,
                            cc: cc,
                            bcc: bcc,
                            subject: subjectText,
                            body: bodyText,
                            attachments: attachments
                        )
                    }
                } else {
                    try await model.sendNewEmail(
                        inboxID: selectedInboxID,
                        draftID: draftID,
                        to: to,
                        cc: cc,
                        bcc: bcc,
                        subject: subjectText,
                        body: bodyText,
                        attachments: attachments
                    )
                }
                didFinish = true
                isSending = false
                dismiss()
            } catch {
                isSending = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private func handleFileSelection(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else { return }
        addFiles(urls)
    }

    private func addFiles(_ urls: [URL]) {
        errorMessage = nil
        var runningSize = totalAttachmentBytes
        for url in urls {
            do {
                let item = try OutgoingAttachment.load(from: url)
                if runningSize + item.size > OutgoingAttachment.maxTotalBytes {
                    errorMessage = "Attachments can total at most 25 MB."
                    break
                }
                runningSize += item.size
                attachments.append(item)
            } catch {
                errorMessage = "Couldn't read \(url.lastPathComponent)."
            }
        }
    }
}
