import Foundation
import MarmotKit
import SwiftUI

/// A shared Nostr user card carried in plain text (`name\nnostr:npub1...` or `nostr:npub1...`),
/// matching Android's `UserShare.kt` wire format so any Nostr client can read it while
/// White Noise clients render a native tappable profile card (#777).
nonisolated struct SharedUser: Equatable, Hashable, Sendable {
    let accountIdHex: String
    let npub: String
    let name: String?

    /// Recognizes a user-share message: the whole body is solely an `npub` reference
    /// (with an optional display-name line above or beside it), nothing else.
    /// Deliberately strict so prose mentioning an `npub` stays ordinary text.
    static func parse(_ text: String) -> Self? {
        guard text.count <= 2_048 else { return nil }
        let lines = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty, lines.count <= 2 else { return nil }

        var matchedRef: (index: Int, accountIdHex: String, npub: String)?
        for (index, line) in lines.enumerated() {
            if let parsed = parseExactNpubLine(line) {
                // Two npubs in one message is a list, not a single profile card.
                if matchedRef != nil { return nil }
                matchedRef = (index, parsed.accountIdHex, parsed.npub)
            }
        }
        guard let ref = matchedRef else { return nil }

        let name: String?
        if lines.count == 2 {
            let otherLine = lines[ref.index == 0 ? 1 : 0]
            guard let sanitized = ContentSanitizer.displayName(otherLine) else { return nil }
            if sanitized.caseInsensitiveCompare(ref.npub) == .orderedSame || Hex.is32Bytes(sanitized) {
                name = nil
            } else {
                name = sanitized
            }
        } else {
            name = nil
        }

        return Self(accountIdHex: ref.accountIdHex, npub: ref.npub, name: name)
    }

    private static func parseExactNpubLine(_ line: String) -> (accountIdHex: String, npub: String)? {
        guard !line.contains(where: \.isWhitespace) else { return nil }
        let lower = line.lowercased()
        let bech32: String
        if lower.hasPrefix("nostr:npub1") {
            bech32 = String(lower.dropFirst("nostr:".count))
        } else if lower.hasPrefix("npub1") {
            bech32 = lower
        } else {
            return nil
        }
        guard let accountIdHex = NostrProfileReference.pubkeyHex(fromBech32: bech32),
              let canonicalNpub = IdentityPresentation.canonicalNpub(accountIdHex: accountIdHex)
        else { return nil }
        return (accountIdHex, canonicalNpub)
    }
}

nonisolated enum SharedUserText {
    /// Formats a Nostr profile share in Android's wire format (`name\nnostr:npub1...`
    /// or `nostr:npub1...` when the name is absent, raw hex, or identical to the npub).
    static func value(name: String?, npub: String) -> String? {
        guard let accountIdHex = NostrProfileReference.pubkeyHex(fromBech32: npub),
              let canonicalNpub = IdentityPresentation.canonicalNpub(accountIdHex: accountIdHex)
        else { return nil }
        let ref = "nostr:\(canonicalNpub)"
        let cleanName = ContentSanitizer.displayName(name).flatMap { sanitized -> String? in
            guard sanitized.caseInsensitiveCompare(canonicalNpub) != .orderedSame,
                  !Hex.is32Bytes(sanitized)
            else { return nil }
            return sanitized
        }
        if let cleanName {
            return "\(cleanName)\n\(ref)"
        }
        return ref
    }

    static func user(from text: String) -> SharedUser? {
        SharedUser.parse(text)
    }

    /// Resolves the outgoing display name strictly from public profile metadata
    /// so device-local private nicknames are never serialized into outgoing messages.
    static func outgoingName(
        publicProfileName: String?,
        searchProfile: UserProfileMetadataFfi?
    ) -> String? {
        if let sanitized = ContentSanitizer.displayName(publicProfileName) {
            return sanitized
        }
        return IdentityPresentation.knownName(
            profile: searchProfile,
            projectedName: nil,
            localAccountLabel: nil
        )
    }
}

/// Tappable Nostr profile card rendered inside a message bubble for shared-user messages.
/// Uses MDK's authoritative `NativeAvatarBubble` asset (or monogram placeholder)
/// instead of legacy remote URL fetches so conversation avatar holds and
/// blocked-identity gates are always respected.
struct SharedUserProfileCard: View {
    @Environment(AppState.self) private var appState

    let user: SharedUser
    let isFromMe: Bool
    let avatarAsset: AvatarAssetFfi?
    let onOpen: () -> Void

    private var resolvedKnownName: String? {
        appState.knownDisplayName(forAccountIdHex: user.accountIdHex) ?? user.name
    }

    private var displayTitle: String {
        IdentityPresentation.text(
            accountIdHex: user.accountIdHex,
            knownName: resolvedKnownName
        )
    }

    private var subtitleNpub: String? {
        IdentityPresentation.subtitleNpub(
            accountIdHex: user.accountIdHex,
            knownName: resolvedKnownName
        )
    }

    private var primaryColor: Color {
        isFromMe ? MessageBubblePalette.sentForeground : Color.primary
    }

    private var secondaryColor: Color {
        MessageBubblePalette.secondaryForeground(isFromMe: isFromMe)
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 12) {
                NativeAvatarBubble(
                    seed: user.accountIdHex,
                    title: displayTitle,
                    asset: avatarAsset,
                    ownerAccountIdHex: user.accountIdHex
                )
                .frame(width: 40, height: 40)

                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle)
                        .font(.headline)
                        .foregroundStyle(primaryColor)
                        .lineLimit(1)
                    if let subtitleNpub {
                        Text(subtitleNpub)
                            .font(.caption.monospaced())
                            .foregroundStyle(secondaryColor)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(secondaryColor)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minWidth: 220, maxWidth: 280, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(displayTitle)
        .accessibilityValue(subtitleNpub ?? "")
    }
}

/// Recipient picker sheet presented from the composer's `+` -> User action.
/// Reuses `RecipientDirectory`, `RecipientQueryModel`, `RecipientUserSearch`,
/// `RecipientPeopleSection`, and `RecipientRow`.
struct SharedUserPickerSheet: View {
    @Environment(AppState.self) private var appState
    let onSelect: (_ name: String?, _ npub: String) -> Void
    let onCancel: () -> Void

    @State private var directory = RecipientDirectory()
    @State private var query = RecipientQueryModel()
    @State private var userSearch = RecipientUserSearch()

    private var browseResults: [RecipientCandidate] {
        let known = RecipientSearch.browse(
            directory.candidates,
            query: query.text,
            excludedAccountIds: [],
            fields: { directory.matchFields(for: $0) }
        )
        return RecipientSearch.merge(
            known: known,
            discovered: userSearch.candidates,
            excludedAccountIds: []
        )
    }

    var body: some View {
        NavigationStack {
            List {
                switch RecipientQueryMode.mode(
                    isBlank: query.isBlank,
                    isIdentifierQuery: query.isIdentifierQuery
                ) {
                case .resolve:
                    RecipientResolutionSection(
                        query: query,
                        excludedAccountIds: [],
                        isBusy: false,
                        onRetry: { query.queryChanged(using: appState) },
                        onSelect: { resolved in
                            guard let npub = IdentityPresentation.canonicalNpub(accountIdHex: resolved.accountIdHex) else {
                                return
                            }
                            let name = SharedUserText.outgoingName(
                                publicProfileName: appState.knownProfileDisplayName(forAccountIdHex: resolved.accountIdHex),
                                searchProfile: nil
                            )
                            onSelect(name, npub)
                        }
                    )
                case .browse, .search:
                    if case .resolved = query.resolution {
                        RecipientResolutionSection(
                            query: query,
                            excludedAccountIds: [],
                            isBusy: false,
                            onRetry: { query.queryChanged(using: appState) },
                            onSelect: { resolved in
                                guard let npub = IdentityPresentation.canonicalNpub(accountIdHex: resolved.accountIdHex) else {
                                    return
                                }
                                let name = SharedUserText.outgoingName(
                                    publicProfileName: appState.knownProfileDisplayName(forAccountIdHex: resolved.accountIdHex),
                                    searchProfile: nil
                                )
                                onSelect(name, npub)
                            }
                        )
                    }
                    RecipientPeopleSection(
                        state: .resolve(
                            candidateCount: browseResults.count,
                            isLoadingDirectory: directory.isLoading,
                            directoryLoadError: directory.loadError,
                            isSearchingNetwork: userSearch.isSearching,
                            trimmedQuery: query.trimmedText
                        ),
                        candidates: browseResults,
                        header: query.isBlank ? "People" : nil,
                        emptyDescription: "Search by name, NIP-05, or paste an npub to share.",
                        onRetryLoad: {
                            Task { await directory.load(using: appState, force: true) }
                        }
                    ) { candidate in
                        Button {
                            guard let npub = IdentityPresentation.canonicalNpub(accountIdHex: candidate.accountIdHex) else {
                                return
                            }
                            let name = SharedUserText.outgoingName(
                                publicProfileName: appState.knownProfileDisplayName(forAccountIdHex: candidate.accountIdHex),
                                searchProfile: candidate.searchProfile
                            )
                            onSelect(name, npub)
                        } label: {
                            RecipientRow(
                                accountIdHex: candidate.accountIdHex,
                                profileOverride: candidate.searchProfile,
                                searchContext: RecipientSearch.resultContext(
                                    for: candidate,
                                    query: query.text
                                )
                            ) {
                                EmptyView()
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                    RecipientUserSearchStatus(
                        isSearching: userSearch.isSearching,
                        isIncomplete: userSearch.isIncomplete,
                        didFail: userSearch.didFail,
                        onRetry: { userSearch.retry(using: appState) }
                    )
                }
            }
            .listStyle(.insetGrouped)
            .searchable(
                text: $query.text,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text("Name, npub, or NIP-05")
            )
            .onChange(of: query.text) { _, newValue in
                query.queryChanged(using: appState)
                userSearch.update(
                    query: newValue,
                    isIdentifierQuery: query.isIdentifierQuery,
                    using: appState
                )
            }
            .navigationTitle("User")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
            }
            .task(id: appState.activeAccountRef) {
                await directory.load(using: appState, force: true)
            }
            .onDisappear {
                query.clear()
                userSearch.cancel()
            }
        }
    }
}
