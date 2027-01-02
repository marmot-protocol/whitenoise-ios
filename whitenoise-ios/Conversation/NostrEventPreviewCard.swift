import MarmotKit
import SwiftUI

struct NostrPresentedEvent: Identifiable, Equatable {
    let reference: NostrPublicEventReference
    let card: NostrPublicEventCardModel
    let accountScope: String

    var id: String { "\(accountScope)|\(reference.stableId)" }
}

/// Renders native public Nostr post preview cards inside a chat message bubble.
/// Observes row visibility so off-screen messages do not trigger relay lookups.
struct NostrEventPreviewCardsSection: View {
    @Environment(AppState.self) private var appState
    @Environment(\.timelineRowVisibility) private var rowVisibility

    let references: [NostrPublicEventReference]
    let isFromMe: Bool
    var storeOverride: NostrPublicEventStore?
    var authorDisplayNameOverride: ((String) -> String)?
    var onCopyReferenceOverride: ((String) -> Void)?
    var onOpenEvent: ((NostrPresentedEvent) -> Void)?

    private var isTimelineRowVisible: Bool { rowVisibility?.isVisible ?? true }
    private var resolvedStore: NostrPublicEventStore { storeOverride ?? appState.nostrPublicEventStore }

    private var accountRef: String { appState.activeAccountRef ?? "" }

    private var accountScope: String {
        appState.activeAccount?.accountIdHex ?? appState.activeAccountRef ?? ""
    }

    private var taskKey: String {
        let refs = references.map(\.stableId).joined(separator: ",")
        return "\(isTimelineRowVisible)|\(accountRef)|\(accountScope)|\(appState.runtimeGeneration)|\(resolvedStore.evictionRevision)|\(refs)"
    }

    var body: some View {
        let _ = appState.markdownTimestampClock.formatGeneration
        VStack(alignment: .leading, spacing: 6) {
            ForEach(references) { reference in
                let state = resolvedStore.state(for: reference, accountScope: accountScope)
                NostrEventPreviewCard(
                    reference: reference,
                    state: state,
                    isFromMe: isFromMe,
                    authorDisplayName: resolvedAuthorDisplayName(for:),
                    onOpen: onOpenEvent.map { openEvent in
                        { card in
                            openEvent(
                                NostrPresentedEvent(
                                    reference: reference,
                                    card: card,
                                    accountScope: accountScope
                                )
                            )
                        }
                    },
                    onRetry: {
                        guard !accountRef.isEmpty, !accountScope.isEmpty else { return }
                        resolvedStore.retry(
                            reference: reference,
                            accountRef: accountRef,
                            accountScope: accountScope,
                            runtimeGeneration: appState.runtimeGeneration,
                            client: appState.client
                        )
                    },
                    onCopyReference: onCopyReferenceOverride
                )
            }
        }
        .padding(.horizontal, MessageBubbleReplyLayout.cardOuterInset)
        .padding(.top, MessageBubbleReplyLayout.cardOuterInset)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .task(id: taskKey) {
            guard isTimelineRowVisible, !accountRef.isEmpty, !accountScope.isEmpty else { return }
            resolvedStore.resolveIfNeeded(
                references: references,
                accountRef: accountRef,
                accountScope: accountScope,
                runtimeGeneration: appState.runtimeGeneration,
                client: appState.client
            )
        }
    }

    private func resolvedAuthorDisplayName(for pubkeyHex: String) -> String {
        if let authorDisplayNameOverride {
            return authorDisplayNameOverride(pubkeyHex)
        }
        return appState.displayName(forAccountIdHex: pubkeyHex)
    }
}

/// One public Nostr post preview card inside a chat bubble. Tapping anywhere on
/// a loaded card opens the native SwiftUI reader; Copy and Retry remain
/// independent controls.
struct NostrEventPreviewCard: View {
    let reference: NostrPublicEventReference
    let state: NostrPublicEventCardState
    let isFromMe: Bool
    var locale: Locale = AppLanguage.currentLocale
    let authorDisplayName: (String) -> String
    var onOpen: ((NostrPublicEventCardModel) -> Void)?
    let onRetry: () -> Void
    var onCopyReference: ((String) -> Void)?

    nonisolated static func formattedCardDate(
        _ date: Date,
        locale: Locale = AppLanguage.currentLocale
    ) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale))
    }

    private var foreground: Color {
        MessageBubblePalette.foreground(isFromMe: isFromMe)
    }

    private var secondaryForeground: Color {
        MessageBubblePalette.secondaryForeground(isFromMe: isFromMe)
    }

    private var cardBackground: Color {
        foreground.opacity(
            isFromMe ? MessageBubbleReplyLayout.sentCardOpacity : MessageBubbleReplyLayout.receivedCardOpacity
        )
    }

    private var retryButtonBackground: Color {
        foreground.opacity(isFromMe ? 0.14 : 0.10)
    }

    private var retryButtonBorder: Color {
        foreground.opacity(isFromMe ? 0.24 : 0.18)
    }

    var body: some View {
        Group {
            switch state {
            case .loaded(let card):
                loadedBody(card)
            case .loading:
                statusBody(
                    message: L10n.string("Loading Nostr post…"),
                    systemImage: nil,
                    showsProgress: true,
                    showsRetry: false
                )
            case .unavailable:
                statusBody(
                    message: L10n.string("Post unavailable"),
                    systemImage: "doc.questionmark",
                    showsProgress: false,
                    showsRetry: true
                )
            case .deleted:
                statusBody(
                    message: L10n.string("Post deleted"),
                    systemImage: "trash",
                    showsProgress: false,
                    showsRetry: false
                )
            case .invalid:
                statusBody(
                    message: L10n.string("Invalid Nostr reference"),
                    systemImage: "exclamationmark.triangle",
                    showsProgress: false,
                    showsRetry: false
                )
            case .failed:
                statusBody(
                    message: L10n.string("Couldn't load Nostr post"),
                    systemImage: "wifi.exclamationmark",
                    showsProgress: false,
                    showsRetry: true
                )
            }
        }
        .background(cardBackground)
        .clipShape(.rect(cornerRadius: MessageBubbleReplyLayout.cardCornerRadius, style: .continuous))
    }

    private func loadedBody(_ card: NostrPublicEventCardModel) -> some View {
        let author = authorDisplayName(card.authorPubkeyHex)
        let dateLabel = Self.formattedCardDate(card.displayDate, locale: locale)

        return ZStack(alignment: .topTrailing) {
            if let onOpen {
                Button {
                    onOpen(card)
                } label: {
                    loadedCardContent(card: card, author: author, dateLabel: dateLabel)
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(loadedAccessibilityLabel(card: card, author: author))
                .accessibilityHint(L10n.string("Opens Nostr post"))
            } else {
                loadedCardContent(card: card, author: author, dateLabel: dateLabel)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(loadedAccessibilityLabel(card: card, author: author))
            }

            copyReferenceButton
        }
    }

    private func loadedCardContent(
        card: NostrPublicEventCardModel,
        author: String,
        dateLabel: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: card.cardKind.systemImage)
                    .font(.caption.weight(.semibold))
                    .accessibilityHidden(true)
                Text(verbatim: card.cardKind.localizedLabel)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(secondaryForeground)
            .padding(.trailing, 38)

            Text(verbatim: "\(author) · \(dateLabel)")
                .font(.caption)
                .foregroundStyle(secondaryForeground)
                .lineLimit(1)
                .padding(.trailing, 38)

            if let title = card.title, !title.isEmpty {
                TimelineSearchText(title, keepsMatchVisible: true)
                    .font(.headline)
                    .foregroundStyle(foreground)
                    .lineLimit(2)
            }

            if let summary = card.summary, !summary.isEmpty {
                TimelineSearchText(summary, keepsMatchVisible: true)
                    .font(.subheadline)
                    .foregroundStyle(foreground.opacity(0.84))
                    .lineLimit(3)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(MessageBubbleReplyLayout.cardOuterInset)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(.rect(cornerRadius: MessageBubbleReplyLayout.cardCornerRadius, style: .continuous))
    }

    private func statusBody(
        message: String,
        systemImage: String?,
        showsProgress: Bool,
        showsRetry: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    if showsProgress {
                        ProgressView()
                            .controlSize(.small)
                            .tint(foreground)
                    } else if let systemImage {
                        Image(systemName: systemImage)
                            .font(.subheadline)
                            .foregroundStyle(secondaryForeground)
                            .accessibilityHidden(true)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: message)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(foreground)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(verbatim: reference.compactLabel)
                            .font(.caption)
                            .foregroundStyle(secondaryForeground)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                copyReferenceButton
            }

            if showsRetry {
                Button(action: onRetry) {
                    Label(L10n.string("Retry"), systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(foreground)
                        .padding(.horizontal, 14)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(retryButtonBackground, in: .capsule)
                        .overlay(
                            Capsule()
                                .strokeBorder(retryButtonBorder, lineWidth: 1)
                        )
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(MessageBubbleReplyLayout.cardOuterInset)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var copyReferenceButton: some View {
        if let onCopyReference {
            Button {
                onCopyReference(reference.authoredReference)
            } label: {
                WNCopyIcon(copied: false)
                    .font(.subheadline)
                    .foregroundStyle(secondaryForeground)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.string("Copy reference"))
        } else {
            WNCopyButton(
                value: reference.authoredReference,
                accessibilityTitle: L10n.string("Copy reference")
            ) { copied in
                WNCopyIcon(copied: copied)
                    .font(.subheadline)
                    .foregroundStyle(secondaryForeground)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
                    .animation(.default, value: copied)
            }
            .buttonStyle(.plain)
        }
    }

    private func loadedAccessibilityLabel(
        card: NostrPublicEventCardModel,
        author: String
    ) -> String {
        var parts = [card.cardKind.localizedLabel]
        if let title = card.title, !title.isEmpty {
            parts.append(title)
        } else if let summary = card.summary, !summary.isEmpty {
            parts.append(summary)
        }
        parts.append(author)
        return parts.joined(separator: ", ")
    }
}
