import SwiftUI

/// One row in the ⌘K palette.
struct PaletteItem: Identifiable {
    let id: String
    let title: String
    var subtitle: String? = nil
    let systemImage: String
    /// Extra words that should match this item but aren't shown.
    var keywords: String = ""
    /// Small chips after the title, e.g. the lane and "Archived".
    var badges: [Badge] = []
    /// An extra button on the row, e.g. "Move to Inbox" on archived mail.
    var secondary: Secondary? = nil
    /// Running this item leaves the palette open (it changes what the palette shows).
    var keepsOpen = false
    let run: () -> Void

    struct Badge: Hashable {
        let title: String
        let color: Color
    }

    struct Secondary {
        let title: String
        let systemImage: String
        let run: () -> Void
    }

    /// Lower is better; `nil` means no match. Every word typed must appear somewhere.
    func score(for words: [String]) -> Int? {
        let title = title.lowercased()
        let everything = "\(title) \(subtitle?.lowercased() ?? "") \(keywords.lowercased())"
        guard words.allSatisfy(everything.contains) else { return nil }
        guard let first = words.first else { return 0 }
        if title.hasPrefix(first) { return 0 }
        if title.contains(first) { return 1 }
        return 2
    }
}

extension FocusedValues {
    /// Opens the palette in the frontmost board window (set by `BoardView`).
    @Entry var showCommandPalette: (() -> Void)?
}

/// The ⌘K menu item. Disabled when the front window isn't a board (e.g. a popped-out email).
struct PaletteCommands: Commands {
    @FocusedValue(\.showCommandPalette) private var show

    var body: some Commands {
        CommandGroup(before: .toolbar) {
            Button("Command Palette…") { show?() }
                .keyboardShortcut("k")
                .disabled(show == nil)
            Divider()
        }
    }
}

/// A search field over commands and mail. Type to filter, ↑↓ to choose, Return to run, Esc to close.
struct CommandPalette: View {
    /// Commands in their natural order; shown as-is when nothing is typed.
    let commands: [PaletteItem]
    /// Mail on the board, matched instantly by subject and sender. Only shown once something is typed.
    let threads: [PaletteItem]
    /// Searches the text of all mail, including the archive, for the words typed.
    let searchMail: (String) async throws -> [PaletteItem]
    /// Finds mail from a description using a model. `note` says what it searched for.
    let smartSearch: (String) async throws -> (items: [PaletteItem], note: String)
    let onDismiss: () -> Void

    @State private var query = ""
    /// Results from searching all mail for `query`.
    @State private var found: [PaletteItem] = []
    @State private var isSearching = false
    /// The query AI search was asked to run on; `nil` until requested.
    @State private var smartQuery: String?
    @State private var smartFound: [PaletteItem] = []
    @State private var smartStatus: SmartStatus = .idle

    private enum SmartStatus: Equatable {
        case idle, thinking
        case done(String)
        case failed(String)
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    @State private var highlighted: String?
    @FocusState private var searchFocused: Bool
    /// Drives the entrance: the panel settles into place while the dimming fades up behind it.
    @State private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var results: [PaletteItem] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return commands }

        func ranked(_ items: [PaletteItem]) -> [PaletteItem] {
            items.enumerated()
                .compactMap { index, item in item.score(for: words).map { (score: $0, index: index, item: item) } }
                .sorted { ($0.score, $0.index) < ($1.score, $1.index) }
                .map(\.item)
        }
        var items = Array(ranked(commands).prefix(12)) + Array(ranked(threads).prefix(20))
        var shown = Set(items.map(\.id))
        items += (found + smartFound).filter { shown.insert($0.id).inserted }
        if smartStatus == .idle, trimmedQuery.count >= 3 {
            items.append(PaletteItem(id: "smart-search", title: "Search with AI", subtitle: "Describe the email, e.g. “receipt for my developer membership”", systemImage: "sparkles", keepsOpen: true) {
                smartQuery = trimmedQuery
            })
        }
        return items
    }

    /// One line under the results saying what's happening or what the AI searched for.
    private var status: (text: String, busy: Bool)? {
        switch smartStatus {
        case .thinking: ("Working out what to search for…", true)
        case .done(let note): ("AI searched for \(note)", false)
        case .failed(let message): (message, false)
        case .idle: isSearching ? ("Searching all mail, including Archive…", true) : nil
        }
    }

    /// Searches all mail shortly after typing stops. If nothing anywhere matches the words as
    /// typed, it's probably a description, so AI search runs without being asked.
    private func searchAfterPause() async {
        found = []
        isSearching = false
        let text = trimmedQuery
        guard text.count >= 2 else { return }
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled else { return }

        isSearching = true
        let items = (try? await searchMail(text)) ?? []
        guard !Task.isCancelled else { return }
        found = items
        isSearching = false

        let words = text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let onBoard = threads.contains { $0.score(for: words) != nil }
        if items.isEmpty, !onBoard, words.count >= 2 { smartQuery = text }
    }

    private func runSmartSearch() async {
        guard let smartQuery else { return }
        smartStatus = .thinking
        do {
            let result = try await smartSearch(smartQuery)
            guard !Task.isCancelled else { return }
            smartFound = result.items
            smartStatus = .done(result.items.isEmpty ? "\(result.note) and found nothing." : result.note)
        } catch {
            guard !Task.isCancelled else { return }
            smartStatus = .failed(error.localizedDescription)
        }
    }

    var body: some View {
        let results = results

        ZStack(alignment: .top) {
            // Dimming that's deepest behind the panel and feathers out to nothing, so there's no
            // dark rectangle with edges anywhere. The clear layer under it catches clicks.
            Color.clear
                .contentShape(Rectangle())
                .ignoresSafeArea()
                .onTapGesture(perform: onDismiss)
            EllipticalGradient(
                stops: [
                    .init(color: .black.opacity(0.3), location: 0),
                    .init(color: .black.opacity(0.14), location: 0.5),
                    .init(color: .black.opacity(0), location: 1),
                ],
                center: UnitPoint(x: 0.5, y: 0.22),
                startRadiusFraction: 0,
                endRadiusFraction: 0.85
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .opacity(appeared ? 1 : 0)

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search mail or run a command", text: $query)
                        .textFieldStyle(.plain)
                        #if os(iOS)
                        .font(.body)
                        #else
                        .font(.title3)
                        #endif
                        .focused($searchFocused)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .submitLabel(.go)
                        #endif
                        .onSubmit { run(results.first { $0.id == highlighted } ?? results.first) }
                        .onKeyPress(.downArrow) { step(1, in: results) }
                        .onKeyPress(.upArrow) { step(-1, in: results) }
                        .onKeyPress(.escape) {
                            onDismiss()
                            return .handled
                        }
                    #if os(iOS)
                    if !query.isEmpty {
                        Button("Clear", systemImage: "xmark.circle.fill") { query = "" }
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.secondary)
                            .buttonStyle(.plain)
                    }
                    Button("Cancel", action: onDismiss)
                        .font(.subheadline.weight(.medium))
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    #endif
                }
                .padding(14)

                Divider()

                if results.isEmpty {
                    if status == nil {
                        Text("No matches")
                            .foregroundStyle(.secondary)
                            .padding(24)
                    }
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(results) { item in
                                    row(item, isHighlighted: item.id == highlighted)
                                        .id(item.id)
                                        .onTapGesture { run(item) }
                                }
                            }
                            .padding(6)
                        }
                        #if os(iOS)
                        .scrollDismissesKeyboard(.interactively)
                        .frame(maxHeight: 280)
                        #else
                        .frame(maxHeight: 380)
                        #endif
                        .onChange(of: highlighted) { _, id in
                            if let id { proxy.scrollTo(id) }
                        }
                    }
                }

                if let status {
                    Divider()
                    HStack(spacing: 8) {
                        if smartStatus == .thinking {
                            Image(systemName: "sparkles")
                                .foregroundStyle(.tint)
                                .symbolEffect(.variableColor.iterative, options: .repeat(.continuous))
                        } else if status.busy {
                            ProgressView().controlSize(.small)
                        }
                        Text(status.text).lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
            .frame(maxWidth: 560)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.separator) }
            // A highlight travels round the palette's rim while a search is out.
            .auroraBorder(RoundedRectangle(cornerRadius: 14), isActive: smartStatus == .thinking || status?.busy == true)
            .shadow(color: .black.opacity(0.22), radius: 36, y: 14)
            .padding(.horizontal, 16)
            #if os(iOS)
            .padding(.top, 12)
            #else
            .padding(.top, 60)
            #endif
            // The panel comes into focus as it settles: a small drop, a touch of scale, blur clearing.
            .opacity(appeared ? 1 : 0)
            .scaleEffect(appeared || reduceMotion ? 1 : 0.965, anchor: .top)
            .offset(y: appeared || reduceMotion ? 0 : -10)
            .blur(radius: appeared || reduceMotion ? 0 : 6)
        }
        .onAppear {
            withAnimation(.spring(duration: 0.38, bounce: 0.14)) { appeared = true }
            searchFocused = true
            // Focus asked for before the field is in the window is dropped on the Mac, so ask
            // again once it's there. ⌘K must always land in the search field.
            Task {
                for delay in [30, 120, 300] where !searchFocused {
                    try? await Task.sleep(for: .milliseconds(delay))
                    searchFocused = true
                }
            }
            highlighted = results.first?.id
        }
        .onChange(of: query) {
            smartQuery = nil
            smartFound = []
            smartStatus = .idle
            highlighted = self.results.first?.id
        }
        .task(id: query) { await searchAfterPause() }
        .task(id: smartQuery) { await runSmartSearch() }
        .onChange(of: results.map(\.id)) { _, ids in
            if highlighted == nil || !ids.contains(highlighted!) { highlighted = ids.first }
        }
        #if os(macOS)
        .onExitCommand(perform: onDismiss)
        #endif
        // Escape closes the palette wherever the focus is, not only from the search field.
        .background {
            Button("Close", action: onDismiss)
                .keyboardShortcut(.cancelAction)
                .hidden()
        }
    }

    private func row(_ item: PaletteItem, isHighlighted: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: item.systemImage)
                .symbolEffect(.bounce, value: isHighlighted && item.id == "smart-search")
                .frame(width: 22)
                .foregroundStyle(isHighlighted ? .primary : .secondary)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(item.title).lineLimit(1)
                    ForEach(item.badges, id: \.self) { badge in
                        Text(badge.title)
                            .font(.system(.caption2, design: .rounded, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(badge.color.opacity(0.22), in: Capsule())
                    }
                }
                if let subtitle = item.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if let secondary = item.secondary {
                Button(secondary.title, systemImage: secondary.systemImage) {
                    onDismiss()
                    secondary.run()
                }
                .controlSize(.small)
                .fixedSize()
            }
            if isHighlighted {
                Image(systemName: "return").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.tint.opacity(isHighlighted ? 0.2 : 0), in: RoundedRectangle(cornerRadius: 8))
        // The highlight glides between rows instead of jumping.
        .animation(.smooth(duration: 0.16), value: isHighlighted)
        .contentShape(Rectangle())
    }

    private func step(_ offset: Int, in results: [PaletteItem]) -> KeyPress.Result {
        guard !results.isEmpty else { return .handled }
        let current = results.firstIndex { $0.id == highlighted } ?? (offset > 0 ? -1 : results.count)
        highlighted = results[min(max(current + offset, 0), results.count - 1)].id
        return .handled
    }

    private func run(_ item: PaletteItem?) {
        guard let item else { return }
        if !item.keepsOpen { onDismiss() }
        item.run()
    }
}
