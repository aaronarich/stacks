#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Pop-up window inspecting a Resend email's original headers, authentication verdicts, and raw `.eml` file.
struct OriginalEmailWindow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let ref: OriginalEmailRef

    private enum Tab: String, CaseIterable, Identifiable {
        case headers = "Headers"
        case raw = "Raw Email"
        var id: String { rawValue }
    }

    private enum CopyTarget: Equatable {
        case emailID
        case messageID
        case headers
        case raw
        case headerRow(Int)
    }

    @State private var threadEmails: [ThreadEmail] = []
    @State private var selectedEmailID: String?
    @State private var original: OriginalEmailData?
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var tab: Tab = .headers
    @State private var headerFilter = ""
    @State private var wrapsRawLines = true
    @State private var showFullLargeRaw = false
    @State private var copiedTarget: CopyTarget?
    @State private var copyResetTask: Task<Void, Never>?
    @State private var saveError: String?
    @State private var reloadNonce = 0

    /// Large raw emails (e.g. multi-megabyte base64 attachments) show a fast preview first.
    private static let largeRawPreviewBytes = 1_500_000

    private var selectedEmail: ThreadEmail? {
        if let selectedEmailID, let match = threadEmails.first(where: { $0.id == selectedEmailID }) {
            return match
        }
        return threadEmails.last
    }

    private var windowTitle: String {
        let subject = original?.subject ?? selectedEmail?.subject ?? ref.subject
        if let subject, !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Original Headers — \(subject)"
        }
        return "Original Headers"
    }

    private var filteredHeaders: [OriginalEmailData.HeaderEntry] {
        guard let headers = original?.headers else { return [] }
        let query = headerFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return headers }
        return headers.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.value.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            hairline
            toolbarBar
            hairline
            contentArea
        }
        .background(Color.readerSurface)
        .navigationTitle(windowTitle)
        .frame(minWidth: 660, minHeight: 480)
        .task(id: ref) {
            await loadThreadEmails()
        }
        .task(id: "\(selectedEmailID ?? "")-\(reloadNonce)") {
            await loadSelectedOriginal()
        }
    }

    // MARK: - Top summary

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(original?.subject ?? selectedEmail?.subject ?? ref.subject ?? "(no subject)")
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(2)
                    .textSelection(.enabled)

                Spacer(minLength: 8)

                if threadEmails.count > 1 {
                    messagePicker
                }
            }

            if let email = selectedEmail {
                summaryCard(email: email, original: original)
            }

            if let saveError {
                Text(saveError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var messagePicker: some View {
        let currentIndex = threadEmails.firstIndex(where: { $0.id == selectedEmail?.id }) ?? (threadEmails.count - 1)
        return Menu {
            ForEach(Array(threadEmails.enumerated().reversed()), id: \.element.id) { index, email in
                Button {
                    selectedEmailID = email.id
                } label: {
                    let direction = email.direction == "inbound" ? "Inbound" : "Sent"
                    let date = email.receivedAt.formatted(date: .abbreviated, time: .shortened)
                    let label = "#\(index + 1) · \(email.sender.displayName) · \(direction) (\(date))"
                    if email.id == selectedEmail?.id {
                        Label(label, systemImage: "checkmark")
                    } else {
                        Text(label)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "envelope.stack")
                    .font(.system(size: 11, weight: .medium))
                Text("Message \(currentIndex + 1) of \(threadEmails.count)")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .monospacedDigit()
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(.primary.opacity(colorScheme == .dark ? 0.08 : 0.05), in: Capsule())
            .overlay {
                Capsule().strokeBorder(.primary.opacity(0.12), lineWidth: 0.75)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Switch which message in this thread to inspect")
    }

    private func summaryCard(email: ThreadEmail, original: OriginalEmailData?) -> some View {
        let emailID = original?.emailID ?? email.id
        let messageID = original?.messageID ?? email.messageId
        let from = original?.from ?? email.from
        let to = original?.to ?? email.to
        let date = original?.createdAt ?? email.receivedAt

        return VStack(alignment: .leading, spacing: 7) {
            metadataRow(label: "Email ID", value: emailID, monospaced: true, copyTarget: .emailID)
            if let messageID, !messageID.isEmpty {
                metadataRow(label: "Message-ID", value: messageID, monospaced: true, copyTarget: .messageID)
            }
            if !from.isEmpty {
                metadataRow(label: "From", value: from)
            }
            if !to.isEmpty {
                metadataRow(label: "To", value: to.joined(separator: ", "))
            }
            HStack(alignment: .center, spacing: 10) {
                Text("Date")
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(width: 78, alignment: .trailing)
                Text(date.formatted(date: .abbreviated, time: .standard))
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .textSelection(.enabled)

                Spacer(minLength: 8)

                if let auth = original?.authentication, !auth.isEmpty {
                    HStack(spacing: 6) {
                        if let spf = auth.spf { authBadge("SPF", verdict: spf) }
                        if let dkim = auth.dkim { authBadge("DKIM", verdict: dkim) }
                        if let dmarc = auth.dmarc { authBadge("DMARC", verdict: dmarc) }
                    }
                }
                if let lastEvent = original?.lastEvent, !lastEvent.isEmpty {
                    statusPill("Status: \(lastEvent)", color: lastEvent.lowercased() == "delivered" ? .green : .secondary)
                }
                if email.direction != "inbound" {
                    statusPill("Outbound", color: .blue)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.primary.opacity(colorScheme == .dark ? 0.08 : 0.07), lineWidth: 1)
        }
    }

    private func metadataRow(
        label: String,
        value: String,
        monospaced: Bool = false,
        copyTarget: CopyTarget? = nil
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 78, alignment: .trailing)

            Text(value)
                .font(monospaced ? .system(size: 11.5, design: .monospaced) : .system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)

            if let copyTarget {
                let isCopied = copiedTarget == copyTarget
                Button {
                    copy(value, target: copyTarget)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                        Text(isCopied ? "Copied" : "Copy")
                            .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    }
                    .foregroundStyle(isCopied ? .green : .secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(.primary.opacity(colorScheme == .dark ? 0.07 : 0.05), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("Copy \(label)")
            }

            Spacer(minLength: 0)
        }
    }

    private func authBadge(_ name: String, verdict: String) -> some View {
        let lower = verdict.lowercased()
        let color: Color = switch lower {
        case "pass": .green
        case "fail", "softfail", "permerror": .red
        case "temperror", "neutral": .orange
        default: .secondary
        }
        let icon: String = switch lower {
        case "pass": "checkmark.circle.fill"
        case "fail", "softfail", "permerror": "xmark.circle.fill"
        default: "minus.circle"
        }
        return HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
            Text("\(name) \(verdict.uppercased())")
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(color.opacity(colorScheme == .dark ? 0.16 : 0.12), in: Capsule())
        .help("\(name): \(verdict)")
    }

    private func statusPill(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(colorScheme == .dark ? 0.16 : 0.12), in: Capsule())
    }

    // MARK: - Toolbar

    private var toolbarBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 3) {
                ForEach(Tab.allCases) { item in
                    let active = tab == item
                    Button {
                        tab = item
                    } label: {
                        HStack(spacing: 5) {
                            Text(item.rawValue)
                                .font(.system(size: 12, weight: active ? .semibold : .medium, design: .rounded))
                            if item == .headers, let count = original?.headers.count, count > 0 {
                                Text("\(count)")
                                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            } else if item == .raw, let bytes = original?.rawData?.count {
                                Text(Int64(bytes).formatted(.byteCount(style: .file)))
                                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .foregroundStyle(active ? .primary : .secondary)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(
                            active ? Color.primary.opacity(colorScheme == .dark ? 0.13 : 0.09) : Color.clear,
                            in: Capsule()
                        )
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(.primary.opacity(colorScheme == .dark ? 0.05 : 0.04), in: Capsule())

            Spacer(minLength: 8)

            if tab == .headers {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    TextField("Filter headers", text: $headerFilter)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .frame(width: 150)
                    if !headerFilter.isEmpty {
                        Button {
                            headerFilter = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(.primary.opacity(colorScheme == .dark ? 0.06 : 0.05), in: Capsule())

                if let block = original?.rawHeadersBlock, !block.isEmpty {
                    actionPill(
                        copiedTarget == .headers ? "Copied" : "Copy Headers",
                        systemImage: copiedTarget == .headers ? "checkmark" : "doc.on.doc",
                        highlighted: copiedTarget == .headers
                    ) {
                        copy(block, target: .headers)
                    }
                }
            } else {
                actionPill(
                    wrapsRawLines ? "Wrap On" : "Wrap Off",
                    systemImage: "arrow.turn.down.left"
                ) {
                    wrapsRawLines.toggle()
                }
                .help("Toggle soft line wrapping in the raw view")

                if let rawText = original?.rawText, !rawText.isEmpty {
                    actionPill(
                        copiedTarget == .raw ? "Copied" : "Copy Raw",
                        systemImage: copiedTarget == .raw ? "checkmark" : "doc.on.doc",
                        highlighted: copiedTarget == .raw
                    ) {
                        copy(rawText, target: .raw)
                    }
                }
            }

            if let rawData = original?.rawData {
                actionPill("Download .eml…", systemImage: "square.and.arrow.down") {
                    saveRawEML(rawData, emailID: original?.emailID ?? selectedEmail?.id ?? "email")
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    private func actionPill(
        _ title: String,
        systemImage: String,
        highlighted: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .fixedSize()
            }
            .foregroundStyle(highlighted ? .green : .primary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(.primary.opacity(colorScheme == .dark ? 0.07 : 0.05), in: Capsule())
            .overlay {
                Capsule().strokeBorder(.primary.opacity(0.11), lineWidth: 0.75)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Body content

    @ViewBuilder
    private var contentArea: some View {
        if isLoading && original == nil {
            VStack(spacing: 10) {
                ProgressView()
                Text("Loading original headers and raw email…")
                    .font(.system(size: 12.5, design: .rounded))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let loadError, original == nil {
            ContentUnavailableView {
                Label("Couldn't load original email", systemImage: "exclamationmark.triangle")
            } description: {
                Text(loadError)
            } actions: {
                Button("Try Again") { reloadNonce += 1 }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let original {
            switch tab {
            case .headers:
                headersTab(original)
            case .raw:
                rawTab(original)
            }
        }
    }

    @ViewBuilder
    private func headersTab(_ data: OriginalEmailData) -> some View {
        if data.headers.isEmpty {
            ContentUnavailableView(
                "No headers available",
                systemImage: "list.bullet.rectangle",
                description: Text(data.rawUnavailableReason ?? "Resend did not return any headers for this email.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredHeaders.isEmpty {
            ContentUnavailableView.search(text: headerFilter)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(filteredHeaders.enumerated()), id: \.element.id) { rowIndex, entry in
                        HeaderTableRow(
                            entry: entry,
                            striped: rowIndex.isMultiple(of: 2),
                            isCopied: copiedTarget == .headerRow(entry.id),
                            onCopyValue: { copy(entry.value, target: .headerRow(entry.id)) },
                            onCopyLine: { copy("\(entry.name): \(entry.value)", target: .headerRow(entry.id)) }
                        )
                    }
                }
                .padding(.vertical, 6)
            }
        }
    }

    @ViewBuilder
    private func rawTab(_ data: OriginalEmailData) -> some View {
        if let rawText = data.rawText, !rawText.isEmpty {
            let isLarge = rawText.utf8.count > Self.largeRawPreviewBytes
            let displayedText = (isLarge && !showFullLargeRaw)
                ? String(rawText.prefix(Self.largeRawPreviewBytes))
                : rawText

            VStack(spacing: 0) {
                if isLarge && !showFullLargeRaw {
                    HStack(spacing: 10) {
                        Image(systemName: "doc.text")
                            .foregroundStyle(.secondary)
                        let totalSize = Int64(data.rawData?.count ?? rawText.utf8.count).formatted(.byteCount(style: .file))
                        Text("Showing the first 1.5 MB of this \(totalSize) raw email for fast scrolling. Press ⌘F to search.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Show Full File") { showFullLargeRaw = true }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.fill.tertiary)
                    hairline
                }

                RawEmailTextView(text: displayedText, wrapsLines: wrapsRawLines)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ContentUnavailableView(
                "Raw .eml file unavailable",
                systemImage: "doc.text",
                description: Text(data.rawUnavailableReason ?? "Resend did not provide a raw .eml file for this message.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var hairline: some View {
        Rectangle()
            .fill(.primary.opacity(colorScheme == .dark ? 0.07 : 0.08))
            .frame(height: 1)
    }

    // MARK: - Loading & Actions

    private func loadThreadEmails() async {
        loadError = nil
        if let ready = model.readyEmails(in: ref.threadID, inboxID: ref.inboxID) {
            threadEmails = ready
            selectedEmailID = ref.emailID ?? ready.last?.id
            return
        }
        isLoading = true
        do {
            let loaded = try await model.emails(in: ref.threadID, inboxID: ref.inboxID)
            threadEmails = loaded
            selectedEmailID = ref.emailID ?? loaded.last?.id
            if loaded.isEmpty {
                isLoading = false
                loadError = "No messages were found in this thread."
            }
        } catch is CancellationError {
            return
        } catch {
            isLoading = false
            loadError = error.localizedDescription
        }
    }

    private func loadSelectedOriginal() async {
        guard let email = selectedEmail else { return }
        isLoading = true
        loadError = nil
        original = nil
        showFullLargeRaw = false
        do {
            original = try await model.loadOriginalEmail(for: email)
            isLoading = false
        } catch is CancellationError {
            return
        } catch {
            loadError = error.localizedDescription
            isLoading = false
        }
    }

    private func copy(_ text: String, target: CopyTarget) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedTarget = target
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            if copiedTarget == target { copiedTarget = nil }
        }
    }

    private func saveRawEML(_ data: Data, emailID: String) {
        saveError = nil
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(emailID).eml"
        if let emlType = UTType(filenameExtension: "eml") {
            panel.allowedContentTypes = [emlType]
        }
        if panel.runModal() == .OK, let destination = panel.url {
            do {
                try data.write(to: destination, options: .atomic)
            } catch {
                saveError = "Couldn't save raw email. \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Header row

private struct HeaderTableRow: View {
    let entry: OriginalEmailData.HeaderEntry
    let striped: Bool
    let isCopied: Bool
    let onCopyValue: () -> Void
    let onCopyLine: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(entry.name)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 190, alignment: .trailing)
                .textSelection(.enabled)

            Text(entry.value)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)

            Button(action: onCopyValue) {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(isCopied ? .green : .secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(hovering || isCopied ? 1 : 0)
            .help("Copy header value")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
        .background(
            striped
                ? Color.primary.opacity(colorScheme == .dark ? 0.025 : 0.02)
                : Color.clear
        )
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Copy Value", systemImage: "doc.on.doc", action: onCopyValue)
            Button("Copy Header Line", systemImage: "text.alignleft", action: onCopyLine)
        }
    }
}

// MARK: - AppKit monospaced raw text viewer

/// Native `NSTextView` inside `NSScrollView` for rendering raw `.eml` files smoothly with ⌘F Find support.
private struct RawEmailTextView: NSViewRepresentable {
    let text: String
    let wrapsLines: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = !wrapsLines
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = false
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 16, height: 14)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]

        applyWrapping(to: textView, scrollView: scrollView, wraps: wrapsLines)
        textView.string = text
        context.coordinator.lastText = text
        context.coordinator.lastWraps = wrapsLines

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if context.coordinator.lastWraps != wrapsLines {
            applyWrapping(to: textView, scrollView: scrollView, wraps: wrapsLines)
            context.coordinator.lastWraps = wrapsLines
        }
        if context.coordinator.lastText != text {
            textView.string = text
            context.coordinator.lastText = text
        }
    }

    private func applyWrapping(to textView: NSTextView, scrollView: NSScrollView, wraps: Bool) {
        scrollView.hasHorizontalScroller = !wraps
        if wraps {
            textView.isHorizontallyResizable = false
            textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            textView.textContainer?.widthTracksTextView = true
            textView.textContainer?.containerSize = NSSize(
                width: max(scrollView.contentSize.width - 32, 200),
                height: CGFloat.greatestFiniteMagnitude
            )
        } else {
            textView.isHorizontallyResizable = true
            textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
        }
    }

    final class Coordinator {
        var lastText: String?
        var lastWraps: Bool?
    }
}

/// Subtle floating glass pill for brief desktop confirmations (e.g. "Copied email ID").
struct StatusToastOverlay: View {
    let message: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if let message {
                HStack(spacing: 7) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.green)
                    Text(message)
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(.primary.opacity(colorScheme == .dark ? 0.14 : 0.1), lineWidth: 0.75)
                }
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.4 : 0.12), radius: 12, y: 4)
                .padding(.bottom, 22)
                .allowsHitTesting(false)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? .none : .spring(duration: 0.3, bounce: 0.2), value: message)
    }
}
#endif
