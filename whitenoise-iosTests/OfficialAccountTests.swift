import Foundation
import MarmotKit
import SwiftUI
import Testing
import UIKit
@testable import whitenoise_ios

struct OfficialAccountPolicyTests {
    @Test func canonicalWhiteNoiseAndSupportKeysMatchHexNpubNprofileAndURIForms() throws {
        // Cross-check Bech32/hex identity agreement for both canonical accounts.
        #expect(
            NostrProfileReference.pubkeyHex(fromBech32: OfficialAccount.whiteNoiseNpub)
                == OfficialAccount.whiteNoiseHex
        )
        #expect(
            NostrProfileReference.npub(fromAccountIdHex: OfficialAccount.whiteNoiseHex)
                == OfficialAccount.whiteNoiseNpub
        )
        #expect(
            NostrProfileReference.pubkeyHex(fromBech32: OfficialAccount.whiteNoiseSupportNpub)
                == OfficialAccount.whiteNoiseSupportHex
        )
        #expect(
            NostrProfileReference.npub(fromAccountIdHex: OfficialAccount.whiteNoiseSupportHex)
                == OfficialAccount.whiteNoiseSupportNpub
        )
        #expect(WhiteNoiseSupportContact.npub == OfficialAccount.whiteNoiseSupportNpub)

        let whiteNoiseNprofile = try #require(
            NostrProfileReference.nprofile(
                fromAccountIdHex: OfficialAccount.whiteNoiseHex,
                relayHints: ["wss://relay.eu.whitenoise.chat"]
            )
        )
        let supportNprofile = try #require(
            NostrProfileReference.nprofile(
                fromAccountIdHex: OfficialAccount.whiteNoiseSupportHex,
                relayHints: []
            )
        )

        for whiteNoiseForm in [
            OfficialAccount.whiteNoiseHex,
            OfficialAccount.whiteNoiseHex.uppercased(),
            "  \(OfficialAccount.whiteNoiseHex)  ",
            OfficialAccount.whiteNoiseNpub,
            OfficialAccount.whiteNoiseNpub.uppercased(),
            "nostr:\(OfficialAccount.whiteNoiseNpub)",
            "NOSTR:\(OfficialAccount.whiteNoiseNpub.uppercased())",
            whiteNoiseNprofile,
            "nostr:\(whiteNoiseNprofile)",
        ] {
            #expect(OfficialAccount.match(whiteNoiseForm) == .whiteNoise)
            #expect(OfficialAccount.isOfficial(whiteNoiseForm))
        }

        for supportForm in [
            OfficialAccount.whiteNoiseSupportHex,
            OfficialAccount.whiteNoiseSupportHex.uppercased(),
            "  \(OfficialAccount.whiteNoiseSupportHex)\n",
            OfficialAccount.whiteNoiseSupportNpub,
            OfficialAccount.whiteNoiseSupportNpub.uppercased(),
            "nostr:\(OfficialAccount.whiteNoiseSupportNpub)",
            supportNprofile,
        ] {
            #expect(OfficialAccount.match(supportForm) == .whiteNoiseSupport)
            #expect(OfficialAccount.isOfficial(supportForm))
        }

        #expect(
            OfficialAccount.match("marmot://profile/\(OfficialAccount.whiteNoiseNpub)")
                == .whiteNoise
        )
        #expect(
            OfficialAccount.match("marmot://profile/\(OfficialAccount.whiteNoiseSupportNpub)")
                == .whiteNoiseSupport
        )
    }

    @Test func rejectsImpersonatorsAndMalformedOrInvalidInputs() throws {
        let impersonatorHex = hex("ab")
        let impersonatorNpub = try #require(NostrProfileReference.npub(fromAccountIdHex: impersonatorHex))
        // Corrupt the last character of the canonical npub checksum.
        let lastChar = OfficialAccount.whiteNoiseNpub.last == "c" ? "d" : "c"
        let corruptedNpub = String(OfficialAccount.whiteNoiseNpub.dropLast()) + lastChar
        // Mixed-case Bech32 is invalid per BIP-173.
        let mixedCaseNpub = "Npub1" + OfficialAccount.whiteNoiseNpub.dropFirst(5)
        // Oversized input past NostrProfileReference's 4096-byte reference limit.
        let oversized = String(repeating: " ", count: 4100) + OfficialAccount.whiteNoiseHex

        for invalidOrNonOfficial in [
            nil,
            "",
            "   ",
            "White Noise",
            "White Noise Support",
            "_@whitenoise.chat",
            impersonatorHex,
            impersonatorNpub,
            "nostr:\(impersonatorNpub)",
            String(OfficialAccount.whiteNoiseHex.dropLast()),
            OfficialAccount.whiteNoiseHex + "00",
            corruptedNpub,
            mixedCaseNpub,
            oversized,
        ] {
            #expect(OfficialAccount.match(invalidOrNonOfficial) == nil)
            #expect(!OfficialAccount.isOfficial(invalidOrNonOfficial))
        }
    }

    @Test func directChatRuleRequiresDirectConversationAndOfficialPeerKey() {
        #expect(
            OfficialAccount.isOfficialDirectChat(
                isDirectMessage: true,
                peerPublicKeyOrReference: OfficialAccount.whiteNoiseHex
            )
        )
        #expect(
            OfficialAccount.isOfficialDirectChat(
                isDirectMessage: true,
                peerPublicKeyOrReference: OfficialAccount.whiteNoiseSupportNpub
            )
        )
        // Named 2-member or multi-member groups never earn the badge even if an official key is present.
        #expect(
            !OfficialAccount.isOfficialDirectChat(
                isDirectMessage: false,
                peerPublicKeyOrReference: OfficialAccount.whiteNoiseHex
            )
        )
        #expect(
            !OfficialAccount.isOfficialDirectChat(
                isDirectMessage: nil,
                peerPublicKeyOrReference: OfficialAccount.whiteNoiseHex
            )
        )
        #expect(
            !OfficialAccount.isOfficialDirectChat(
                isDirectMessage: true,
                peerPublicKeyOrReference: hex("cd")
            )
        )
        #expect(
            !OfficialAccount.isOfficialDirectChat(
                isDirectMessage: true,
                peerPublicKeyOrReference: nil
            )
        )
    }
}

@MainActor
struct OfficialAccountSurfaceTests {
    @Test func chatRowBadgeTracksCanonicalKeyAcrossMissingMetadataNicknamesGroupsAndImpersonators() throws {
        let appState = AppState.test()
        let suiteName = "OfficialAccountTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        appState.profileStore.contactNicknameDefaults = defaults

        let selfAccount = accountSummary("account-1", byte: "11")
        appState.accountStore.accounts = [selfAccount]
        appState.activeAccountRef = selfAccount.label

        let impersonatorHex = hex("ee")
        // Give the impersonator matching local nickname & name, and give White Noise Support a custom nickname.
        appState.setContactNickname("White Noise", forAccountIdHex: impersonatorHex)
        appState.setContactNickname("My Renamed Support", forAccountIdHex: OfficialAccount.whiteNoiseSupportHex)

        // 1. Official White Noise DM before profile metadata loads (fallback title, no profile).
        let officialRow = chatListRow(
            groupIdHex: hex("a1"),
            title: "Unknown user",
            groupName: "",
            conversationKind: .direct
        )
        let officialSelected = ConversationPresentationFfi(
            title: .literal(text: "Unknown user"),
            avatar: .placeholder(stableSeed: OfficialAccount.whiteNoiseHex, source: .peerFallback),
            titleSource: .peerFallback,
            avatarSource: .peerFallback,
            peerId: OfficialAccount.whiteNoiseHex,
            resolution: .lastKnown
        )
        let officialDisplay = SelectedChatPresentation.display(officialSelected, row: officialRow, nickname: nil)
        let officialItem = ChatsListViewModel.Item(
            row: officialRow,
            avatarURL: officialDisplay.avatarURL,
            avatarSeed: officialDisplay.avatarSeed,
            title: officialDisplay.title,
            isTitlePending: true,
            isDirectMessage: officialDisplay.isDirectMessage,
            directPeerAccountIdHex: officialDisplay.directPeerAccountIdHex
        )
        #expect(officialItem.isOfficialAccount)

        // 2. Official Support DM after a local nickname change still earns the badge.
        let supportRow = chatListRow(
            groupIdHex: hex("a2"),
            title: "White Noise Support",
            groupName: "",
            conversationKind: .direct
        )
        let supportSelected = ConversationPresentationFfi(
            title: .literal(text: "White Noise Support"),
            avatar: .placeholder(stableSeed: OfficialAccount.whiteNoiseSupportHex, source: .peerProfile),
            titleSource: .peerProfile,
            avatarSource: .peerProfile,
            peerId: OfficialAccount.whiteNoiseSupportHex,
            resolution: .lastKnown
        )
        let supportDisplay = SelectedChatPresentation.display(
            supportSelected,
            row: supportRow,
            nickname: appState.contactNickname(forAccountIdHex: OfficialAccount.whiteNoiseSupportHex)
        )
        let supportItem = ChatsListViewModel.Item(
            row: supportRow,
            avatarURL: supportDisplay.avatarURL,
            avatarSeed: supportDisplay.avatarSeed,
            title: supportDisplay.title,
            isDirectMessage: supportDisplay.isDirectMessage,
            directPeerAccountIdHex: supportDisplay.directPeerAccountIdHex
        )
        #expect(supportItem.title == "My Renamed Support")
        #expect(supportItem.isOfficialAccount)

        // 3. Impersonator DM with identical name, avatar URL, and matching local nickname stays unbadged.
        let impersonatorRow = chatListRow(
            groupIdHex: hex("a3"),
            title: "White Noise",
            groupName: "",
            avatarUrl: "https://whitenoise.chat/avatar.png",
            conversationKind: .direct
        )
        let impersonatorSelected = ConversationPresentationFfi(
            title: .literal(text: "White Noise"),
            avatar: .remoteImage(url: "https://whitenoise.chat/avatar.png", cacheKey: impersonatorHex),
            titleSource: .peerProfile,
            avatarSource: .peerProfile,
            peerId: impersonatorHex,
            resolution: .lastKnown
        )
        let impersonatorDisplay = SelectedChatPresentation.display(
            impersonatorSelected,
            row: impersonatorRow,
            nickname: appState.contactNickname(forAccountIdHex: impersonatorHex)
        )
        let impersonatorItem = ChatsListViewModel.Item(
            row: impersonatorRow,
            avatarURL: impersonatorDisplay.avatarURL,
            avatarSeed: impersonatorDisplay.avatarSeed,
            title: impersonatorDisplay.title,
            isDirectMessage: impersonatorDisplay.isDirectMessage,
            directPeerAccountIdHex: impersonatorDisplay.directPeerAccountIdHex
        )
        #expect(impersonatorItem.title == "White Noise")
        #expect(!impersonatorItem.isOfficialAccount)

        // 4. Named 2-member group called "White Noise" that includes the official account stays unbadged.
        let namedTwoMemberGroupRow = chatListRow(
            groupIdHex: hex("a4"),
            title: "White Noise",
            groupName: "White Noise",
            conversationKind: .group
        )
        let namedGroupSelected = ConversationPresentationFfi(
            title: .literal(text: "White Noise"),
            avatar: .placeholder(stableSeed: hex("a4"), source: .groupFallback),
            titleSource: .group,
            avatarSource: .groupFallback,
            peerId: OfficialAccount.whiteNoiseHex,
            resolution: .lastKnown
        )
        let namedGroupDisplay = SelectedChatPresentation.display(namedGroupSelected, row: namedTwoMemberGroupRow)
        let namedGroupItem = ChatsListViewModel.Item(
            row: namedTwoMemberGroupRow,
            avatarURL: namedGroupDisplay.avatarURL,
            avatarSeed: namedGroupDisplay.avatarSeed,
            title: namedGroupDisplay.title,
            isDirectMessage: namedGroupDisplay.isDirectMessage,
            directPeerAccountIdHex: namedGroupDisplay.directPeerAccountIdHex
        )
        #expect(!namedGroupItem.isOfficialAccount)
    }

    @Test func conversationHeaderBadgeClearsWhenSwitchingToImpersonatorGroupOrAnotherAccount() throws {
        let appState = AppState.test()
        let suiteName = "OfficialAccountHeaderTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        appState.profileStore.contactNicknameDefaults = defaults
        let firstAccount = accountSummary("account-1", byte: "11")
        let secondAccount = accountSummary("account-2", byte: "22")
        appState.accountStore.accounts = [firstAccount, secondAccount]
        appState.activeAccountRef = firstAccount.label

        // Official DM initial chrome (before viewModel finishes loading) and loaded viewModel.
        let officialDmRecord = group(name: "", id: hex("b1"), admins: [firstAccount.accountIdHex])
        let initialOfficialChrome = ConversationChromePresentation.initial(
            chat: officialDmRecord,
            initialTitle: nil,
            initialMemberCount: 2,
            initialOtherMember: OfficialAccount.whiteNoiseHex
        )
        #expect(initialOfficialChrome.isOfficialAccount)

        let officialVM = ConversationViewModel(
            appState: appState,
            group: officialDmRecord,
            initialOtherMember: OfficialAccount.whiteNoiseHex,
            initialMemberCount: 2
        )
        #expect(officialVM.isOfficialDirectChat)

        // Switching to a DM with an impersonator named "White Noise" clears the badge.
        let impersonatorHex = hex("ee")
        let impersonatorDmRecord = group(name: "", id: hex("b2"), admins: [firstAccount.accountIdHex])
        let initialImpersonatorChrome = ConversationChromePresentation.initial(
            chat: impersonatorDmRecord,
            initialTitle: "White Noise",
            initialMemberCount: 2,
            initialOtherMember: impersonatorHex
        )
        #expect(!initialImpersonatorChrome.isOfficialAccount)

        let impersonatorVM = ConversationViewModel(
            appState: appState,
            group: impersonatorDmRecord,
            initialTitle: "White Noise",
            initialOtherMember: impersonatorHex,
            initialMemberCount: 2
        )
        #expect(!impersonatorVM.isOfficialDirectChat)

        // Switching to a group named "White Noise" (even with the official account as a member) clears the badge.
        let namedGroupRecord = group(name: "White Noise", id: hex("b3"), admins: [firstAccount.accountIdHex])
        let initialGroupChrome = ConversationChromePresentation.initial(
            chat: namedGroupRecord,
            initialTitle: "White Noise",
            initialMemberCount: 2,
            initialOtherMember: OfficialAccount.whiteNoiseHex
        )
        #expect(!initialGroupChrome.isOfficialAccount)

        let namedGroupVM = ConversationViewModel(
            appState: appState,
            group: namedGroupRecord,
            initialTitle: "White Noise",
            initialOtherMember: OfficialAccount.whiteNoiseHex,
            initialMemberCount: 2
        )
        #expect(!namedGroupVM.isOfficialDirectChat)

        // Switching active account preserves strict per-peer key isolation.
        appState.activeAccountRef = secondAccount.label
        let secondAccountSupportRecord = group(name: "", id: hex("b4"), admins: [secondAccount.accountIdHex])
        let secondAccountSupportVM = ConversationViewModel(
            appState: appState,
            group: secondAccountSupportRecord,
            initialOtherMember: OfficialAccount.whiteNoiseSupportHex,
            initialMemberCount: 2
        )
        #expect(secondAccountSupportVM.isOfficialDirectChat)
        #expect(!impersonatorVM.isOfficialDirectChat)
    }

    @Test func windowHeaderUpdateKeepsBadgeAndTitleConsistentBeforeGroupRecordCatchesUp() throws {
        let appState = AppState.test()
        let suiteName = "OfficialAccountWindowTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        appState.profileStore.contactNicknameDefaults = defaults

        let account = accountSummary("account-1", byte: "11")
        appState.accountStore.accounts = [account]
        appState.activeAccountRef = account.label

        let dmGroupID = hex("b5")
        let unnamedDmRecord = group(name: "", id: dmGroupID, admins: [account.accountIdHex])
        let viewModel = ConversationViewModel(
            appState: appState,
            group: unnamedDmRecord,
            initialOtherMember: OfficialAccount.whiteNoiseHex,
            initialMemberCount: 2
        )
        // Pre-snapshot fallback preserves legitimate pre-load official DM badge.
        #expect(viewModel.windowHeader == nil)
        #expect(viewModel.isOfficialDirectChat)

        // Peer-titled 2-member window snapshot (profile or fallback) keeps the Official badge.
        for source in [PresentationSourceFfi.peerProfile, .peerFallback] {
            var peerSnapshot = conversationWindowSnapshot(groupIdHex: dmGroupID, title: "White Noise")
            peerSnapshot.header.memberCount = 2
            peerSnapshot.header.selected.titleSource = source
            peerSnapshot.header.selected.peerId = OfficialAccount.whiteNoiseHex
            viewModel.installConversationWindow(peerSnapshot)
            #expect(viewModel.displayTitle == "White Noise")
            #expect(viewModel.isOfficialDirectChat)
        }

        // Local nicknames in the isolated suite alter only the displayed title, never badge eligibility.
        appState.setContactNickname("Support Desk", forAccountIdHex: OfficialAccount.whiteNoiseHex)
        #expect(viewModel.displayTitle == "Support Desk")
        #expect(viewModel.isOfficialDirectChat)

        // If the 2-member chat is renamed and the window snapshot lands before `group` catches up
        // (`viewModel.group.name` is still empty), the title and badge stay consistent: no badge.
        var renamedSnapshot = conversationWindowSnapshot(groupIdHex: dmGroupID, title: "Team Sync")
        renamedSnapshot.header.memberCount = 2
        renamedSnapshot.header.selected.titleSource = .group
        renamedSnapshot.header.selected.peerId = OfficialAccount.whiteNoiseHex
        viewModel.installConversationWindow(renamedSnapshot)
        #expect(viewModel.group.name.isEmpty)
        #expect(viewModel.displayTitle == "Team Sync")
        #expect(!viewModel.isOfficialDirectChat)

        // Transitioning directly from a pre-snapshot unnamed 2-member record to an ineligible
        // authoritative window snapshot (renamed group or unavailable conversation) clears the badge.
        let transitioningVM = ConversationViewModel(
            appState: appState,
            group: unnamedDmRecord,
            initialOtherMember: OfficialAccount.whiteNoiseHex,
            initialMemberCount: 2
        )
        #expect(transitioningVM.isOfficialDirectChat)
        transitioningVM.installConversationWindow(renamedSnapshot)
        #expect(!transitioningVM.isOfficialDirectChat)

        // Expanding beyond 2 members clears the badge immediately from the window snapshot.
        var expandedSnapshot = conversationWindowSnapshot(groupIdHex: dmGroupID, title: "White Noise")
        expandedSnapshot.header.memberCount = 3
        expandedSnapshot.header.selected.titleSource = .peerProfile
        expandedSnapshot.header.selected.peerId = OfficialAccount.whiteNoiseHex
        viewModel.installConversationWindow(expandedSnapshot)
        #expect(!viewModel.isOfficialDirectChat)

        // Unavailable conversation snapshots never carry the Official badge.
        var unavailableSnapshot = conversationWindowSnapshot(groupIdHex: dmGroupID, title: "White Noise")
        unavailableSnapshot.header.memberCount = 2
        unavailableSnapshot.header.selected.title = .unavailableConversation
        unavailableSnapshot.header.selected.titleSource = .peerProfile
        unavailableSnapshot.header.selected.peerId = OfficialAccount.whiteNoiseHex
        viewModel.installConversationWindow(unavailableSnapshot)
        #expect(!viewModel.isOfficialDirectChat)

        // Impersonator peer IDs never match even with a peer-titled 2-member window snapshot
        // and a matching local nickname.
        let impersonatorHex = hex("ee")
        appState.setContactNickname("White Noise", forAccountIdHex: impersonatorHex)
        var impersonatorSnapshot = conversationWindowSnapshot(groupIdHex: dmGroupID, title: "White Noise")
        impersonatorSnapshot.header.memberCount = 2
        impersonatorSnapshot.header.selected.titleSource = .peerProfile
        impersonatorSnapshot.header.selected.peerId = impersonatorHex
        viewModel.installConversationWindow(impersonatorSnapshot)
        #expect(viewModel.displayTitle == "White Noise")
        #expect(!viewModel.isOfficialDirectChat)
    }
}

@MainActor
struct OfficialAccountBadgeAppearanceTests {
    @Test func badgeContrastMeetsWCAGAAInLightAndDarkModesAndDiffersFromNip05Copy() {
        for (scheme, style) in [(ColorScheme.light, UIUserInterfaceStyle.light),
                                (.dark, .dark)] {
            let ratio = ContrastProbe.ratio(
                foreground: WNNeutralAccent.foreground,
                background: OfficialAccountBadge.background(for: scheme),
                style: style
            )
            #expect(ratio >= 4.5)
        }

        #expect(!OfficialAccountBadge.label.isEmpty)
        #expect(!OfficialAccountBadge.accessibilityLabel.isEmpty)
        #expect(OfficialAccountBadge.accessibilityLabel != L10n.string("Verified address"))
    }

    @Test func badgeAndHeadersRenderAcrossLightDarkAndAccessibilityDynamicType() throws {
        for scheme in [ColorScheme.light, .dark] {
            let regularStandard = renderedSize(
                OfficialAccountBadge(style: .regular)
                    .environment(\.colorScheme, scheme)
                    .environment(\.dynamicTypeSize, .large)
            )
            let compactStandard = renderedSize(
                OfficialAccountBadge(style: .compact)
                    .environment(\.colorScheme, scheme)
                    .environment(\.dynamicTypeSize, .large)
            )
            let regularCapped = renderedSize(
                OfficialAccountBadge(style: .regular)
                    .environment(\.colorScheme, scheme)
                    .environment(\.dynamicTypeSize, OfficialAccountBadge.maximumDynamicType)
            )
            let regularAX5 = renderedSize(
                OfficialAccountBadge(style: .regular)
                    .environment(\.colorScheme, scheme)
                    .environment(\.dynamicTypeSize, .accessibility5)
            )

            #expect(regularStandard.width > 0 && regularStandard.height > 0)
            #expect(compactStandard.width > 0 && compactStandard.height > 0)
            #expect(regularStandard.height >= compactStandard.height)
            #expect(regularCapped.width > regularStandard.width)
            #expect(regularCapped.height > regularStandard.height)
            #expect(regularAX5 == regularCapped)

            // Long localized label ("Официальный") stays within a narrow row beside the avatar at AX5.
            let russianCompactAX5 = withAppLanguage(.russian) {
                renderedSize(
                    OfficialAccountBadge(style: .compact)
                        .environment(\.colorScheme, scheme)
                        .environment(\.dynamicTypeSize, .accessibility5)
                )
            }
            #expect(russianCompactAX5.width > 0 && russianCompactAX5.width <= 240)

            // ProfileIdentityHeader coexists with verified NIP-05 in standard and AX5 Dynamic Type.
            for typeSize in [DynamicTypeSize.large, .accessibility5] {
                let officialProfileSize = renderedSize(
                    ProfileIdentityHeader(
                        name: "White Noise Support",
                        npub: OfficialAccount.whiteNoiseSupportNpub,
                        nostrAddress: "support@whitenoise.chat",
                        isAddressVerified: true,
                        isOfficialAccount: true,
                        avatarDiameter: 80
                    ) { _ in Circle().fill(.secondary) }
                    .frame(width: 320)
                    .environment(\.colorScheme, scheme)
                    .environment(\.dynamicTypeSize, typeSize)
                )
                #expect(officialProfileSize.width > 0 && officialProfileSize.height > 0)
            }
        }

        // ChatRow renders cleanly for an official DM at both standard and AX5 Dynamic Type.
        let appState = AppState.test()
        let suiteName = "OfficialAccountAppearanceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        appState.profileStore.contactNicknameDefaults = defaults
        let officialRow = chatListRow(
            groupIdHex: hex("c1"),
            title: "White Noise Support",
            groupName: "",
            conversationKind: .direct
        )
        let officialItem = ChatsListViewModel.Item(
            row: officialRow,
            avatarURL: nil,
            avatarSeed: OfficialAccount.whiteNoiseSupportHex,
            title: "White Noise Support",
            isDirectMessage: true,
            directPeerAccountIdHex: OfficialAccount.whiteNoiseSupportHex
        )
        #expect(officialItem.isOfficialAccount)
        for scheme in [ColorScheme.light, .dark] {
            for typeSize in [DynamicTypeSize.large, .accessibility5] {
                let rowSize = renderedSize(
                    ChatRow(item: officialItem)
                        .frame(width: 320)
                        .environment(appState)
                        .environment(\.colorScheme, scheme)
                        .environment(\.dynamicTypeSize, typeSize)
                )
                #expect(rowSize.width > 0 && rowSize.height > 0)
            }
        }
    }

    private func renderedSize(_ view: some View) -> CGSize {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        return renderer.uiImage?.size ?? .zero
    }
}
