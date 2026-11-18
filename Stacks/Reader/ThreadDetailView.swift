import SwiftUI

struct ThreadDetailView: View {
    @Environment(AppModel.self) private var model
    let threadID: String
    /// Set for a popped-out window, which outlives the board's inbox selection.
    var inboxID: String? = nil
    /// On the board, archiving moves on to the next email instead of closing the reader.
    var onArchive: (() -> Void)? = nil
    var onClose: () -> Void
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    @State private var emails: [ThreadEmail] = []
    @State private var expandedID: String?
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var addingNote = false
    @State private var addingReminder = false
    @State private var confirmingUnsubscribe = false
    @State private var isUnsubscribing = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if inboxID == nil || inboxID == model.selectedInboxID {
                NotesPanel(threadID: threadID, isAdding: $addingNote)
            }
            if let actionInbox = inboxID ?? model.selectedInboxID {
                ActionPanel(threadID: threadID, inboxID: actionInbox, isAdding: $addingReminder)
            }

            if isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loadError {
                ContentUnavailableView("Couldn't load this thread", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else {
                messages
            }
        }
        .task(id: threadID) { await load() }
        .task(id: listEmail?.id) {
            if let listEmail { await model.findUnsubscribe(for: listEmail) }
        }
        #if os(macOS)
        // ⇧⌘O still pops the email out; the unlabeled toolbar button for it is gone.
        .background {
            if inboxID == nil, let current = model.selectedInboxID {
                Button("Open in New Window") {
                    openWindow(value: ThreadRef(inboxID: current, threadID: threadID))
                    onClose()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .hidden()
            }
        }
        #endif
        .animation(.easeOut(duration: 0.18), value: isLoading)
        .onChange(of: threadID) { addingNote = false }
        .onChange(of: model.noteRequest, initial: true) { _, request in
            if request == threadID {
                addingNote = true
                model.noteRequest = nil
            }
        }
    }

    private var thread: ThreadSummary? { model.thread(threadID) }

    /// The email whose mailing list the Unsubscribe button acts on: the latest one received.
    private var listEmail: ThreadEmail? { emails.last { $0.direction == "inbound" } }

    @ViewBuilder
    private var unsubscribeButton: some View {
        if let email = listEmail, let option = model.unsubscribeOptions[email.id] {
            let sender = email.sender.displayName
            if model.unsubscribedSenders.contains(email.sender.address.lowercased()) {
                Label("Unsubscribed", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .transition(.scale.combined(with: .opacity))
            } else {
                Button("Unsubscribe", systemImage: "bell.slash") { confirmingUnsubscribe = true }
                    .disabled(isUnsubscribing)
                    .help("Leave this mailing list, the way \(sender) asks mail apps to")
                    .confirmationDialog("Unsubscribe from \(sender)?", isPresented: $confirmingUnsubscribe) {
                        Button("Unsubscribe") {
                            isUnsubscribing = true
                            Task {
                                let next = await model.unsubscribe(from: email)
                                isUnsubscribing = false
                                if let next { openURL(next) }
                            }
                        }
                    } message: {
                        switch option.method {
                        case .oneClick: Text("Stacks tells \(sender) to stop. Nothing else to do.")
                        case .web: Text("This opens \(sender)'s unsubscribe page in your browser to finish.")
                        case .mail: Text("\(sender) unsubscribes you by email. This starts that message in your mail app.")
                        }
                    }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Text(thread?.subject ?? emails.last?.subject ?? "(no subject)")
                    .font(.system(.title2, weight: .semibold))
                    .textSelection(.enabled)
                Spacer()
                Button("Close", systemImage: "xmark", action: onClose)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Close (Esc)")
            }

            if let thread {
                HStack {
                    Menu {
                        ThreadMenu(thread: thread)
                    } label: {
                        let info = ColumnInfo(column: model.column(of: thread), model: model)
                        Label(info.title, systemImage: "circle.fill")
                            .labelStyle(LaneLabelStyle(color: info.color))
                    }
                    .fixedSize()

                    let merged = model.mergeCount(for: threadID)
                    if merged > 1 {
                        Menu {
                            Button("Unmerge", systemImage: "arrow.triangle.branch") { model.unmerge(threadID: threadID) }
                        } label: {
                            Label("\(merged) merged", systemImage: "arrow.triangle.merge")
                                .font(.system(.caption, design: .rounded, weight: .semibold))
                        }
                        .fixedSize()
                        .help("\(merged) threads shown as one conversation")
                    }

                    if thread.folder != .inbox {
                        Label(thread.folder == .archive ? "Archived" : thread.folder.title, systemImage: thread.folder.systemImage)
                            .font(.system(.caption, design: .rounded, weight: .semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background((thread.folder == .archive ? Color.indigo : thread.folder == .spam ? .orange : .red).opacity(0.22), in: Capsule())
                        if thread.folder == .spam, model.decisions[threadID]?.isSpam == true {
                            Text("Moved here by the sorter")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .help(model.decisions[threadID]?.reason ?? "")
                        }
                    }

                    Spacer()

                    Button("Add Note", systemImage: "note.text.badge.plus") { addingNote = true }
                        .help("Add a private note, with files if you like")

                    if (inboxID ?? model.selectedInboxID) != nil {
                        Button("Add Reminder", systemImage: "bell.badge") { addingReminder = true }
                            .help("Set a reminder or calendar event for this email")
                    }

                    unsubscribeButton

                    if thread.folder != .inbox {
                        Button(thread.folder == .spam ? "Not Spam" : "Move to Inbox", systemImage: "tray.and.arrow.down") {
                            Task { await model.unarchive(thread) }
                        }
                        .help(thread.folder == .spam
                              ? "Put this back on the board and never treat this sender as spam"
                              : "Put this back on the board")
                    } else {
                        Button("Archive", systemImage: "archivebox") {
                            if let onArchive {
                                onArchive()
                            } else {
                                Task { await model.archive(threadID: threadID) }
                                onClose()
                            }
                        }
                        .help("Archive (E)")
                    }
                }
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private var messages: some View {
        let earlier = emails.filter { $0.id != expandedID }
        let expanded = emails.first { $0.id == expandedID }
        // Merged threads (or a thread whose subject changed) need each email's subject shown.
        let showSubjects = model.mergeCount(for: threadID) > 1 || Set(emails.map { Self.baseSubject($0.subject) }).count > 1

        if model.mergeCount(for: threadID) > 1, emails.count > 1 {
            // A merged conversation: every email in full, newest first, in one scrolling list.
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(emails.reversed()) { email in
                        MessageView(email: email, stacked: true, showSubject: true)
                        Divider()
                    }
                }
            }
        } else if !earlier.isEmpty {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(earlier) { email in
                        Button {
                            expandedID = email.id
                        } label: {
                            CollapsedMessageRow(email: email, showSubject: showSubjects)
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
            }
            .frame(maxHeight: min(CGFloat(earlier.count) * 64, 200))
        }

        if let expanded, !(model.mergeCount(for: threadID) > 1 && emails.count > 1) {
            // No `.id`: the same web view is reused from one email to the next, which is far
            // quicker than building a new one. `MessageView` keys its own state by email.
            MessageView(email: expanded, showSubject: showSubjects)
        }
    }

    /// The subject without reply/forward prefixes, so "Re: Lunch" and "Lunch" count as the same.
    private static func baseSubject(_ subject: String?) -> String {
        (subject ?? "")
            .replacing(#/(?i)^\s*((re|fwd?|aw|sv)\s*:\s*)+/#, with: "")
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
    }

    private func load() async {
        loadError = nil
        // Usually the messages are already in memory (they're fetched ahead of time), so the
        // email appears at once with no spinner.
        if let ready = model.readyEmails(in: threadID, inboxID: inboxID) {
            emails = ready
            expandedID = ready.last?.id
            isLoading = false
            await model.setRead(true, threadID: threadID)
            return
        }
        isLoading = true
        do {
            emails = try await model.emails(in: threadID, inboxID: inboxID)
            expandedID = emails.last?.id
            isLoading = false
            await model.setRead(true, threadID: threadID)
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
            .navigationTitle(model.thread(ref.threadID)?.subject ?? "Email")
            .frame(minWidth: 480, minHeight: 360)
    }
}
#endif

private struct LaneLabelStyle: LabelStyle {
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            configuration.title
        }
    }
}

private struct CollapsedMessageRow: View {
    let email: ThreadEmail
    var showSubject = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if showSubject {
                Text(email.subject?.isEmpty == false ? email.subject! : "(no subject)")
                    .font(.system(.subheadline, weight: .semibold))
                    .lineLimit(1)
            }
            HStack {
                Text(email.sender.displayName).font(.system(.subheadline, design: .rounded, weight: .semibold))
                Spacer()
                Text(email.receivedAt.mailboxStyle).font(.caption).foregroundStyle(.secondary)
            }
            Text(email.snippet)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

struct MessageView: View {
    let email: ThreadEmail
    /// One of several emails shown in full in a scrolling list: sized to its content, with its
    /// own subject shown (merged threads have different subjects).
    var stacked = false
    var showSubject = false
    @State private var webHeight: CGFloat = 120
    /// The loaded images, and which email they belong to (this view is reused across emails).
    @State private var imageLoadFor: (id: String, outcome: PrivateImageLoader.Outcome)?
    @State private var isLoadingImages = false
    @State private var smartDarkOverride: Bool?
    @AppStorage("smartDarkEmails") private var smartDarkDefault = true
    @AppStorage("readerTextScale") private var readerScale = 1.0
    @AppStorage("autoLoadImages") private var autoLoadImages = true
    @Environment(\.colorScheme) private var colorScheme

    private var smartDark: Bool { smartDarkOverride ?? smartDarkDefault }

    var body: some View {
        // Images loaded earlier this run are used from the first frame, so the email doesn't
        // draw once without them and again with.
        let imageLoad = storedImageLoad ?? (autoLoadImages ? PrivateImageLoader.remembered(key: email.id) : nil)
        let facts = email.html.map { EmailDocument.facts(for: $0, key: email.id) }

        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                if showSubject {
                    Text(email.subject?.isEmpty == false ? email.subject! : "(no subject)")
                        .font(.system(.title3, weight: .semibold))
                        .padding(.bottom, 2)
                }
                HStack(alignment: .firstTextBaseline) {
                    Text(email.sender.displayName).font(.system(.headline, design: .rounded))
                    if email.sender.name != nil {
                        Text(email.sender.address).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(email.receivedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let imageLoad {
                        Image(systemName: imageLoad.viaProxy ? "checkmark.shield" : "photo")
                            .foregroundStyle(.secondary)
                            .help(loadedSummary(imageLoad))
                    }
                    if colorScheme == .dark, facts?.appearance == .paper {
                        Button {
                            smartDarkOverride = !smartDark
                        } label: {
                            Image(systemName: smartDark ? "sun.max" : "moon")
                        }
                        .buttonStyle(.borderless)
                        .help(smartDark ? "Show this email's original colors" : "Recolor this email for Dark Mode")
                    }
                }
                if !email.to.isEmpty {
                    Text("To: \(email.to.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if !email.attachments.isEmpty {
                    Label(email.attachments.compactMap(\.filename).joined(separator: ", "), systemImage: "paperclip")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .textSelection(.enabled)
            .padding(16)

            if let html = email.html, !html.isEmpty, let facts {
                if imageLoad == nil, facts.hasRemoteContent {
                    imageBanner(html)
                }

                let paper = facts.appearance == .paper
                let recolored = paper && smartDark && colorScheme == .dark
                EmailWebView(html: imageLoad?.html ?? html, appearance: facts.appearance, allowRemoteContent: false, smartDark: smartDark, zoom: readerScale, contentHeight: stacked ? $webHeight : nil)
                    .frame(maxWidth: .infinity, minHeight: stacked ? webHeight : nil, maxHeight: stacked ? webHeight : .infinity)
                    .background(recolored ? Color(white: 0.07) : paper ? Color.white : Color.clear)
                    .clipShape(RoundedRectangle(cornerRadius: paper ? 10 : 0))
                    .padding(paper ? 10 : 0)
            } else if stacked {
                plainText
            } else {
                ScrollView { plainText }
            }
        }
        .frame(maxHeight: stacked ? nil : .infinity, alignment: .top)
        .task(id: "\(email.id) \(autoLoadImages)") {
            if autoLoadImages, storedImageLoad == nil, let html = email.html, facts?.hasRemoteContent == true {
                await loadImages(html)
            }
        }
        .onChange(of: email.id) {
            smartDarkOverride = nil
            isLoadingImages = false
        }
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
