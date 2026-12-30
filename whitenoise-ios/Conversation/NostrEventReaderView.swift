import MarmotKit
import SwiftUI
import UIKit

/// Native SwiftUI reader for a verified public Nostr post (`note`, `nevent`,
/// or `naddr`). Preserves inline images in their authored positions alongside
/// prose, displays a separate cover image once when present, enforces explicit
/// user consent before any remote image download, and routes ordinary web links
/// through the app's existing confirmation and copy policy.
struct NostrEventReaderView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @Environment(\.openURL) private var openURL

    let reference: NostrPublicEventReference
    let card: NostrPublicEventCardModel
    let accountScope: String
    let runtimeGeneration: Int
    var preparsedDocument: MarkdownDocumentFfi?
    var parseMarkdownOverride: (@Sendable (String) async -> MarkdownDocumentFfi)?
    var imageSessionOverride: NostrReaderImageSession?
    var authorDisplayNameOverride: ((String) -> String)?
    var mentionDisplayNameOverride: MarkdownMentionResolver?
    var onOpenExternalURLOverride: ((URL) -> Void)?

    @State private var parsedDocument: MarkdownDocumentFfi?
    @State private var isParsingMarkdown = false
    @State private var ownedImageSession: NostrReaderImageSession
    @State private var selectedProfileNpub: String?
    @State private var pendingExternalLink: PendingMessageExternalLink?
    @State private var fullscreenImage: NostrFullscreenImageItem?

    init(
        reference: NostrPublicEventReference,
        card: NostrPublicEventCardModel,
        accountScope: String,
        runtimeGeneration: Int,
        preparsedDocument: MarkdownDocumentFfi? = nil,
        parseMarkdownOverride: (@Sendable (String) async -> MarkdownDocumentFfi)? = nil,
        imageSessionOverride: NostrReaderImageSession? = nil,
        authorDisplayNameOverride: ((String) -> String)? = nil,
        mentionDisplayNameOverride: MarkdownMentionResolver? = nil,
        onOpenExternalURLOverride: ((URL) -> Void)? = nil
    ) {
        self.reference = reference
        self.card = card
        self.accountScope = accountScope
        self.runtimeGeneration = runtimeGeneration
        self.preparsedDocument = preparsedDocument
        self.parseMarkdownOverride = parseMarkdownOverride
        self.imageSessionOverride = imageSessionOverride
        self.authorDisplayNameOverride = authorDisplayNameOverride
        self.mentionDisplayNameOverride = mentionDisplayNameOverride
        self.onOpenExternalURLOverride = onOpenExternalURLOverride
        _ownedImageSession = State(
            initialValue: imageSessionOverride ?? NostrReaderImageSession(accountScope: accountScope)
        )
    }

    private var activeDocument: MarkdownDocumentFfi? {
        preparsedDocument ?? parsedDocument
    }

    private var readerDocument: NostrEventReaderDocument {
        NostrEventReaderDocument.build(
            for: card,
            document: activeDocument,
            mentionDisplayName: { entity in
                if let mentionDisplayNameOverride {
                    return mentionDisplayNameOverride(entity)
                }
                return appState.mentionDisplayName(for: entity)
            }
        )
    }

    private var activeImageSession: NostrReaderImageSession {
        imageSessionOverride ?? ownedImageSession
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

    var body: some View {
        let document = readerDocument
        let session = activeImageSession

        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    readerHeader

                    if document.imageItems.count > 1, !session.hasConsented {
                        remoteImagesConsentBanner(imageCount: document.imageItems.count, session: session)
                    }

                    if isParsingMarkdown, document.items.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(L10n.string("Loading Nostr post…"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 8)
                    } else {
                        ForEach(document.items) { item in
                            readerItemView(
                                item,
                                session: session,
                                showsInlineConsentButton: document.imageItems.count == 1,
                                linkVerdicts: document.linkVerdicts
                            )
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color(.systemBackground))
            .navigationTitle(card.cardKind.localizedLabel)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L10n.string("Close")) {
                        session.invalidate()
                        dismiss()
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
        .onDisappear {
            activeImageSession.invalidate()
        }
        .onChange(of: currentAccountScope) { _, updatedScope in
            guard !accountScope.isEmpty,
                  updatedScope.caseInsensitiveCompare(accountScope) != .orderedSame
            else { return }
            activeImageSession.invalidate()
            dismiss()
        }
        .onChange(of: appState.runtimeGeneration) { _, updatedGeneration in
            guard updatedGeneration != runtimeGeneration else { return }
            activeImageSession.invalidate()
            dismiss()
        }
        .task(id: "\(card.eventIdHex)|\(card.readerBody.hashValue)") {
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

    private var readerHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = card.title, !title.isEmpty {
                Text(verbatim: title)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let authorNpub {
                    Button {
                        selectedProfileNpub = authorNpub
                    } label: {
                        Text(verbatim: resolvedAuthorName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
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

                Text(card.displayDate, format: .dateTime.year().month(.abbreviated).day().hour().minute())
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)

            Divider()
                .padding(.top, 4)
        }
    }

    private func remoteImagesConsentBanner(
        imageCount: Int,
        session: NostrReaderImageSession
    ) -> some View {
        _ = imageCount
        return HStack(alignment: .center, spacing: 12) {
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
                size: .compact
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
        linkVerdicts: [URL: MarkdownLinkVerdictFfi]
    ) -> some View {
        switch item {
        case .markdown(_, let blocks):
            MarkdownMessageView(blocks: blocks, spacing: 10)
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
                showsInlineConsentButton: showsInlineConsentButton
            ) { loadedImage in
                fullscreenImage = NostrFullscreenImageItem(
                    id: imageItem.id,
                    image: loadedImage,
                    altText: imageItem.altText
                )
            }

        case .plainText(_, let text):
            Text(verbatim: text)
                .font(.body)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func parseBodyIfNeeded() async {
        guard preparsedDocument == nil, !card.readerBody.isEmpty else { return }
        if let parseMarkdownOverride {
            isParsingMarkdown = true
            let doc = await parseMarkdownOverride(card.readerBody)
            guard !Task.isCancelled else { return }
            parsedDocument = doc
            isParsingMarkdown = false
            return
        }
        guard let client = appState.client else { return }
        isParsingMarkdown = true
        let doc = await client.parseMarkdown(text: card.readerBody)
        guard !Task.isCancelled else { return }
        parsedDocument = doc
        isParsingMarkdown = false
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
                activeImageSession.invalidate()
                dismiss()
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
            activeImageSession.invalidate()
            dismiss()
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
    let onOpenFullscreen: (UIImage) -> Void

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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: session.loadTaskID(for: item)) {
            guard session.hasConsented else { return }
            session.loadIfNeeded(item)
        }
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
                    size: .compact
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
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(L10n.string("Couldn't load image"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            WNButton(
                title: "Retry",
                systemImage: "arrow.clockwise",
                emphasis: .secondary,
                size: .compact
            ) {
                session.retry(item)
            }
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
