import Observation
import SwiftUI

nonisolated struct EmojiCatalogEntry: Codable, Identifiable, Hashable, Sendable {
    let emoji: String
    let name: String
    let group: Int
    let keywords: [String]
    let nameLowercased: String
    let keywordsLowercased: [String]

    var id: String { emoji }

    enum CodingKeys: String, CodingKey {
        case emoji = "e"
        case name = "n"
        case group = "g"
        case keywords = "k"
    }

    init(emoji: String, name: String, group: Int, keywords: [String]) {
        self.emoji = emoji
        self.name = name
        self.group = group
        self.keywords = keywords
        nameLowercased = name.lowercased()
        keywordsLowercased = keywords.map { $0.lowercased() }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            emoji: try container.decode(String.self, forKey: .emoji),
            name: try container.decode(String.self, forKey: .name),
            group: try container.decode(Int.self, forKey: .group),
            keywords: try container.decode([String].self, forKey: .keywords)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(emoji, forKey: .emoji)
        try container.encode(name, forKey: .name)
        try container.encode(group, forKey: .group)
        try container.encode(keywords, forKey: .keywords)
    }
}

nonisolated enum EmojiCatalogSearch {
    static func results(in entries: [EmojiCatalogEntry], query: String, limit: Int = 120) -> [EmojiCatalogEntry] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return entries }

        return entries.compactMap { entry -> (EmojiCatalogEntry, Int)? in
            var score = 0
            for term in terms {
                if entry.nameLowercased == term {
                    score += 100
                } else if entry.nameLowercased.hasPrefix(term) {
                    score += 60
                } else if entry.nameLowercased.contains(term) {
                    score += 35
                } else if entry.keywordsLowercased.contains(term) {
                    score += 25
                } else if entry.keywordsLowercased.contains(where: { $0.hasPrefix(term) }) {
                    score += 12
                } else {
                    return nil
                }
            }
            return (entry, score)
        }
        .sorted {
            if $0.1 != $1.1 { return $0.1 > $1.1 }
            return $0.0.name < $1.0.name
        }
        .prefix(limit)
        .map(\.0)
    }
}

nonisolated enum CustomEmojiPickerSearch {
    /// Custom emoji whose shortcode, a built-in's product name or an
    /// installed emoji's set title contains every search term.
    static func results(in sendables: [CustomEmojiSendable], query: String) -> [CustomEmojiSendable] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ":")) }
        guard !terms.isEmpty else { return sendables }
        return sendables.filter { sendable in
            var name = sendable.shortcode.name.lowercased()
            switch sendable.artwork {
            case .builtin(let builtin): name += " " + builtin.spokenName.lowercased()
            case .installed(let emoji): name += " " + EmojiSetPresentation.title(emoji).lowercased()
            case .chat: break
            }
            return terms.allSatisfy { $0.isEmpty || name.contains($0) }
        }
    }
}

private struct EmojiCategory: Identifiable {
    let id: Int
    let title: LocalizedStringKey
    let systemImage: String

    static let all = [
        Self(id: 0, title: "Smileys & People", systemImage: "face.smiling"),
        Self(id: 1, title: "People & Body", systemImage: "person.fill"),
        Self(id: 2, title: "Animals & Nature", systemImage: "pawprint.fill"),
        Self(id: 3, title: "Food & Drink", systemImage: "fork.knife"),
        Self(id: 4, title: "Travel & Places", systemImage: "car.fill"),
        Self(id: 5, title: "Activities", systemImage: "soccerball"),
        Self(id: 6, title: "Objects", systemImage: "lightbulb.fill"),
        Self(id: 7, title: "Symbols", systemImage: "heart.fill"),
        Self(id: 8, title: "Flags", systemImage: "flag.fill")
    ]
}

private nonisolated struct EmojiCatalogSnapshot: Sendable {
    let entries: [EmojiCatalogEntry]
    let categories: [Int: [EmojiCatalogEntry]]
    private let positions: [String: Int]

    init(entries: [EmojiCatalogEntry]) {
        self.entries = entries
        categories = Dictionary(grouping: entries, by: \.group)
        positions = Dictionary(entries.indices.lazy.map { (entries[$0].emoji, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func recentEntries(for emoji: [String]) -> [EmojiCatalogEntry] {
        emoji.compactMap { positions[$0].map { entries[$0] } }
    }
}

@Observable
@MainActor
private final class EmojiCatalogStore {
    static let shared = EmojiCatalogStore()

    private(set) var snapshot: EmojiCatalogSnapshot?
    private(set) var didFail = false
    @ObservationIgnored private var loadTask: Task<EmojiCatalogSnapshot?, Never>?

    nonisolated deinit {}

    func load() async {
        guard snapshot == nil, loadTask == nil else { return }
        didFail = false
        guard let url = Bundle.main.url(forResource: "emoji", withExtension: "json") else {
            didFail = true
            return
        }
        let task = Task.detached(priority: .userInitiated) { () -> EmojiCatalogSnapshot? in
            guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
                  let entries = try? JSONDecoder().decode([EmojiCatalogEntry].self, from: data)
            else { return nil }
            return EmojiCatalogSnapshot(entries: entries)
        }
        loadTask = task
        snapshot = await task.value
        loadTask = nil
        didFail = snapshot == nil
    }
}

private enum EmojiRecents {
    static let key = "chat.emoji-picker.recents"
    static let maximumCount = 40

    static var values: [String] {
        UserDefaults.standard.stringArray(forKey: key) ?? AppState.defaultReactions
    }

    static func record(_ emoji: String) {
        var result = values.filter { $0 != emoji }
        result.insert(emoji, at: 0)
        UserDefaults.standard.set(Array(result.prefix(maximumCount)), forKey: key)
    }
}

struct EmojiPickerSheet: View {
    var quickReactions: [String]?
    var onQuickReactionsSave: (([String]) -> Void)?
    /// Custom emoji this conversation holds; picking one passes `:shortcode:`.
    var customEmoji: [CustomEmojiSendable] = []
    /// The account's emoji sets: installed emoji join `customEmoji`, and the
    /// picker offers the set browser. Nil where custom emoji can't be sent.
    var emojiSets: EmojiSetLibrary?
    let onPick: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isConfiguringReactions = false
    @State private var isBrowsingEmojiSets = false

    /// Follows installs made from the browser while the picker is open.
    private var allCustomEmoji: [CustomEmojiSendable] {
        guard let emojiSets else { return customEmoji }
        return CustomEmojiSendCatalog.merging(customEmoji, installed: emojiSets.currentInstalledEmoji)
    }

    var body: some View {
        EmojiPickerContent(
            showsSearchField: true,
            customEmoji: allCustomEmoji,
            onConfigure: quickReactions != nil && onQuickReactionsSave != nil
                ? { isConfiguringReactions = true }
                : nil,
            onBrowseEmojiSets: emojiSets == nil ? nil : { isBrowsingEmojiSets = true }
        ) { emoji in
            onPick(emoji)
            dismiss()
        }
        .environment(\.emojiSetImages, emojiSets?.images)
        .task { await emojiSets?.loadInstalledIfNeeded() }
        .accessibilityAction(.escape) { dismiss() }
        .sheet(isPresented: $isBrowsingEmojiSets) {
            if let emojiSets {
                NavigationStack {
                    EmojiSetBrowserView(library: emojiSets)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button(L10n.string("Done"), systemImage: "checkmark") { isBrowsingEmojiSets = false }
                            }
                        }
                }
                .environment(\.emojiSetImages, emojiSets.images)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
            }
        }
        .sheet(isPresented: $isConfiguringReactions) {
            if let quickReactions, let onQuickReactionsSave {
                NavigationStack {
                    QuickReactionEditorView(
                        quickReactions: quickReactions,
                        onSave: onQuickReactionsSave
                    )
                }
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

private struct QuickReactionEditorView: View {
    let onSave: ([String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: [String]
    @State private var editingIndex: Int?

    init(
        quickReactions: [String],
        onSave: @escaping ([String]) -> Void
    ) {
        self.onSave = onSave
        _draft = State(initialValue: QuickReactionChoices.normalize(quickReactions))
    }

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            HStack(spacing: 0) {
                ForEach(Array(draft.enumerated()), id: \.offset) { index, emoji in
                    Button {
                        editingIndex = index
                    } label: {
                        Text(emoji)
                            .font(.system(size: 32))
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.formatted("Change quick reaction %lld", Int64(index + 1)))
                }
            }
            .padding(6)
            .frame(maxWidth: 360)
            .compatibleInputCapsuleChrome(interactive: false)

            Text("Tap a reaction to replace it. These six reactions appear first when you open message actions.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Spacer()
            Spacer()
        }
        .padding()
        .navigationTitle("Customize reactions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Reset") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        draft = AppState.defaultReactions
                    }
                }
                .disabled(draft == AppState.defaultReactions)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", systemImage: "checkmark") {
                    onSave(draft)
                    dismiss()
                }
            }
        }
        .navigationDestination(
            isPresented: Binding(
                get: { editingIndex != nil },
                set: { if !$0 { editingIndex = nil } }
            )
        ) {
            EmojiPickerContent(showsSearchField: true) { emoji in
                guard let editingIndex, draft.indices.contains(editingIndex) else { return }
                draft = QuickReactionChoices.replacing(draft, at: editingIndex, with: emoji)
                self.editingIndex = nil
            }
            .navigationTitle("Choose reaction")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

struct ComposerEmojiPanel: View {
    let onPick: (String) -> Void
    let onDeleteBackward: () -> Void

    var body: some View {
        EmojiPickerContent(
            showsSearchField: false,
            onDeleteBackward: onDeleteBackward,
            onPick: onPick
        )
        .background(Color(.systemBackground))
    }
}

private struct EmojiPickerContent: View {
    private static let standardColumns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 8)
    private static let accessibilityColumns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 6)

    let showsSearchField: Bool
    var customEmoji: [CustomEmojiSendable] = []
    var onConfigure: (() -> Void)?
    var onBrowseEmojiSets: (() -> Void)?
    var onDeleteBackward: (() -> Void)?
    let onPick: (String) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private let catalog = EmojiCatalogStore.shared
    @State private var query = ""

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if showsSearchField {
                    HStack(spacing: 4) {
                        searchField
                        if let onBrowseEmojiSets {
                            Button(action: onBrowseEmojiSets) {
                                Image(systemName: "square.grid.3x3.square")
                                    .frame(width: 44, height: 44)
                                    .compatibleInputCircleChrome()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.string("Emoji Sets"))
                        }
                        if let onConfigure {
                            Button(action: onConfigure) {
                                Image(systemName: "gearshape")
                                    .frame(width: 44, height: 44)
                                    .compatibleInputCircleChrome()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Customize reactions")
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 8)
                }
                emojiGrid
                Divider()
                EmojiCategoryRail(
                    hasCustomEmoji: !customEmoji.isEmpty,
                    proxy: proxy,
                    onDeleteBackward: onDeleteBackward
                )
            }
        }
        .task { await catalog.load() }
    }

    private var searchField: some View {
        WNSearchField(query: $query, prompt: "Search emoji")
    }

    private var columns: [GridItem] {
        dynamicTypeSize.isAccessibilitySize ? Self.accessibilityColumns : Self.standardColumns
    }

    @ViewBuilder
    private var emojiGrid: some View {
        if catalog.snapshot == nil, !catalog.didFail {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if catalog.didFail {
            ContentUnavailableView(
                L10n.string("Emoji unavailable"),
                systemImage: "face.dashed",
                description: Text(L10n.string("The emoji catalog could not be loaded."))
            )
        } else if let snapshot = catalog.snapshot {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12, pinnedViews: [.sectionHeaders]) {
                    if !query.isEmpty {
                        let customResults = CustomEmojiPickerSearch.results(in: customEmoji, query: query)
                        if !customResults.isEmpty {
                            customEmojiSection(header: EmojiSectionHeader(title: "Custom"), entries: customResults)
                        }
                        emojiSection(
                            title: "Search results",
                            entries: EmojiCatalogSearch.results(in: snapshot.entries, query: query)
                        )
                    } else {
                        let customGroups = EmojiSetPresentation.pickerGroups(customEmoji)
                        if !customGroups.other.isEmpty {
                            customEmojiSection(header: EmojiSectionHeader(title: "Custom"), entries: customGroups.other)
                                .id("custom")
                        }
                        ForEach(Array(customGroups.sets.enumerated()), id: \.element.id) { index, group in
                            customEmojiSection(header: EmojiSectionHeader(verbatim: group.title), entries: group.emoji)
                                .id(customGroups.other.isEmpty && index == 0 ? "custom" : "set-\(group.id)")
                        }
                        let recentEntries = snapshot.recentEntries(for: EmojiRecents.values)
                        if !recentEntries.isEmpty {
                            emojiSection(title: "Recently used", entries: recentEntries)
                                .id("recent")
                        }
                        ForEach(EmojiCategory.all) { category in
                            emojiSection(
                                title: category.title,
                                entries: snapshot.categories[category.id] ?? []
                            )
                            .id("category-\(category.id)")
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }
        }
    }

    private func emojiSection(
        title: LocalizedStringKey,
        entries: [EmojiCatalogEntry]
    ) -> some View {
        Section {
            LazyVGrid(columns: columns, spacing: 5) {
                ForEach(entries) { entry in
                    Button {
                        EmojiRecents.record(entry.emoji)
                        onPick(entry.emoji)
                    } label: {
                        Text(entry.emoji)
                            .font(.system(size: 29))
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(entry.name)
                }
            }
        } header: {
            EmojiSectionHeader(title: title)
        }
    }

    /// Images from this conversation or an installed set; the shortcode is
    /// the spoken name.
    private func customEmojiSection(header: EmojiSectionHeader, entries: [CustomEmojiSendable]) -> some View {
        Section {
            LazyVGrid(columns: columns, spacing: 5) {
                ForEach(entries) { entry in
                    Button {
                        onPick(entry.token)
                    } label: {
                        CustomEmojiPickerImage(sendable: entry)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: entry.shortcode.name))
                    .accessibilityHint(L10n.string("Custom emoji"))
                }
            }
        } header: {
            header
        }
    }
}

/// Owns `selectedCategory` so tapping a category button only re-renders the
/// rail and scrolls the grid without invalidating the grid's view body.
private struct EmojiCategoryRail: View {
    let hasCustomEmoji: Bool
    let proxy: ScrollViewProxy
    let onDeleteBackward: (() -> Void)?

    @State private var selectedCategory = 0

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    if hasCustomEmoji {
                        railButton(systemImage: "face.smiling.inverse", selected: false) {
                            withAnimation(.smooth) { proxy.scrollTo("custom", anchor: .top) }
                        }
                        .accessibilityLabel(L10n.string("Custom emoji"))
                    }
                    railButton(systemImage: "clock.fill", selected: false) {
                        withAnimation(.smooth) { proxy.scrollTo("recent", anchor: .top) }
                    }
                    ForEach(EmojiCategory.all) { category in
                        railButton(systemImage: category.systemImage, selected: selectedCategory == category.id) {
                            selectedCategory = category.id
                            withAnimation(.smooth) { proxy.scrollTo("category-\(category.id)", anchor: .top) }
                        }
                        .accessibilityLabel(Text(category.title))
                    }
                }
                .padding(4)
            }
            if let onDeleteBackward {
                Divider()
                    .frame(height: 30)
                Button(action: onDeleteBackward) {
                    Image(systemName: "delete.left.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 46, height: 46)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.string("Delete"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .compatibleInputCapsuleChrome(interactive: false)
        .padding(.horizontal, 8)
    }

    private func railButton(
        systemImage: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .frame(width: 44, height: 44)
                .background(selected ? Color(.tertiarySystemFill) : .clear, in: .circle)
        }
        .buttonStyle(.plain)
    }
}

/// Pinned over scrolling emoji, so it keeps a background; the capsule and inset
/// keep the title off the edges.
private struct EmojiSectionHeader: View {
    private let text: Text

    init(title: LocalizedStringKey) {
        text = Text(title)
    }

    /// A set title is peer text, shown as written.
    init(verbatim: String) {
        text = Text(verbatim: verbatim)
    }

    var body: some View {
        text
            .lineLimit(1)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 7)
            .padding(.horizontal, 12)
            .background(.bar, in: .capsule)
    }
}
