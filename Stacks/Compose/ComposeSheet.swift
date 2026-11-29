import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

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
    #if os(iOS)
    @State private var pickingPhotos = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    #endif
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
            #if os(iOS)
            GeometryReader { geo in
                ScrollView {
                    VStack(spacing: 0) {
                        addressFields
                        Divider()
                        editorSection
                    }
                    .frame(minHeight: geo.size.height, alignment: .top)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            #else
            addressFields
            Divider()
            editorSection
            #endif
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, isCompactIOS ? 16 : 18)
                    .padding(.vertical, 8)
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
        .fileImporter(
            isPresented: $pickingFiles,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            handleFileSelection(result)
        }
        #if os(iOS)
        .photosPicker(
            isPresented: $pickingPhotos,
            selection: $selectedPhotoItems,
            matching: .any(of: [.images, .videos])
        )
        .onChange(of: selectedPhotoItems) { _, items in
            guard !items.isEmpty else { return }
            selectedPhotoItems = []
            Task { await addPhotos(items) }
        }
        #endif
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
                    .lineLimit(1)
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
                        .fixedSize(horizontal: true, vertical: false)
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

    private func fieldLabel(_ text: String, font: Font, minWidth: CGFloat) -> some View {
        Text(text)
            .font(font)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: minWidth, alignment: .leading)
    }

    private var ccBccButton: some View {
        Button {
            withAnimation(.smooth(duration: 0.18)) { showCcBcc.toggle() }
        } label: {
            #if os(iOS)
            HStack(spacing: 3) {
                Text("Cc/Bcc")
                Image(systemName: showCcBcc ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .bold))
            }
            .font(.system(.caption, design: .rounded, weight: .semibold))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(showCcBcc ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                showCcBcc
                    ? Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.12)
                    : Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06),
                in: Capsule()
            )
            #else
            Text(showCcBcc ? "Hide Cc/Bcc" : "Cc/Bcc")
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(.secondary)
            #endif
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
    }

    private var addressFields: some View {
        #if os(iOS)
        let labelFont: Font = .system(.subheadline, design: .rounded, weight: .medium)
        let fieldFont: Font = .body
        let subjectFont: Font = .body.weight(.medium)
        let labelWidth: CGFloat = 66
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
                fieldLabel("From", font: labelFont, minWidth: labelWidth)
                if !isThreadReply, model.inboxes.count > 1, draftID == nil {
                    #if os(iOS)
                    Menu {
                        Picker("From", selection: $selectedInboxID) {
                            ForEach(model.inboxes) { inbox in
                                Text(inbox.displayName == inbox.emailAddress ? inbox.emailAddress : "\(inbox.displayName) <\(inbox.emailAddress)>")
                                    .tag(inbox.id)
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(activeInbox?.emailAddress ?? "")
                                .font(fieldFont)
                                .foregroundStyle(.primary.opacity(0.88))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(.primary)
                    #else
                    Picker("From", selection: $selectedInboxID) {
                        ForEach(model.inboxes) { inbox in
                            Text(inbox.displayName == inbox.emailAddress ? inbox.emailAddress : "\(inbox.displayName) <\(inbox.emailAddress)>")
                                .tag(inbox.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    #endif
                } else if let inbox = activeInbox {
                    Text(isCompactIOS || inbox.displayName == inbox.emailAddress ? inbox.emailAddress : "\(inbox.displayName) <\(inbox.emailAddress)>")
                        .font(fieldFont)
                        .foregroundStyle(.primary.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, rowHPad)
            .padding(.vertical, rowVPad)

            rowDivider

            // To row (read-only summary for Reply/Reply All since Resend resolves threading recipients; editable for New/Forward)
            if !isThreadReply || replyKind == .forward {
                HStack(spacing: 10) {
                    fieldLabel("To", font: labelFont, minWidth: labelWidth)
                    TextField("recipient@example.com", text: $toText)
                        .textFieldStyle(.plain)
                        .font(fieldFont)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        #endif
                        .focused($focusedField, equals: .to)
                    ccBccButton
                }
                .padding(.horizontal, rowHPad)
                .padding(.vertical, rowVPad)
                if focusedField == .to {
                    RecipientSuggestionsStrip(text: $toText, horizontalPadding: rowHPad)
                }
            } else {
                HStack(spacing: 10) {
                    fieldLabel("To", font: labelFont, minWidth: labelWidth)
                    Text(replyRecipientPreview)
                        .font(fieldFont)
                        .foregroundStyle(.primary.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    ccBccButton
                }
                .padding(.horizontal, rowHPad)
                .padding(.vertical, rowVPad)
            }

            if showCcBcc {
                rowDivider
                HStack(spacing: 10) {
                    fieldLabel("Cc", font: labelFont, minWidth: labelWidth)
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
                    fieldLabel("Bcc", font: labelFont, minWidth: labelWidth)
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
                    fieldLabel("Subject", font: labelFont, minWidth: labelWidth)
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
            .padding(.leading, isCompactIOS ? 16 : 18)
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
                    .frame(maxWidth: .infinity, minHeight: 160, maxHeight: .infinity)
                    #else
                    .font(.system(size: 14))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    #endif
                    .scrollContentBackground(.hidden)
                    .focused($focusedField, equals: .body)
            }
            #if os(iOS)
            .frame(maxWidth: .infinity, minHeight: 160, maxHeight: .infinity)
            #endif

            if let email = replyContext?.email {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(replyKind == .forward ? "Forwarding from" : "Replying to") \(email.sender.displayName) · \(email.receivedAt.formatted(date: .abbreviated, time: .shortened))")
                        #if os(iOS)
                        .font(.system(.caption, design: .rounded, weight: .semibold))
                        #else
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        #endif
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !email.snippet.isEmpty {
                        Text("“\(email.snippet)”")
                            #if os(iOS)
                            .font(.footnote)
                            #else
                            .font(.system(size: 12))
                            #endif
                            .foregroundStyle(.tertiary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, isCompactIOS ? 10 : 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(colorScheme == .dark ? 0.04 : 0.035), in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.primary.opacity(colorScheme == .dark ? 0.07 : 0.07), lineWidth: 0.75)
                }
                .padding(.horizontal, isCompactIOS ? 4 : 0)
            }

            if !existingDraftAttachments.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "paperclip")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("\(existingDraftAttachments.count) attachment\(existingDraftAttachments.count == 1 ? "" : "s") already saved on draft")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, isCompactIOS ? 4 : 0)
            }

            if !attachments.isEmpty {
                AttachmentChipStrip(attachments: attachments) { id in
                    attachments.removeAll { $0.id == id }
                }
                .padding(.horizontal, isCompactIOS ? 4 : 0)
            }
        }
        .padding(.horizontal, isCompactIOS ? 12 : 14)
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

        return HStack(spacing: isCompactIOS ? 8 : 10) {
            #if os(iOS)
            Menu {
                Button("Photo Library", systemImage: "photo.on.rectangle") {
                    pickingPhotos = true
                }
                Button("Choose Files", systemImage: "folder") {
                    pickingFiles = true
                }
            } label: {
                attachButtonLabel(btnHeight: btnHeight, btnFont: btnFont)
            }
            .buttonStyle(.plain)
            .disabled(isSending)
            #else
            Button {
                pickingFiles = true
            } label: {
                attachButtonLabel(btnHeight: btnHeight, btnFont: btnFont)
            }
            .buttonStyle(.plain)
            .disabled(isSending)
            #endif

            if !(isThreadReply && replyKind == .forward) {
                Button {
                    saveDraftNow()
                } label: {
                    Text(isSavingDraft ? "Saving…" : (isCompactIOS ? "Save" : "Save Draft"))
                        .font(btnFont)
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .frame(height: btnHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSending || isSavingDraft || !hasUnsavedContent)
            }

            Spacer(minLength: 6)

            Button(role: .destructive) {
                discard()
            } label: {
                Text("Discard")
                    .font(btnFont)
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .frame(height: btnHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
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
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(.white)
                .padding(.horizontal, isCompactIOS ? 18 : 16)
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

    @ViewBuilder
    private func attachButtonLabel(btnHeight: CGFloat, btnFont: Font) -> some View {
        if isCompactIOS {
            Image(systemName: "paperclip")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.primary.opacity(0.88))
                .frame(width: btnHeight, height: btnHeight)
                .background(.primary.opacity(colorScheme == .dark ? 0.09 : 0.06), in: Circle())
                .contentShape(Circle())
                .accessibilityLabel("Attach")
        } else {
            Label("Attach", systemImage: "paperclip")
                .font(btnFont)
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(.primary.opacity(0.88))
                .padding(.horizontal, 10)
                .frame(height: btnHeight)
                .background(.primary.opacity(colorScheme == .dark ? 0.09 : 0.06), in: Capsule())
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

    #if os(iOS)
    private func addPhotos(_ items: [PhotosPickerItem]) async {
        errorMessage = nil
        var runningSize = totalAttachmentBytes
        var nextIndex = attachments.count + 1

        for item in items {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    errorMessage = "Couldn't load one of the selected photos."
                    continue
                }
                if runningSize + data.count > OutgoingAttachment.maxTotalBytes {
                    errorMessage = "Attachments can total at most 25 MB."
                    break
                }
                let type = item.supportedContentTypes.first(where: { $0.preferredFilenameExtension != nil }) ?? .jpeg
                let ext = type.preferredFilenameExtension ?? "jpg"
                let mime = type.preferredMIMEType ?? "image/jpeg"
                let prefix = type.conforms(to: .movie) ? "video" : "photo"
                let attachment = OutgoingAttachment(
                    filename: "\(prefix)-\(nextIndex).\(ext)",
                    contentType: mime,
                    data: data
                )
                runningSize += attachment.size
                nextIndex += 1
                attachments.append(attachment)
            } catch {
                errorMessage = "Couldn't load one of the selected photos."
            }
        }
    }
    #endif
}
