import QuickLook
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Which top-of-email composer is currently open. Only one can be active at a time.
enum ReaderComposer: Equatable {
    case note
    case reminder
}

struct ThreadDetailView: View {
    @Environment(AppModel.self) private var model
    let threadID: String
    /// Set for a popped-out window, which outlives the board's inbox selection.
    var inboxID: String? = nil
    /// False for a page that's only peeking in from the side while you swipe between emails:
    /// it shows the email but doesn't mark it read until you land on it.
    var isActive = true
    /// The note, reminder, archive, spam and trash buttons live in a floating bar (`ThreadPager`)
    /// instead of the header, which then only carries the subject and the lane.
    var actionsInIsland = false
    /// Shared with `ThreadPager` on iOS so the floating island can toggle composers and show
    /// which one is active.
    var externalComposer: Binding<ReaderComposer?>? = nil
    /// On the board, archiving moves on to the next email instead of closing the reader.
    var onArchive: (() -> Void)? = nil
    var onClose: () -> Void
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    @State private var loadedFor: (threadID: String, emails: [ThreadEmail])?
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var localComposer: ReaderComposer?
    @State private var inlineReplyKind: ReplyKind?
    @State private var confirmingUnsubscribe = false
    @State private var isUnsubscribing = false
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme

    private var activeComposer: ReaderComposer? {
        externalComposer?.wrappedValue ?? localComposer
    }

    private func setComposer(_ composer: ReaderComposer?) {
        withAnimation(.spring(duration: 0.28, bounce: 0.08)) {
            if let externalComposer {
                externalComposer.wrappedValue = composer
            } else {
                localComposer = composer
            }
        }
    }

    private func toggleComposer(_ composer: ReaderComposer) {
        setComposer(activeComposer == composer ? nil : composer)
    }

    private var addingNoteBinding: Binding<Bool> {
        Binding(
            get: { activeComposer == .note },
            set: { open in
                if open {
                    setComposer(.note)
                } else if activeComposer == .note {
                    setComposer(nil)
                }
            }
        )
    }

    private var addingReminderBinding: Binding<Bool> {
        Binding(
            get: { activeComposer == .reminder },
            set: { open in
                if open {
                    setComposer(.reminder)
                } else if activeComposer == .reminder {
                    setComposer(nil)
                }
            }
        )
    }

    /// Available synchronously on frame 1 when messages are prefetched in memory, so opening
    /// the reader slides in with full message cards immediately instead of flashing a spinner.
    private var emails: [ThreadEmail] {
        if loadedFor?.threadID == threadID { return loadedFor?.emails ?? [] }
        return model.readyEmails(in: threadID, inboxID: inboxID) ?? []
    }
    #if os(iOS)
    private static let topID = "top"

    private func showTop(_ proxy: ScrollViewProxy) {
        Task {
            for delay in [0, 250, 600] {
                try? await Task.sleep(for: .milliseconds(delay))
                withAnimation(.smooth(duration: 0.3)) { proxy.scrollTo(Self.topID, anchor: .top) }
            }
        }
    }
    #endif

    private var laneInfo: ColumnInfo? {
        thread.map { ColumnInfo(column: model.column(of: $0), model: model) }
    }

    private var laneColor: Color { laneInfo?.color ?? .secondary }

    /// The concrete Resend inbox that owns this thread (works in both single-inbox and All Inboxes mode).
    private var resolvedInboxID: String? { inboxID ?? model.inboxID(for: threadID) }

    var body: some View {
        Group {
            #if os(iOS)
            // On a phone the subject, buttons and notes scroll away with the email, so the
            // email gets the whole screen instead of what's left under a fixed header.
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) { everything }
                        .id(Self.topID)
                }
                // Room for the floating action bar, so the end of the email isn't under it.
                .contentMargins(.bottom, actionsInIsland ? 88 : 0, for: .scrollContent)
                .scrollDismissesKeyboard(.interactively)
                // The note and reminder editors open at the top, wherever you've scrolled to.
                // Go there once the editor is in place; before that, the keyboard coming up
                // can leave the view parked halfway down the email.
                .onChange(of: activeComposer) { _, composer in
                    if composer != nil { showTop(proxy) }
                }
            }
            #else
            VStack(alignment: .leading, spacing: 0) { everything }
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            #endif
        }
        .background(Color.readerSurface)
        .task(id: threadID) { await load() }
        .onChange(of: isActive) { _, active in
            if active, !isLoading { Task { await model.setRead(true, threadID: threadID, byUser: false) } }
        }
        .task(id: isActive ? listEmail?.id : nil) {
            if isActive, let listEmail { await model.findUnsubscribe(for: listEmail, threadID: threadID) }
        }
        #if os(macOS)
        // ⇧⌘O still pops the email out; ⇧⌘U triggers on-demand summarization.
        .background {
            Group {
                if inboxID == nil, let current = resolvedInboxID {
                    Button("Open in New Window") {
                        openWindow(value: ThreadRef(inboxID: current, threadID: threadID))
                        onClose()
                    }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                }
                if !emails.isEmpty {
                    Button("Summarize Email") {
                        toggleSummarize()
                    }
                    .keyboardShortcut("u", modifiers: [.command, .shift])
                }
            }
            .hidden()
        }
        #endif
        .onChange(of: threadID) {
            localComposer = nil
            inlineReplyKind = nil
        }
        .onChange(of: model.noteRequest, initial: true) { _, request in
            if request == threadID {
                setComposer(.note)
                model.noteRequest = nil
            }
        }
        .onChange(of: model.reminderRequest, initial: true) { _, request in
            if request == threadID {
                setComposer(.reminder)
                model.reminderRequest = nil
            }
        }
        .onChange(of: model.replyRequest, initial: true) { _, request in
            if let request, request.threadID == threadID {
                model.replyRequest = nil
                startReply(request.kind)
            }
        }
        .onChange(of: model.threadReloadToken[threadID]) { _, token in
            if token != nil {
                Task { await load(forceRefresh: true) }
            }
        }
    }

    @ViewBuilder
    private var everything: some View {
        header
        Rectangle()
            .fill(.primary.opacity(colorScheme == .dark ? 0.07 : 0.08))
            .frame(height: 1)
        if inboxID == nil || inboxID == model.selectedInboxID || model.isUnified {
            NotesPanel(threadID: threadID, isAdding: addingNoteBinding)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
        if let actionInbox = resolvedInboxID {
            ActionPanel(threadID: threadID, inboxID: actionInbox, isActive: isActive, isAdding: addingReminderBinding)
                .transition(.move(edge: .top).combined(with: .opacity))
        }

        if isSummarizing || activeSummary != nil || summaryError != nil {
            ThreadSummaryCard(
                summary: activeSummary,
                isLoading: isSummarizing,
                error: summaryError,
                onChangeStyle: { style in
                    Task { await model.summarize(threadID: threadID, emails: emails, style: style, force: true) }
                },
                onRetry: {
                    Task { await model.summarize(threadID: threadID, emails: emails, force: true) }
                },
                onDismiss: {
                    withAnimation(.spring(duration: 0.25, bounce: 0.05)) {
                        model.dismissSummary(for: threadID)
                    }
                }
            )
            .padding(.horizontal, Self.headerHorizontalPadding)
            .padding(.top, 12)
            .transition(.move(edge: .top).combined(with: .opacity))
        }

        if emails.isEmpty && isLoading {
            ProgressView().frame(maxWidth: .infinity, minHeight: 240, maxHeight: .infinity)
        } else if emails.isEmpty, let loadError {
            ContentUnavailableView("Couldn't load this thread", systemImage: "exclamationmark.triangle", description: Text(loadError))
        } else {
            messages
        }
    }

    private var thread: ThreadSummary? { model.thread(threadID) }

    private var activeSummary: ThreadSummaryResult? {
        model.summary(for: threadID, emails: emails)
    }

    private var isSummarizing: Bool {
        model.summarizingThreads.contains(threadID)
    }

    private var summaryError: String? {
        model.summaryErrors[threadID]
    }

    private func toggleSummarize(style: SummaryStyle? = nil) {
        guard !emails.isEmpty else { return }
        if style == nil, activeSummary != nil, !isSummarizing {
            withAnimation(.spring(duration: 0.25, bounce: 0.05)) {
                model.dismissSummary(for: threadID)
            }
            return
        }
        withAnimation(.spring(duration: 0.28, bounce: 0.08)) {
            Task { await model.summarize(threadID: threadID, emails: emails, style: style, force: style != nil) }
        }
    }

    /// After trashing or marking as spam from the reader's own buttons, there's nothing left to show.
    private func leave(_ work: @escaping () async -> Void) {
        Task { await work() }
        onClose()
    }

    private func archiveThis() {
        if let onArchive {
            onArchive()
        } else {
            leave { await model.archive(threadID: threadID) }
        }
    }

    /// The email whose mailing list the Unsubscribe button acts on: the latest one received.
    private var listEmail: ThreadEmail? { emails.last { $0.direction == "inbound" } }

    /// The message replies and forwards target: the latest inbound message, or the newest email.
    private var replyTargetEmail: ThreadEmail? { listEmail ?? emails.last }

    private func startReply(_ kind: ReplyKind) {
        guard let target = replyTargetEmail, let activeInbox = resolvedInboxID else { return }
        #if os(macOS)
        withAnimation(.spring(duration: 0.28, bounce: 0.08)) {
            inlineReplyKind = kind
        }
        #else
        model.composeRequest = .threadReply(.init(
            inboxID: activeInbox,
            threadID: threadID,
            email: target,
            kind: kind,
            to: "",
            cc: "",
            bcc: "",
            subject: ComposeFormat.prefixedSubject(target.subject, kind: kind),
            body: "",
            attachments: [],
            draftID: nil
        ))
        #endif
    }

    @ViewBuilder
    private var unsubscribeButton: some View {
        if let email = listEmail, let option = model.unsubscribeOptions[email.id] {
            let sender = email.sender.displayName
            if model.unsubscribedSenders.contains(email.sender.address.lowercased()) {
                Label("Unsubscribed", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.green)
                    .transition(.scale.combined(with: .opacity))
            } else {
                #if os(macOS)
                ReaderPillButton("Unsubscribe", systemImage: "bell.slash") {
                    confirmingUnsubscribe = true
                }
                .disabled(isUnsubscribing)
                .help("Leave this mailing list, the way \(sender) asks mail apps to")
                .confirmationDialog("Unsubscribe from \(sender)?", isPresented: $confirmingUnsubscribe) {
                    unsubscribeConfirmActions(email: email)
                } message: {
                    unsubscribeMessage(sender: sender, method: option.method)
                }
                #else
                Button("Unsubscribe", systemImage: "bell.slash") { confirmingUnsubscribe = true }
                    .disabled(isUnsubscribing)
                    .help("Leave this mailing list, the way \(sender) asks mail apps to")
                    .confirmationDialog("Unsubscribe from \(sender)?", isPresented: $confirmingUnsubscribe) {
                        unsubscribeConfirmActions(email: email)
                    } message: {
                        unsubscribeMessage(sender: sender, method: option.method)
                    }
                #endif
            }
        }
    }

    @ViewBuilder
    private func unsubscribeConfirmActions(email: ThreadEmail) -> some View {
        Button("Unsubscribe") {
            isUnsubscribing = true
            Task {
                let next = await model.unsubscribe(from: email)
                isUnsubscribing = false
                if let next { openURL(next) }
            }
        }
    }

    @ViewBuilder
    private func unsubscribeMessage(sender: String, method: UnsubscribeOption.Method) -> some View {
        switch method {
        case .oneClick: Text("Stacks tells \(sender) to stop. Nothing else to do.")
        case .web: Text("This opens \(sender)'s unsubscribe page in your browser to finish.")
        case .mail: Text("\(sender) unsubscribes you by email. This starts that message in your mail app.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Text(thread?.subject ?? emails.last?.subject ?? "(no subject)")
                    #if os(iOS)
                    .font(.system(.title3, weight: .bold))
                    #else
                    .font(.system(size: 18, weight: .semibold))
                    #endif
                    .lineSpacing(3)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                ReaderCloseButton(action: onClose)
            }

            if let thread {
                // Keep metadata badges and action buttons on one row when there is room; when a
                // thread has extra badges (merged, archived, inbox badge, unsubscribe) or the
                // drawer is narrower, drop actions cleanly onto a second row so nothing clips or
                // pushes the reader content off-center.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Self.buttonSpacing) {
                        metadataChips(for: thread)
                        Spacer(minLength: 10)
                        actionButtons(for: thread)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: Self.buttonSpacing) {
                            metadataChips(for: thread)
                            Spacer(minLength: 0)
                        }
                        HStack(spacing: Self.buttonSpacing) {
                            actionButtons(for: thread)
                            Spacer(minLength: 0)
                        }
                    }
                }
                #if os(iOS)
                // A phone has no room for five labelled buttons in a row; the icons are standard ones.
                .labelStyle(.iconOnly)
                .font(.body)
                #endif
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Self.headerHorizontalPadding)
        .padding(.vertical, Self.headerPadding)
        .background(alignment: .top) {
            // Subtle pool of the lane's light behind the reader header, matching LaneColumn.
            EllipticalGradient(
                colors: [laneColor.opacity(colorScheme == .dark ? 0.2 : 0.1), laneColor.opacity(0)],
                center: UnitPoint(x: 0.22, y: 0),
                startRadiusFraction: 0,
                endRadiusFraction: 0.72
            )
            .allowsHitTesting(false)
        }
        .clipped()
    }

    @ViewBuilder
    private func metadataChips(for thread: ThreadSummary) -> some View {
        if let info = laneInfo {
            Menu {
                ThreadMenu(thread: thread, inboxID: resolvedInboxID)
            } label: {
                HStack(spacing: 6) {
                    GlowDot(color: info.color, size: 7)
                    Text(info.title)
                        #if os(iOS)
                        .font(.system(.subheadline, design: .rounded, weight: .semibold))
                        #else
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        #endif
                        .fixedSize()
                    Image(systemName: "chevron.down")
                        #if os(iOS)
                        .font(.system(size: 10, weight: .bold))
                        #else
                        .font(.system(size: 8.5, weight: .bold))
                        #endif
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.primary)
                #if os(iOS)
                .padding(.horizontal, 12)
                .frame(height: 32)
                #else
                .padding(.horizontal, 10)
                .frame(height: 26)
                #endif
                .background(info.color.opacity(colorScheme == .dark ? 0.17 : 0.14), in: Capsule())
                .overlay {
                    Capsule().strokeBorder(info.color.opacity(colorScheme == .dark ? 0.36 : 0.3), lineWidth: 0.75)
                }
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            #endif
            .fixedSize()
        }

        if let badge = model.inboxBadge(for: resolvedInboxID) {
            InboxBadge(
                label: badge.label,
                colorHex: badge.colorHex,
                fullAddress: model.inbox(for: threadID)?.emailAddress
            )
        }

        if emails.count > 1 {
            Text("\(emails.count) messages")
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize()
        }

        let merged = model.mergeCount(for: threadID)
        if merged > 1 {
            Menu {
                Button("Unmerge", systemImage: "arrow.triangle.branch") { model.unmerge(threadID: threadID) }
            } label: {
                Label("\(merged) merged", systemImage: "arrow.triangle.merge")
                    .font(.system(.caption, design: .rounded, weight: .semibold))
                    // Keeps its count where the row's other buttons shrink to icons.
                    .labelStyle(.titleAndIcon)
            }
            .fixedSize()
            .help("\(merged) threads shown as one conversation")
        }

        if thread.folder != .inbox {
            let folderColor: Color = switch thread.folder {
            case .archive: .indigo
            case .spam: .orange
            case .sent: .blue
            default: .red
            }
            Label(thread.folder == .archive ? "Archived" : thread.folder.title, systemImage: thread.folder.systemImage)
                .font(.system(.caption, design: .rounded, weight: .semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(folderColor.opacity(0.22), in: Capsule())
                .fixedSize()
            if thread.folder == .spam, model.decisions[threadID]?.isSpam == true {
                Text("Moved here by the sorter")
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .help(model.decisions[threadID]?.reason ?? "")
            }
        }
    }

    @ViewBuilder
    private func actionButtons(for thread: ThreadSummary) -> some View {
        #if os(macOS)
        if replyTargetEmail != nil, resolvedInboxID != nil {
            ReaderPillButton("Reply", systemImage: "arrowshape.turn.up.left", emphasized: inlineReplyKind != nil) {
                startReply(.reply)
            }
            .help("Reply (R). Right-click for Reply All or Forward.")
            .contextMenu {
                Button("Reply", systemImage: "arrowshape.turn.up.left") { startReply(.reply) }
                Button("Reply All", systemImage: "arrowshape.turn.up.left.2") { startReply(.replyAll) }
                Button("Forward", systemImage: "arrowshape.turn.up.right") { startReply(.forward) }
            }

            ReaderPillButton("Forward", systemImage: "arrowshape.turn.up.right") {
                startReply(.forward)
            }
            .help("Forward (F)")
        }

        if !emails.isEmpty {
            ReaderPillButton(
                isSummarizing ? "Summarizing…" : "Summarize",
                systemImage: "sparkles",
                emphasized: activeSummary != nil || isSummarizing
            ) {
                toggleSummarize()
            }
            .disabled(isSummarizing)
            .help("Summarize this email on demand (⇧⌘U). Right-click to pick a format.")
            .contextMenu {
                ForEach(SummaryStyle.allCases) { style in
                    Button(style.title, systemImage: style == model.summaryStyle ? "checkmark" : "sparkles") {
                        toggleSummarize(style: style)
                    }
                }
            }
        }

        if !actionsInIsland {
            ReaderPillButton("Note", systemImage: "note.text.badge.plus", emphasized: activeComposer == .note) {
                toggleComposer(.note)
            }
            .help("Add a private note, with files if you like")

            if resolvedInboxID != nil {
                ReaderPillButton("To-Do", systemImage: "bell.badge", emphasized: activeComposer == .reminder) {
                    toggleComposer(.reminder)
                }
                .help("Set a reminder or calendar event for this email")
            }
        }

        unsubscribeButton

        if thread.folder != .inbox && thread.folder != .sent {
            ReaderPillButton(
                thread.folder == .spam ? "Not Spam" : "Move to Inbox",
                systemImage: "tray.and.arrow.down",
                emphasized: true
            ) {
                Task { await model.unarchive(thread) }
            }
            .help(thread.folder == .spam
                  ? "Put this back on the board and never treat this sender as spam"
                  : "Put this back on the board")
        } else if !actionsInIsland {
            ReaderIconButton("Mark as Spam", systemImage: "xmark.bin") {
                leave { await model.markSpam(threadID: threadID) }
            }
            .help("Mark as Spam (!)")

            ReaderPillButton("Archive", systemImage: "archivebox", emphasized: true, action: archiveThis)
                .help("Archive (E). Right-click to delete instead.")
                .contextMenu {
                    Button("Move to Trash", systemImage: "trash", role: .destructive) {
                        leave { await model.trash(threadID: threadID) }
                    }
                }
        }
        #else
        if !emails.isEmpty {
            Button {
                toggleSummarize()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 12, weight: .semibold))
                    Text(isSummarizing ? "Summarizing…" : "Summarize")
                        .font(.system(.subheadline, design: .rounded, weight: .semibold))
                        .fixedSize()
                }
                .foregroundStyle(activeSummary != nil || isSummarizing ? Color.accentColor : .primary)
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(
                    (activeSummary != nil || isSummarizing ? Color.accentColor : Color.primary)
                        .opacity(colorScheme == .dark ? 0.16 : 0.09),
                    in: Capsule()
                )
                .overlay {
                    Capsule().strokeBorder(
                        (activeSummary != nil || isSummarizing ? Color.accentColor : Color.primary)
                            .opacity(colorScheme == .dark ? 0.34 : 0.16),
                        lineWidth: 0.75
                    )
                }
            }
            .buttonStyle(.plain)
            .labelStyle(.titleAndIcon)
            .disabled(isSummarizing)
            .fixedSize()
            .contextMenu {
                ForEach(SummaryStyle.allCases) { style in
                    Button(style.title, systemImage: style == model.summaryStyle ? "checkmark" : "sparkles") {
                        toggleSummarize(style: style)
                    }
                }
            }
        }

        if !actionsInIsland, replyTargetEmail != nil, resolvedInboxID != nil {
            Menu {
                Button("Reply", systemImage: "arrowshape.turn.up.left") { startReply(.reply) }
                Button("Reply All", systemImage: "arrowshape.turn.up.left.2") { startReply(.replyAll) }
                Button("Forward", systemImage: "arrowshape.turn.up.right") { startReply(.forward) }
            } label: {
                Label("Reply", systemImage: "arrowshape.turn.up.left")
            } primaryAction: {
                startReply(.reply)
            }
        }

        if !actionsInIsland {
            Button("Add Note", systemImage: activeComposer == .note ? "note.text" : "note.text.badge.plus") {
                toggleComposer(.note)
            }
            .tint(activeComposer == .note ? .orange : nil)
            .help("Add a private note, with files if you like")

            if resolvedInboxID != nil {
                Button("Add To-Do", systemImage: activeComposer == .reminder ? "bell.badge.fill" : "bell.badge") {
                    toggleComposer(.reminder)
                }
                .tint(activeComposer == .reminder ? .purple : nil)
                .help("Set a reminder or calendar event for this email")
            }
        }

        unsubscribeButton

        if thread.folder != .inbox && thread.folder != .sent {
            Button(thread.folder == .spam ? "Not Spam" : "Move to Inbox", systemImage: "tray.and.arrow.down") {
                Task { await model.unarchive(thread) }
            }
        } else if !actionsInIsland {
            Button("Mark as Spam", systemImage: "xmark.bin") {
                leave { await model.markSpam(threadID: threadID) }
            }
            .labelStyle(.iconOnly)

            // Tap archives; touch and hold offers Delete.
            Menu {
                Button("Move to Trash", systemImage: "trash", role: .destructive) {
                    leave { await model.trash(threadID: threadID) }
                }
            } label: {
                Label("Archive", systemImage: "archivebox")
            } primaryAction: {
                archiveThis()
            }
        }
        #endif
    }

    #if os(iOS)
    private static let buttonSpacing: CGFloat = 16
    private static let headerPadding: CGFloat = 12
    private static let headerHorizontalPadding: CGFloat = 16
    #else
    private static let buttonSpacing: CGFloat = 7
    private static let headerPadding: CGFloat = 16
    private static let headerHorizontalPadding: CGFloat = 20
    #endif

    @ViewBuilder
    private var messages: some View {
        let merged = model.mergeCount(for: threadID) > 1
        // Merged threads (or a thread whose subject changed) need each email's subject shown.
        let showSubjects = merged || Set(emails.map { Self.baseSubject($0.subject) }).count > 1
        let ordered = Array(emails.reversed())

        #if os(iOS)
        // The reader itself scrolls here, so each email is laid out at its full height.
        VStack(spacing: 10) {
            ForEach(Array(ordered.enumerated()), id: \.element.id) { index, email in
                MessageView(
                    email: email,
                    stacked: true,
                    showSubject: showSubjects && emails.count > 1,
                    accentColor: laneColor,
                    isLatest: index == 0,
                    carded: true,
                    isActive: isActive
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        #else
        if ordered.count > 1 || inlineReplyKind != nil {
            // A conversation or an active inline reply: every email in its own elevated card,
            // newest first, with the Lane-Light reply card anchored directly beneath the latest card.
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 12) {
                        ForEach(Array(ordered.enumerated()), id: \.element.id) { index, email in
                            MessageView(
                                email: email,
                                threadID: threadID,
                                inboxID: resolvedInboxID,
                                stacked: true,
                                showSubject: showSubjects,
                                accentColor: laneColor,
                                isLatest: index == 0,
                                carded: true
                            )

                            if index == 0,
                               let replyKind = inlineReplyKind,
                               let target = replyTargetEmail,
                               let activeInbox = resolvedInboxID {
                                InlineReplyCard(
                                    inboxID: activeInbox,
                                    threadID: threadID,
                                    targetEmail: target,
                                    laneColor: laneColor,
                                    initialKind: replyKind,
                                    onPopOut: { seed in
                                        inlineReplyKind = nil
                                        model.composeRequest = .threadReply(seed)
                                    },
                                    onDismiss: {
                                        withAnimation(.smooth(duration: 0.2)) { inlineReplyKind = nil }
                                    },
                                    onSent: {
                                        withAnimation(.smooth(duration: 0.2)) { inlineReplyKind = nil }
                                    }
                                )
                                .id("inline-reply-card")
                                .transition(.move(edge: .top).combined(with: .opacity))
                            }
                        }
                    }
                    .padding(14)
                }
                .onChange(of: inlineReplyKind, initial: true) { _, kind in
                    guard kind != nil else { return }
                    Task {
                        try? await Task.sleep(for: .milliseconds(80))
                        withAnimation(.smooth(duration: 0.25)) {
                            proxy.scrollTo("inline-reply-card", anchor: .center)
                        }
                    }
                }
            }
        } else if let email = emails.first {
            // No `.id`: the same web view is reused from one email to the next, which is far
            // quicker than building a new one. `MessageView` keys its own state by email.
            MessageView(
                email: email,
                threadID: threadID,
                inboxID: resolvedInboxID,
                showSubject: showSubjects,
                accentColor: laneColor,
                isLatest: true,
                carded: true
            )
            .padding(14)
        }
        #endif
    }

    /// The subject without reply/forward prefixes, so "Re: Lunch" and "Lunch" count as the same.
    private static func baseSubject(_ subject: String?) -> String {
        (subject ?? "")
            .replacing(#/(?i)^\s*((re|fwd?|aw|sv)\s*:\s*)+/#, with: "")
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
    }

    private func load(forceRefresh: Bool = false) async {
        loadError = nil
        // Usually the messages are already in memory (they're fetched ahead of time), so the
        // email appears at once with no spinner.
        if !forceRefresh, let ready = model.readyEmails(in: threadID, inboxID: inboxID) {
            loadedFor = (threadID, ready)
            isLoading = false
            if isActive { await model.setRead(true, threadID: threadID, byUser: false) }
            return
        }
        if !forceRefresh { isLoading = emails.isEmpty }
        do {
            let fetched = try await model.emails(in: threadID, inboxID: inboxID, forceRefresh: forceRefresh)
            loadedFor = (threadID, fetched)
            isLoading = false
            if fetched.isEmpty {
                loadError = "This message could not be found. It may have been deleted."
            } else if isActive {
                await model.setRead(true, threadID: threadID, byUser: false)
            }
        } catch is CancellationError {
            return
        } catch {
            loadError = error.localizedDescription
            isLoading = false
        }
    }
}

#if os(macOS)
/// A thread in its own window.
struct ThreadWindow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let ref: ThreadRef

    var body: some View {
        ThreadDetailView(threadID: ref.threadID, inboxID: ref.inboxID) { dismiss() }
            .overlay(alignment: .bottom) {
                StatusToastOverlay(message: model.statusToast)
            }
            .task(id: ref) {
                await model.ensureThreadSummaryLoaded(inboxID: ref.inboxID, threadID: ref.threadID)
            }
            .navigationTitle(model.thread(ref.threadID)?.subject ?? "Email")
            .frame(minWidth: 480, minHeight: 360)
    }
}
#endif

// MARK: - Reader controls

struct ReaderCloseButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                #if os(iOS)
                .font(.system(size: 13, weight: .bold))
                .frame(width: 32, height: 32)
                #else
                .font(.system(size: 11, weight: .bold))
                .frame(width: 26, height: 26)
                #endif
                .foregroundStyle(hovering ? .primary : .secondary)
                .background(.primary.opacity(hovering ? 0.14 : 0.08), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.18), value: hovering)
        .help("Close (Esc)")
        .accessibilityLabel("Close")
    }
}

#if os(macOS)
private struct ReaderPillButton: View {
    let title: String
    let systemImage: String
    var emphasized = false
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    init(_ title: String, systemImage: String, emphasized: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.emphasized = emphasized
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.system(size: 12, weight: emphasized ? .semibold : .medium, design: .rounded))
                    .fixedSize()
            }
            .foregroundStyle(emphasized || hovering ? .primary : .secondary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(fill, in: Capsule())
            .overlay {
                Capsule().strokeBorder(border, lineWidth: 0.75)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.18), value: hovering)
    }

    private var fill: Color {
        if emphasized {
            return .primary.opacity(hovering ? (colorScheme == .dark ? 0.18 : 0.13) : (colorScheme == .dark ? 0.11 : 0.08))
        }
        return .primary.opacity(hovering ? (colorScheme == .dark ? 0.11 : 0.08) : (colorScheme == .dark ? 0.05 : 0.04))
    }

    private var border: Color {
        if emphasized { return .primary.opacity(hovering ? 0.24 : 0.15) }
        return .primary.opacity(hovering ? 0.16 : 0.09)
    }
}

private struct ReaderIconButton: View {
    let label: String
    let systemImage: String
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    init(_ label: String, systemImage: String, action: @escaping () -> Void) {
        self.label = label
        self.systemImage = systemImage
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(hovering ? .primary : .secondary)
                .frame(width: 26, height: 26)
                .background(.primary.opacity(hovering ? (colorScheme == .dark ? 0.11 : 0.08) : (colorScheme == .dark ? 0.05 : 0.04)), in: Circle())
                .overlay {
                    Circle().strokeBorder(.primary.opacity(hovering ? 0.16 : 0.09), lineWidth: 0.75)
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.18), value: hovering)
        .accessibilityLabel(label)
    }
}
#endif

// MARK: - Message card

struct MessageView: View {
    @Environment(AppModel.self) private var model
    let email: ThreadEmail
    /// Present for Resend messages (omitted for local iCloud Archive messages).
    var threadID: String? = nil
    var inboxID: String? = nil
    /// One of several emails shown in full in a scrolling list: sized to its content, with its
    /// own subject shown (merged threads have different subjects).
    var stacked = false
    var showSubject = false
    /// The thread's lane color, used to tint the latest sender's monogram.
    var accentColor: Color = .secondary
    /// The newest email in the conversation sits slightly higher in contrast than earlier ones.
    var isLatest = true
    /// Wraps the message in a rounded elevated card.
    var carded = false
    /// False while peeking as a neighbor page in `ThreadPager`; defer network image fetches until active.
    var isActive = true
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @State private var webHeight: CGFloat = 120
    /// The loaded images, and which email they belong to (this view is reused across emails).
    @State private var imageLoadFor: (id: String, outcome: PrivateImageLoader.Outcome)?
    @State private var isLoadingImages = false
    @State private var isSigningInProxy = false
    @State private var proxySignInError: String?
    @State private var smartDarkOverride: Bool?
    @State private var previewURL: URL?
    @State private var loadingAttachmentID: String?
    @State private var attachmentError: String?
    @AppStorage("smartDarkEmails") private var smartDarkDefault = true
    @AppStorage("readerTextScale") private var readerScale = 1.0
    @AppStorage("autoLoadImages") private var autoLoadImages = true
    @Environment(\.colorScheme) private var colorScheme

    private var smartDark: Bool { smartDarkOverride ?? smartDarkDefault }

    private var senderInitial: String {
        let name = email.sender.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.first.map { String($0).uppercased() } ?? "?"
    }

    var body: some View {
        // Images loaded earlier this run are used from the first frame, so the email doesn't
        // draw once without them and again with.
        let imageLoad = storedImageLoad ?? (autoLoadImages ? PrivateImageLoader.remembered(key: email.id) : nil)
        let facts = email.html.map { EmailDocument.facts(for: $0, key: email.id) }

        let messageContent = VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if showSubject {
                    Text(email.subject?.isEmpty == false ? email.subject! : "(no subject)")
                        .font(.system(.headline, weight: .semibold))
                        .padding(.bottom, 2)
                }

                HStack(alignment: .center, spacing: 10) {
                    // Sender monogram
                    Text(senderInitial)
                        #if os(iOS)
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .frame(width: 34, height: 34)
                        #else
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .frame(width: 28, height: 28)
                        #endif
                        .foregroundStyle(isLatest ? accentColor : .secondary)
                        .background(
                            isLatest
                                ? accentColor.opacity(colorScheme == .dark ? 0.18 : 0.14)
                                : Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06),
                            in: Circle()
                        )
                        .overlay {
                            Circle().strokeBorder(
                                isLatest ? accentColor.opacity(0.32) : Color.primary.opacity(0.08),
                                lineWidth: 0.75
                            )
                        }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            #if os(iOS)
                            Text(email.sender.displayName)
                                .font(.system(.callout, design: .rounded, weight: .semibold))
                                .lineLimit(1)
                            #else
                            Text(email.sender.displayName)
                                .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                                .lineLimit(1)
                            if email.sender.name != nil {
                                Text(email.sender.address)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            #endif
                            Spacer(minLength: 8)
                            #if os(iOS)
                            Text(email.receivedAt.mailboxStyle)
                                .font(.system(.footnote, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .fixedSize()
                            #else
                            Text(email.receivedAt.formatted(date: .abbreviated, time: .shortened))
                                .font(.system(.caption, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .fixedSize()
                            #endif
                            if let imageLoad {
                                Image(systemName: imageLoad.viaProxy ? "checkmark.shield" : "photo")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .help(loadedSummary(imageLoad))
                            }
                            if colorScheme == .dark, facts?.appearance == .paper {
                                Button {
                                    smartDarkOverride = !smartDark
                                } label: {
                                    Image(systemName: smartDark ? "sun.max" : "moon")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                                .help(smartDark ? "Show this email's original colors" : "Recolor this email for Dark Mode")
                            }
                            #if os(macOS)
                            if let threadID, let inboxID {
                                Menu {
                                    Button("Copy Email ID", systemImage: "doc.on.doc") {
                                        model.copyEmailID(email.id)
                                    }
                                    Button("View Original Headers…", systemImage: "doc.text.magnifyingglass") {
                                        openWindow(value: OriginalEmailRef(
                                            inboxID: inboxID,
                                            threadID: threadID,
                                            emailID: email.id,
                                            subject: email.subject
                                        ))
                                    }
                                } label: {
                                    Image(systemName: "ellipsis")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 20, height: 18)
                                        .contentShape(Rectangle())
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .fixedSize()
                                .help("Copy email ID or view original headers")
                            }
                            #endif
                        }

                        HStack(spacing: 8) {
                            #if os(iOS)
                            if email.sender.name != nil {
                                Text(email.sender.address)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            #endif
                            if !email.to.isEmpty {
                                Text("To \(email.to.joined(separator: ", "))")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }

                if !email.attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(email.attachments, id: \.id) { attachment in
                                AttachmentChipButton(
                                    attachment: attachment,
                                    isLoading: loadingAttachmentID == attachment.id,
                                    onPreview: { preview(attachment) },
                                    onSaveCopy: { saveCopy(attachment) },
                                    onCopyText: VisionTextExtractor.supportsOCR(filename: attachment.filename)
                                        ? { copyAttachmentText(attachment) }
                                        : nil
                                )
                            }
                        }
                    }
                    .padding(.leading, 38)
                    .padding(.top, 2)

                    if let attachmentError {
                        Text(attachmentError)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(.leading, 38)
                    }
                }
            }
            .textSelection(.enabled)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            #if os(macOS)
            .contextMenu {
                if let threadID, let inboxID {
                    Button("Copy Email ID", systemImage: "doc.on.doc") {
                        model.copyEmailID(email.id)
                    }
                    Button("View Original Headers…", systemImage: "doc.text.magnifyingglass") {
                        openWindow(value: OriginalEmailRef(
                            inboxID: inboxID,
                            threadID: threadID,
                            emailID: email.id,
                            subject: email.subject
                        ))
                    }
                }
            }
            #endif

            Rectangle()
                .fill(.primary.opacity(colorScheme == .dark ? 0.055 : 0.06))
                .frame(height: 1)

            if let otp = model.otpCode(for: email) {
                otpBanner(otp)
            }

            if let html = email.html, !html.isEmpty, let facts {
                if imageLoad == nil, facts.hasRemoteContent {
                    imageBanner(html)
                } else {
                    #if os(macOS)
                    if imageLoad?.proxyAuthRequired == true {
                        proxyAuthBanner(html)
                    }
                    #endif
                }

                let paper = facts.appearance == .paper
                let recolored = paper && smartDark && colorScheme == .dark
                EmailWebView(html: imageLoad?.html ?? html, appearance: facts.appearance, allowRemoteContent: false, smartDark: smartDark, zoom: readerScale, contentHeight: stacked ? $webHeight : nil)
                    .frame(maxWidth: .infinity, minHeight: stacked ? webHeight : nil, maxHeight: stacked ? webHeight : .infinity)
                    .background(recolored ? Color(white: 0.07) : paper ? Color.white : Color.clear)
                    .clipShape(RoundedRectangle(cornerRadius: paper ? 10 : 0))
                    .padding(paper ? 10 : 4)
            } else if stacked {
                plainText
            } else {
                ScrollView { plainText }
            }
        }
        .frame(maxHeight: stacked ? nil : .infinity, alignment: .top)

        Group {
            if carded {
                messageContent
                    .background(
                        isLatest ? Color.cardBackground : Color.columnBackground,
                        in: RoundedRectangle(cornerRadius: 14)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(
                                colorScheme == .dark
                                    ? Color.white.opacity(isLatest ? 0.09 : 0.055)
                                    : Color.black.opacity(0.07),
                                lineWidth: 1
                            )
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            } else {
                messageContent
            }
        }
        .quickLookPreview($previewURL)
        .task(id: isActive ? "\(email.id) \(autoLoadImages)" : nil) {
            if isActive, autoLoadImages, imageLoad == nil, let html = email.html, facts?.hasRemoteContent == true {
                await loadImages(html)
            } else if isActive, let html = imageLoad?.html ?? email.html, html.contains("data:image/") {
                await model.extractImageOTP(for: email, threadID: threadID, html: html)
            }
        }
        .onChange(of: email.id) {
            webHeight = 160
            smartDarkOverride = nil
            isLoadingImages = false
            attachmentError = nil
            loadingAttachmentID = nil
        }
    }

    private func preview(_ attachment: ThreadEmail.Attachment) {
        guard loadingAttachmentID == nil else { return }
        attachmentError = nil
        loadingAttachmentID = attachment.id
        Task {
            defer { loadingAttachmentID = nil }
            do {
                previewURL = try await model.attachmentPreviewURL(email: email, attachment: attachment)
            } catch {
                attachmentError = "Couldn't preview \(attachment.filename ?? "attachment"). \(error.localizedDescription)"
            }
        }
    }

    private func copyAttachmentText(_ attachment: ThreadEmail.Attachment) {
        guard loadingAttachmentID == nil else { return }
        attachmentError = nil
        loadingAttachmentID = attachment.id
        Task {
            defer { loadingAttachmentID = nil }
            do {
                _ = try await model.copyAttachmentText(email: email, attachment: attachment)
            } catch {
                attachmentError = "Couldn't read text from \(attachment.filename ?? "attachment"). \(error.localizedDescription)"
            }
        }
    }

    private func saveCopy(_ attachment: ThreadEmail.Attachment) {
        #if os(macOS)
        guard loadingAttachmentID == nil else { return }
        attachmentError = nil
        loadingAttachmentID = attachment.id
        Task {
            defer { loadingAttachmentID = nil }
            do {
                let source = try await model.attachmentPreviewURL(email: email, attachment: attachment)
                let panel = NSSavePanel()
                panel.nameFieldStringValue = source.lastPathComponent
                if panel.runModal() == .OK, let destination = panel.url {
                    if FileManager.default.fileExists(atPath: destination.path) {
                        try FileManager.default.removeItem(at: destination)
                    }
                    try FileManager.default.copyItem(at: source, to: destination)
                }
            } catch {
                attachmentError = "Couldn't save \(attachment.filename ?? "attachment"). \(error.localizedDescription)"
            }
        }
        #else
        preview(attachment)
        #endif
    }

    private var storedImageLoad: PrivateImageLoader.Outcome? {
        imageLoadFor?.id == email.id ? imageLoadFor?.outcome : nil
    }

    private var plainText: some View {
        Text(email.text ?? "")
            .font(.scaled(.body, readerScale))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
    }

    private func loadImages(_ html: String) async {
        let id = email.id
        isLoadingImages = true
        let outcome = await PrivateImageLoader.load(html, key: id)
        guard !Task.isCancelled else { return }
        isLoadingImages = false
        imageLoadFor = (id, outcome)
        await model.extractImageOTP(for: email, threadID: threadID, html: outcome.html)
    }

    private func otpBanner(_ otp: OTPCode) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Verification code")
                    .font(.system(.caption, design: .rounded, weight: .semibold))
                    .foregroundStyle(.secondary)
                if let host = otp.originHost {
                    Text(host)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 8)
            CopyOTPPill(otp: otp, accentColor: accentColor)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(accentColor.opacity(colorScheme == .dark ? 0.08 : 0.05))
    }

    private func proxyAuthBanner(_ html: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield")
                .foregroundStyle(.orange)
            Text(proxySignInError ?? "Sign in to Cloudflare Access to load images through your proxy.")
            Spacer()
            if isSigningInProxy {
                ProgressView().controlSize(.small)
            } else {
                Button("Sign in") {
                    guard let config = PrivacyProxy.config else { return }
                    isSigningInProxy = true
                    proxySignInError = nil
                    Task {
                        do {
                            _ = try await CloudflareAccessAuth.signIn(baseURL: config.baseURL)
                            await loadImages(html)
                        } catch CloudflareAccessAuth.AuthError.cancelled {
                            proxySignInError = nil
                        } catch {
                            proxySignInError = error.localizedDescription
                        }
                        isSigningInProxy = false
                    }
                }
            }
        }
        .font(.caption)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.fill.tertiary)
    }

    private func imageBanner(_ html: String) -> some View {
        HStack(spacing: 8) {
            if isLoadingImages {
                ProgressView().controlSize(.small)
                Text("Loading images…")
                Spacer()
            } else {
                Image(systemName: "eye.slash")
                Text("Remote images are blocked to prevent tracking.")
                Spacer()
                Button("Load Images") {
                    Task { await loadImages(html) }
                }
                .help("Stacks downloads the images itself with no cookies and skips tracking pixels. Set up a privacy proxy in Settings to hide your IP address too.")
            }
        }
        .font(.caption)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.fill.tertiary)
    }

    private func loadedSummary(_ outcome: PrivateImageLoader.Outcome) -> String {
        var parts = ["Loaded \(outcome.loaded) image\(outcome.loaded == 1 ? "" : "s") \(outcome.viaProxy ? "through your privacy proxy" : "directly (no proxy set up)")"]
        if outcome.trackersSkipped > 0 {
            parts.append("skipped \(outcome.trackersSkipped) tracker\(outcome.trackersSkipped == 1 ? "" : "s")")
        }
        if outcome.failed > 0 { parts.append("\(outcome.failed) didn't load") }
        return parts.joined(separator: " · ")
    }
}

/// Interactive email attachment pill: click or double-click previews in Quick Look without saving
/// to Desktop; right-click also offers Save Copy… on macOS.
private struct AttachmentChipButton: View {
    let attachment: ThreadEmail.Attachment
    let isLoading: Bool
    let onPreview: () -> Void
    let onSaveCopy: () -> Void
    var onCopyText: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    private var name: String {
        let trimmed = attachment.filename?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Attachment" : trimmed
    }

    var body: some View {
        Button(action: onPreview) {
            HStack(spacing: 5) {
                if isLoading {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "paperclip")
                        .font(.system(size: 10.5, weight: .medium))
                }
                Text(name)
                    .lineLimit(1)
                if let size = attachment.size, size > 0 {
                    Text(Int64(size).formatted(.byteCount(style: .file)))
                        .foregroundStyle(.tertiary)
                }
            }
            #if os(iOS)
            .font(.system(.footnote, design: .rounded, weight: .medium))
            .foregroundStyle(hovering ? .primary : .secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            #else
            .font(.system(size: 11.5, weight: .medium, design: .rounded))
            .foregroundStyle(hovering ? .primary : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            #endif
            .background(
                .primary.opacity(hovering ? (colorScheme == .dark ? 0.12 : 0.09) : (colorScheme == .dark ? 0.06 : 0.05)),
                in: Capsule()
            )
            .overlay {
                Capsule().strokeBorder(
                    .primary.opacity(hovering ? 0.18 : 0.09),
                    lineWidth: 0.75
                )
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.15), value: hovering)
        .help("Click to preview \(name) in Quick Look")
        .contextMenu {
            Button("Quick Look", systemImage: "eye", action: onPreview)
            if let onCopyText {
                Button("Copy Text (OCR)", systemImage: "text.viewfinder", action: onCopyText)
            }
            #if os(macOS)
            Button("Save Copy…", systemImage: "square.and.arrow.down", action: onSaveCopy)
            #endif
        }
    }
}

/// Compact Apple Mail–style summary card shown at the top of an email only when requested.
private struct ThreadSummaryCard: View {
    let summary: ThreadSummaryResult?
    let isLoading: Bool
    let error: String?
    let onChangeStyle: (SummaryStyle) -> Void
    let onRetry: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var copied = false

    private var accentTint: Color {
        colorScheme == .dark ? Color.indigo : Color.accentColor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("Summary", systemImage: "sparkles")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(accentTint)
                    .shimmers(isLoading)

                if let summary, !isLoading {
                    Text(summary.source.rawValue)
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.primary.opacity(colorScheme == .dark ? 0.08 : 0.06), in: Capsule())
                }

                Spacer(minLength: 8)

                if let summary, !isLoading {
                    Menu {
                        ForEach(SummaryStyle.allCases) { style in
                            Button {
                                onChangeStyle(style)
                            } label: {
                                if style == summary.style {
                                    Label(style.title, systemImage: "checkmark")
                                } else {
                                    Text(style.title)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(summary.style.title)
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .bold))
                        }
                        .foregroundStyle(.secondary)
                    }
                    #if os(macOS)
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    #endif
                    .fixedSize()
                    .help("Change summary format for this email")

                    Button {
                        copySummary(summary.copyableText)
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(copied ? .green : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Copy summary")
                }

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Hide summary")
            }

            if isLoading {
                VStack(alignment: .leading, spacing: 6) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(.primary.opacity(colorScheme == .dark ? 0.14 : 0.1))
                        .frame(height: 11)
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(.primary.opacity(colorScheme == .dark ? 0.11 : 0.08))
                        .frame(maxWidth: 360, maxHeight: 11)
                }
                .shimmers(true)
                .padding(.vertical, 2)
            } else if let error {
                HStack(spacing: 10) {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("Try Again", action: onRetry)
                        .font(.caption.weight(.medium))
                }
            } else if let summary {
                if !summary.bullets.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(summary.bullets.enumerated()), id: \.offset) { _, point in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Circle()
                                    .fill(accentTint.opacity(0.7))
                                    .frame(width: 4.5, height: 4.5)
                                Text(point)
                                    .font(.callout)
                                    .lineSpacing(2)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                } else if let paragraph = summary.paragraph {
                    Text(paragraph)
                        .font(.callout)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(accentTint.opacity(colorScheme == .dark ? 0.12 : 0.06))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            accentTint.opacity(colorScheme == .dark ? 0.42 : 0.28),
                            Color.purple.opacity(colorScheme == .dark ? 0.28 : 0.18),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        }
    }

    private func copySummary(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}
