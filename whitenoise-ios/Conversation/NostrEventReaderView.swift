import MarmotKit
import SwiftUI
import UIKit

/// Native SwiftUI reader for a verified public Nostr post (`note`, `nevent`,
/// or `naddr`). Preserves inline images in their authored positions alongside
/// prose, displays a separate cover image once when present, enforces explicit
/// user consent before any remote image download, preserves reader state across
/// fullscreen viewing and same-account background/foreground transitions,
/// respects the selected app locale, refreshes visible relative Markdown
/// timestamps, and routes ordinary web links through the app's existing
/// confirmation and copy policy.
struct NostrEventReaderView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    let reference: NostrPublicEventReference
    let card: NostrPublicEventCardModel
    let accountScope: String
    var preparsedDocument: MarkdownDocumentFfi?
    var parseMarkdownOverride: (@Sendable (String) async -> MarkdownDocumentFfi)?
    var imageSessionOverride: NostrReaderImageSession?
    var authorDisplayNameOverride: ((String) -> String)?
    var mentionDisplayNameOverride: MarkdownMentionResolver?
    var onOpenExternalURLOverride: ((URL) -> Void)?
    var localeOverride: Locale?
    var timestampNowOverride: (() -> Date)?
    var timestampRefreshSchedulerOverride: RelativeTimestampRefreshScheduler?

    @State private var parsedDocument: MarkdownDocumentFfi?
    @State private var hasCompletedParseAttempt = false
    @State private var isParsingMarkdown = false
    @State private var cachedDocument: NostrEventReaderDocument?
    @State private var ownedImageSession: NostrReaderImageSession
    @State private var ownedTimestampRefreshScheduler: RelativeTimestampRefreshScheduler
    @State private var relativeTimestampTick: UInt64 = 0
    @State private var selectedProfileNpub: String?
    @State private var pendingExternalLink: PendingMessageExternalLink?
    @State private var fullscreenImage: NostrFullscreenImageItem?

    nonisolated static func formattedReaderDate(
        _ date: Date,
        locale: Locale = AppLanguage.currentLocale
    ) -> String {
        date.formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)
        )
    }

    nonisolated static func shouldShowLoadingState(
        hasBody: Bool,
        hasDocument: Bool,
        isParsingMarkdown: Bool,
        hasCompletedParseAttempt: Bool
    ) -> Bool {
        guard hasBody, !hasDocument else { return false }
        return isParsingMarkdown || !hasCompletedParseAttempt
    }

    init(
        reference: NostrPublicEventReference,
        card: NostrPublicEventCardModel,
        accountScope: String,
        preparsedDocument: MarkdownDocumentFfi? = nil,
        parseMarkdownOverride: (@Sendable (String) async -> MarkdownDocumentFfi)? = nil,
        imageSessionOverride: NostrReaderImageSession? = nil,
        authorDisplayNameOverride: ((String) -> String)? = nil,
        mentionDisplayNameOverride: MarkdownMentionResolver? = nil,
        onOpenExternalURLOverride: ((URL) -> Void)? = nil,
        localeOverride: Locale? = nil,
        timestampNowOverride: (() -> Date)? = nil,
        timestampRefreshSchedulerOverride: RelativeTimestampRefreshScheduler? = nil
    ) {
        self.reference = reference
        self.card = card
        self.accountScope = accountScope
        self.preparsedDocument = preparsedDocument
        self.parseMarkdownOverride = parseMarkdownOverride
        self.imageSessionOverride = imageSessionOverride
        self.authorDisplayNameOverride = authorDisplayNameOverride
        self.mentionDisplayNameOverride = mentionDisplayNameOverride
        self.onOpenExternalURLOverride = onOpenExternalURLOverride
        self.localeOverride = localeOverride
        self.timestampNowOverride = timestampNowOverride
        self.timestampRefreshSchedulerOverride = timestampRefreshSchedulerOverride
        _ownedImageSession = State(
            initialValue: imageSessionOverride ?? NostrReaderImageSession(accountScope: accountScope)
        )
        _ownedTimestampRefreshScheduler = State(
            initialValue: timestampRefreshSchedulerOverride ?? RelativeTimestampRefreshScheduler()
        )
    }

    private var activeDocument: MarkdownDocumentFfi? {
        preparsedDocument ?? parsedDocument
    }

    private var showsInitialParseLoading: Bool {
        Self.shouldShowLoadingState(
            hasBody: !card.readerBody.isEmpty,
            hasDocument: activeDocument != nil,
            isParsingMarkdown: isParsingMarkdown,
            hasCompletedParseAttempt: hasCompletedParseAttempt
        )
    }

    private var resolvedLocale: Locale {
        localeOverride ?? AppLanguage.currentLocale
    }

    private var timestampContext: MarkdownTimestampRenderContext {
        MarkdownTimestampRenderContext(
            now: timestampNowOverride?() ?? Date(),
            locale: resolvedLocale,
            timeZone: .autoupdatingCurrent
        )
    }

    private func buildReaderDocument() -> NostrEventReaderDocument {
        NostrEventReaderDocument.build(
            for: card,
            document: activeDocument,
            mentionDisplayName: { entity in
                if let mentionDisplayNameOverride {
                    return mentionDisplayNameOverride(entity)
                }
                return appState.mentionDisplayName(for: entity)
            },
            timestampContext: timestampContext
        )
    }

    private func rebuildReaderDocument() {
        cachedDocument = buildReaderDocument()
    }

    private var activeImageSession: NostrReaderImageSession {
        imageSessionOverride ?? ownedImageSession
    }

    private var activeTimestampScheduler: RelativeTimestampRefreshScheduler {
        timestampRefreshSchedulerOverride ?? ownedTimestampRefreshScheduler
    }

    private var currentAccountScope: String {
        appState.activeAccount?.accountIdHex ?? appState.activeAccountRef ?? ""
    }

    private var resolvedAuthorName: String {
        if let authorDisplayNameOverride {
            return authorDisplayNameOverride(card.authorPubkeyHex)
        }
        return appState.displayName(forAccountIdHex: card.authorPubkeyHex)
    }

    private var authorNpub: String? {
        IdentityPresentation.canonicalNpub(accountIdHex: card.authorPubkeyHex)
    }

    private var isTemporarilyCovered: Bool {
        // `selectedProfileNpub` pushes inside `NavigationStack` without
        // disappearing the outer stack, so it must NOT suppress `onDisappear`
        // invalidation when the reader sheet is swipe-dismissed while the
        // author profile is pushed.
        fullscreenImage != nil || pendingExternalLink != nil
    }

    var body: some View {
        let _ = appState.markdownTimestampClock.formatGeneration
        let session = activeImageSession
        let document = cachedDocument
        let relativeSeconds = document?.timestamps.relativeUnixSeconds ?? []

        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    readerHeader

                    if showsInitialParseLoading {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(L10n.string("Loading Nostr post…"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 8)
                    } else if let document {
                        if document.imageItems.count > 1, !session.hasConsented {
                            remoteImagesConsentBanner(session: session)
                        }

                        ForEach(document.items) { item in
                            readerItemView(
                                item,
                                session: session,
                                showsInlineConsentButton: document.imageItems.count == 1,
                                linkVerdicts: document.linkVerdicts,
                                containsTimestamps: document.timestamps.containsTimestamps
                            )
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .frame(maxWidth: ChatSplitSelection.readableContentWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background(Color(.systemBackground))
            .navigationTitle(card.cardKind.localizedLabel)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    WNIconButton(title: "Close", systemImage: "xmark", chrome: .container) {
                        closeReader()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    WNCopyButton(
                        value: reference.authoredReference,
                        accessibilityTitle: L10n.string("Copy reference")
                    ) { copied in
                        WNCopyIcon(copied: copied)
                            .animation(.default, value: copied)
                    }
                }
            }
            .navigationDestination(item: $selectedProfileNpub) { npub in
                ProfileContentView(npub: npub)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbarRole(.editor)
            }
        }
        .onAppear {
            activeImageSession.updateDisplayScale(displayScale)
            if !showsInitialParseLoading, cachedDocument == nil {
                rebuildReaderDocument()
            }
            syncRelativeTimestampSchedule(
                relativeSeconds: cachedDocument?.timestamps.relativeUnixSeconds ?? [],
                isVisible: true
            )
        }
        .onDisappear {
            syncRelativeTimestampSchedule(relativeSeconds: [], isVisible: false)
            // Presenting fullscreen image or link confirmation temporarily
            // covers the reader on iOS without dismissing it. Keep the image
            // session alive until actual reader dismissal.
            guard !isTemporarilyCovered else { return }
            activeImageSession.invalidate()
        }
        .onChange(of: displayScale) { _, updatedScale in
            activeImageSession.updateDisplayScale(updatedScale)
        }
        .onChange(of: relativeSeconds) { _, updated in
            syncRelativeTimestampSchedule(relativeSeconds: updated, isVisible: true)
        }
        .onChange(of: appState.markdownTimestampClock.generation) { _, _ in
            guard !showsInitialParseLoading else { return }
            rebuildReaderDocument()
        }
        .onChange(of: relativeTimestampTick) { _, _ in
            guard !showsInitialParseLoading else { return }
            rebuildReaderDocument()
        }
        .onChange(of: appState.profileRefreshGeneration) { _, _ in
            guard !showsInitialParseLoading else { return }
            rebuildReaderDocument()
        }
        .onChange(of: card) { _, _ in
            parsedDocument = nil
            hasCompletedParseAttempt = false
            cachedDocument = nil
            if !showsInitialParseLoading {
                rebuildReaderDocument()
            }
        }
        .onChange(of: scenePhase) { _, updatedPhase in
            activeTimestampScheduler.setActive(updatedPhase == .active)
        }
        .onChange(of: currentAccountScope) { _, updatedScope in
            guard !accountScope.isEmpty,
                  updatedScope.caseInsensitiveCompare(accountScope) != .orderedSame
            else { return }
            closeReader()
        }
        .task(id: "\(card.eventIdHex)|\(card.readerBody.hashValue)|\(parsedDocument == nil ? appState.runtimeGeneration : 0)|\(appState.isCurrentClientStarted)") {
            await parseBodyIfNeeded()
        }
        .sheet(item: $pendingExternalLink) { link in
            MessageLinkActionSheet(
                url: link.url,
                displayHost: link.displayHost,
                confirmationReasons: link.confirmationReasons,
                onOpen: link.allowsExternalOpen ? {
                    pendingExternalLink = nil
                    openExternal(link.url)
                } : nil,
                onCopy: {
                    pendingExternalLink = nil
                    if let target = MessageLinkTarget(url: link.url) {
                        MessageLinkCopyAction.copy(target, presenting: appState)
                    }
                },
                onCancel: { pendingExternalLink = nil }
            )
            .appAppearance()
        }
        .fullScreenCover(item: $fullscreenImage) { item in
            NostrEventFullscreenImageView(item: item) {
                fullscreenImage = nil
            }
            .appAppearance()
        }
    }

    private func closeReader() {
        syncRelativeTimestampSchedule(relativeSeconds: [], isVisible: false)
        activeImageSession.invalidate()
        dismiss()
    }

    private func syncRelativeTimestampSchedule(relativeSeconds: [Int64], isVisible: Bool) {
        let scheduler = activeTimestampScheduler
        guard isVisible, !relativeSeconds.isEmpty else {
            scheduler.setRowVisible("reader", isVisible: false)
            scheduler.setActive(false)
            scheduler.cancel()
            scheduler.relativeUnixSeconds = { _ in [] }
            scheduler.refreshRows = { _ in }
            return
        }
        scheduler.relativeUnixSeconds = { rowID in
            rowID == "reader" ? relativeSeconds : []
        }
        scheduler.refreshRows = { _ in
            relativeTimestampTick &+= 1
        }
        scheduler.setRowVisible("reader", isVisible: true)
        scheduler.setActive(scenePhase == .active)
        scheduler.reschedule()
    }

    private var readerHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = card.title, !title.isEmpty {
                Text(verbatim: title)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(alignment: .center, spacing: 6) {
                if let authorNpub {
                    Button {
                        selectedProfileNpub = authorNpub
                    } label: {
                        Text(verbatim: resolvedAuthorName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(L10n.string("Opens author profile"))
                } else {
                    Text(verbatim: resolvedAuthorName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                }

                Text(verbatim: "·")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                Text(verbatim: Self.formattedReaderDate(card.displayDate, locale: resolvedLocale))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)

            Divider()
                .padding(.top, 4)
        }
    }

    private func remoteImagesConsentBanner(
        session: NostrReaderImageSession
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.string("Remote images hidden"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(L10n.string("Remote images load as you scroll once enabled."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            WNButton(
                title: "Load images",
                systemImage: "photo.on.rectangle",
                emphasis: .primary,
                size: .standard
            ) {
                session.grantConsent()
            }
        }
        .padding(12)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: .rect(cornerRadius: 12, style: .continuous)
        )
    }

    @ViewBuilder
    private func readerItemView(
        _ item: NostrEventReaderItem,
        session: NostrReaderImageSession,
        showsInlineConsentButton: Bool,
        linkVerdicts: [URL: MarkdownLinkVerdictFfi],
        containsTimestamps: Bool
    ) -> some View {
        switch item {
        case .markdown(_, let blocks, let quoteDepth, let listIndentDepth):
            wrappedReaderContent(quoteDepth: quoteDepth, listIndentDepth: listIndentDepth) {
                MarkdownMessageView(
                    blocks: blocks,
                    spacing: 10,
                    containsTimestamps: containsTimestamps
                )
                .foregroundStyle(.primary)
                .environment(\.messageTextIsOutgoing, false)
                .environment(\.copyMessageLink, MessageLinkCopyAction(presenting: appState))
                .environment(\.openURL, OpenURLAction { url in
                    handleReaderLink(url, verdicts: linkVerdicts)
                })
            }

        case .image(let imageItem):
            wrappedReaderContent(
                quoteDepth: imageItem.container.quoteDepth,
                listIndentDepth: imageItem.container.listIndentDepth
            ) {
                HStack(alignment: .top, spacing: 6) {
                    if let listMarker = imageItem.container.listMarker {
                        listMarkerView(listMarker)
                            .padding(.top, 2)
                    }
                    NostrReaderImageSlotView(
                        item: imageItem,
                        session: session,
                        showsInlineConsentButton: showsInlineConsentButton,
                        onOpenFullscreen: { loadedImage in
                            fullscreenImage = NostrFullscreenImageItem(
                                id: imageItem.id,
                                image: loadedImage,
                                altText: imageItem.altText
                            )
                        },
                        onOpenLink: imageItem.linkURL.map { linkURL in
                            { _ = handleReaderLink(linkURL, verdicts: linkVerdicts) }
                        }
                    )
                }
            }

        case .tableRow(let row):
            wrappedReaderContent(
                quoteDepth: row.quoteDepth,
                listIndentDepth: row.listIndentDepth
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(row.cells.enumerated()), id: \.element.id) { index, cell in
                        if index > 0 {
                            Divider()
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            if cell.segments.isEmpty {
                                Text(verbatim: "—")
                                    .font(.subheadline)
                                    .foregroundStyle(.tertiary)
                            } else {
                                ForEach(cell.segments) { segment in
                                    switch segment {
                                    case .markdown(_, let blocks):
                                        MarkdownMessageView(
                                            blocks: blocks,
                                            spacing: 8,
                                            containsTimestamps: containsTimestamps
                                        )
                                        .foregroundStyle(.primary)
                                        .environment(\.messageTextIsOutgoing, false)
                                        .environment(\.copyMessageLink, MessageLinkCopyAction(presenting: appState))
                                        .environment(\.openURL, OpenURLAction { url in
                                            handleReaderLink(url, verdicts: linkVerdicts)
                                        })
                                    case .image(let imageItem):
                                        NostrReaderImageSlotView(
                                            item: imageItem,
                                            session: session,
                                            showsInlineConsentButton: showsInlineConsentButton,
                                            requiresScrollVisibility: true,
                                            onOpenFullscreen: { loadedImage in
                                                fullscreenImage = NostrFullscreenImageItem(
                                                    id: imageItem.id,
                                                    image: loadedImage,
                                                    altText: imageItem.altText
                                                )
                                            },
                                            onOpenLink: imageItem.linkURL.map { linkURL in
                                                { _ = handleReaderLink(linkURL, verdicts: linkVerdicts) }
                                            }
                                        )
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: .rect(cornerRadius: 10, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )
            }

        case .plainText(_, let text):
            Text(verbatim: text)
                .font(.body)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func listMarkerView(_ marker: MarkdownDisplayListItem.Marker) -> some View {
        switch marker {
        case .bullet:
            Text(verbatim: "•")
        case .ordered(let label):
            Text(label)
                .monospacedDigit()
        case .task(let done):
            Image(systemName: done ? "checkmark.square" : "square")
                .font(.subheadline)
                .accessibilityLabel(done ? L10n.string("Completed task") : L10n.string("Open task"))
        }
    }

    @ViewBuilder
    private func wrappedReaderContent<Content: View>(
        quoteDepth: Int,
        listIndentDepth: Int,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let clampedQuoteDepth = min(quoteDepth, MarkdownMessageBuilder.maxIndentDepth)
        let leadingIndent = CGFloat(min(listIndentDepth, MarkdownMessageBuilder.maxIndentDepth)) * 18
        if clampedQuoteDepth > 0 {
            HStack(alignment: .top, spacing: 7) {
                ForEach(0..<clampedQuoteDepth, id: \.self) { _ in
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: 3)
                }
                content()
                    .padding(.leading, leadingIndent)
                    .layoutPriority(1)
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            content()
                .padding(.leading, leadingIndent)
        }
    }

    private func parseBodyIfNeeded() async {
        guard preparsedDocument == nil, parsedDocument == nil, !card.readerBody.isEmpty else {
            hasCompletedParseAttempt = true
            if cachedDocument == nil {
                rebuildReaderDocument()
            }
            return
        }
        if let parseMarkdownOverride {
            isParsingMarkdown = true
            let doc = await parseMarkdownOverride(card.readerBody)
            guard !Task.isCancelled else { return }
            parsedDocument = doc
            hasCompletedParseAttempt = true
            isParsingMarkdown = false
            rebuildReaderDocument()
            return
        }
        guard let client = appState.client else {
            // Keep loading state while the runtime is reconnecting so we never
            // flash raw Markdown before MDK can parse the body.
            isParsingMarkdown = false
            return
        }
        isParsingMarkdown = true
        let doc = await client.parseMarkdown(text: card.readerBody)
        guard !Task.isCancelled else { return }
        parsedDocument = doc
        hasCompletedParseAttempt = true
        isParsingMarkdown = false
        rebuildReaderDocument()
    }

    private func handleReaderLink(
        _ url: URL,
        verdicts: [URL: MarkdownLinkVerdictFfi]
    ) -> OpenURLAction.Result {
        if let verdict = verdicts[url] {
            switch MessageLinkPolicy.action(for: url, verdict: verdict) {
            case .openProfile(let npub):
                selectedProfileNpub = npub
                return .handled
            case .openChat(let groupIdHex):
                closeReader()
                appState.presentChat(groupIdHex: groupIdHex)
                return .handled
            case .openExternalDirectly(let target):
                openExternal(target)
                return .handled
            case .confirmExternal(let target, let displayHost, let reasons):
                pendingExternalLink = PendingMessageExternalLink(
                    url: target,
                    displayHost: displayHost,
                    confirmationReasons: reasons,
                    allowsExternalOpen: true
                )
                return .handled
            case .copyOnly(let target, let displayHost, let reasons):
                pendingExternalLink = PendingMessageExternalLink(
                    url: target,
                    displayHost: displayHost,
                    confirmationReasons: reasons,
                    allowsExternalOpen: false
                )
                return .handled
            case .blocked:
                return .discarded
            }
        }
        switch MessageLinkPolicy.action(for: url) {
        case .openProfile(let npub):
            selectedProfileNpub = npub
            return .handled
        case .openChat(let groupIdHex):
            closeReader()
            appState.presentChat(groupIdHex: groupIdHex)
            return .handled
        case .confirmExternal(let external):
            pendingExternalLink = PendingMessageExternalLink(url: external, allowsExternalOpen: true)
            return .handled
        case .copyOnly(let copyable):
            pendingExternalLink = PendingMessageExternalLink(url: copyable, allowsExternalOpen: false)
            return .handled
        case .blocked:
            return .discarded
        }
    }

    private func openExternal(_ url: URL) {
        if let onOpenExternalURLOverride {
            onOpenExternalURLOverride(url)
        } else {
            openURL(url)
        }
    }
}

/// Renders one inline or cover image inside the native Nostr post reader.
/// Never downloads before explicit consent; once loaded, tapping the image
/// opens the fullscreen viewer directly with no second "View image" button.
struct NostrReaderImageSlotView: View {
    let item: NostrReaderImageItem
    let session: NostrReaderImageSession
    var showsInlineConsentButton: Bool = true
    var requiresScrollVisibility: Bool = false
    let onOpenFullscreen: (UIImage) -> Void
    var onOpenLink: (() -> Void)?

    @State private var isVisibleInScrollView = false

    nonisolated static func retryAccessibilityLabel(for altText: String?) -> String {
        guard let altText, !altText.isEmpty else { return L10n.string("Retry") }
        return L10n.formatted("Retry, %@", altText)
    }

    nonisolated static func linkDisplayLabel(for url: URL) -> String {
        MessageLinkTarget(url: url)?.displayText ?? ContentSanitizer.textRun(url.absoluteString)
    }

    nonisolated static func openLinkAccessibilityLabel(for url: URL) -> String {
        L10n.formatted("Open link, %@", linkDisplayLabel(for: url))
    }

    var body: some View {
        let state = session.state(for: item)

        VStack(alignment: .leading, spacing: 6) {
            if !session.hasConsented {
                unconsentedPlaceholder
            } else {
                switch state {
                case .idle, .loading:
                    loadingPlaceholder
                case .loaded(let image):
                    loadedImageView(image)
                case .failed:
                    failedPlaceholder
                }
            }

            if let linkURL = item.linkURL, let onOpenLink {
                linkedImageDestinationButton(url: linkURL, action: onOpenLink)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            if visible {
                isVisibleInScrollView = true
            }
        }
        .task(id: "\(session.loadTaskID(for: item))|\(!requiresScrollVisibility || isVisibleInScrollView)") {
            guard session.hasConsented, !requiresScrollVisibility || isVisibleInScrollView else { return }
            session.loadIfNeeded(item)
        }
    }

    private func linkedImageDestinationButton(url: URL, action: @escaping () -> Void) -> some View {
        let displayLabel = Self.linkDisplayLabel(for: url)
        return Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "link")
                    .font(.caption)
                    .accessibilityHidden(true)
                Text(verbatim: displayLabel)
                    .font(.caption)
                    .underline()
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(Color.accentColor)
            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.openLinkAccessibilityLabel(for: url))
        .accessibilityAddTraits(.isLink)
    }

    @ViewBuilder
    private var unconsentedPlaceholder: some View {
        if showsInlineConsentButton {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(verbatim: item.altText ?? L10n.string("Image"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                WNButton(
                    title: "View image",
                    systemImage: "photo",
                    emphasis: .secondary,
                    size: .standard
                ) {
                    session.grantConsent()
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(.secondarySystemGroupedBackground),
                in: .rect(cornerRadius: 12, style: .continuous)
            )
        } else {
            Button {
                session.grantConsent()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.altText ?? L10n.string("Image"))
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Text(L10n.string("Tap to load images"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(14)
                .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: .rect(cornerRadius: 12, style: .continuous)
                )
                .contentShape(.rect(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.altText ?? L10n.string("Image"))
            .accessibilityHint(L10n.string("Loads remote images in this post"))
        }
    }

    private var loadingPlaceholder: some View {
        VStack(spacing: 8) {
            ProgressView()
            if let altText = item.altText, !altText.isEmpty {
                Text(verbatim: altText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 140)
        .padding(14)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: .rect(cornerRadius: 12, style: .continuous)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.string("Loading image"))
    }

    private func loadedImageView(_ image: UIImage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                onOpenFullscreen(image)
            } label: {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 420)
                    .clipShape(.rect(cornerRadius: 12, style: .continuous))
                    .contentShape(.rect(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.altText ?? L10n.string("Image"))
            .accessibilityHint(L10n.string("Opens fullscreen image"))

            if let altText = item.altText, !altText.isEmpty {
                Text(verbatim: altText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var failedPlaceholder: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.string("Couldn't load image"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let altText = item.altText, !altText.isEmpty {
                        Text(verbatim: altText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            WNButton(
                title: "Retry",
                systemImage: "arrow.clockwise",
                emphasis: .secondary,
                size: .standard
            ) {
                session.retry(item)
            }
            .accessibilityLabel(Self.retryAccessibilityLabel(for: item.altText))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: .rect(cornerRadius: 12, style: .continuous)
        )
    }
}

struct NostrFullscreenImageItem: Identifiable, Equatable {
    let id: String
    let image: UIImage
    let altText: String?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.image === rhs.image && lhs.altText == rhs.altText
    }
}

struct NostrEventFullscreenImageView: View {
    let item: NostrFullscreenImageItem
    let onDismiss: () -> Void

    @State private var showsChrome = true

    var body: some View {
        ZStack(alignment: .topLeading) {
            WNMediaSurface()
                .ignoresSafeArea()

            ZoomableMediaImage(
                image: item.image,
                isSelected: true,
                onTap: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showsChrome.toggle()
                    }
                },
                onZoomChanged: { _ in }
            )
            .ignoresSafeArea()
            .accessibilityLabel(item.altText ?? L10n.string("Image"))

            if showsChrome {
                VStack(alignment: .leading, spacing: 12) {
                    MessageMediaGalleryButton(
                        title: "Close",
                        systemImage: "xmark",
                        action: onDismiss
                    )
                    Spacer(minLength: 0)
                    if let altText = item.altText, !altText.isEmpty {
                        Text(verbatim: altText)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .wnLiftedChrome(in: .rect(cornerRadius: 12, style: .continuous))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .transition(.opacity)
            }
        }
    }
}
