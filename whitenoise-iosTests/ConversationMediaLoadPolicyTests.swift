import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

/// What a conversation lets a media load do when the user didn't tap it.
@MainActor
struct ConversationMediaLoadPolicyTests {
    /// A pending invite's media never loads on its own, whatever the settings:
    /// the inviter picked the host. A tap still loads, and acceptance re-keys
    /// the held loads so they run.
    @Test func pendingInviteRefusesAutomaticMediaLoadsButNotTaps() async throws {
        let pending = ConversationViewModel(appState: AppState.test(), group: group(name: "invited", pendingConfirmation: true))
        let accepted = ConversationViewModel(appState: AppState.test(), group: group(name: "joined"))
        let bytes = Data("photo".utf8)
        let automatic = photo(demand: .automatic, localData: bytes)

        #expect(!pending.allowsAutomaticMediaLoads)
        #expect(await readError(pending, automatic) == .unavailable)
        #expect(await pending.admitAutomaticAttachment(for: photo(demand: .automatic)) == nil)
        #expect(try await pending.data(for: photo(demand: .explicit, localData: bytes)) == bytes)
        #expect(try await accepted.data(for: automatic) == bytes)
        let store = MediaAutoDownloadStore.shared
        #expect(store.attachmentPolicyRevision(allowingAutomaticLoads: false)
            != store.attachmentPolicyRevision(allowingAutomaticLoads: true))
    }

    /// An image read without a tap stops at the composer's decode limit; a tap
    /// reads the whole file.
    @Test func automaticImageReadsStopAtTheDecodeLimit() async throws {
        let viewModel = ConversationViewModel(appState: AppState.test(), group: group(name: "joined"))
        let oversized = Data(count: MediaDraftProcessor.maxImageSourceBytes + 1)

        #expect(await readError(viewModel, photo(demand: .automatic, localData: oversized))
            == .previewLimitExceeded(byteCount: oversized.count))
        let tapped = try await viewModel.data(for: photo(demand: .explicit, localData: oversized))
        #expect(tapped.count == oversized.count)
    }

    /// An invite's avatars and group image stay as initials until the user
    /// taps to load them. The tap covers that chat on that account only.
    @Test(.sharedAvatarCacheAccess) func pendingInviteHoldsAvatarsUntilTheUserTapsToLoad() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "first"
        var invited = group(name: "invited", pendingConfirmation: true)
        invited.imageHashHex = hex("ab")
        var otherInvite = group(name: "other", id: hex("bb"), pendingConfirmation: true)
        otherInvite.imageHashHex = hex("cd")
        let pending = ConversationViewModel(appState: appState, group: invited)
        let other = ConversationViewModel(appState: appState, group: otherInvite)
        let accepted = ConversationViewModel(appState: appState, group: group(name: "joined", id: hex("cc")))

        #expect(!pending.showsAvatars && pending.avatarReveal() != nil)
        #expect(accepted.showsAvatars && accepted.avatarReveal() == nil)

        let tap = try #require(pending.avatarReveal())
        await pending.revealAvatars(tap)
        #expect(pending.showsAvatars && pending.avatarReveal() == nil)
        #expect(!other.showsAvatars)

        appState.activeAccountRef = "second"
        #expect(!pending.showsAvatars)
    }

    @Test(.sharedAvatarCacheAccess) func pendingInviteTapAppliesOnlyToTheDisplayedTarget() async throws {
        let state = AppState.test()
        state.activeAccountRef = "viewer"
        let model = ConversationViewModel(appState: state, group: group(name: "invitation", pendingConfirmation: true))
        var window = conversationWindowSnapshot()
        window.pendingConfirmation = true
        var asset = AvatarAssetFfi(target: "held-invite", reference: nil, availability: .missing,
                                   acquisition: .idle, contentRevision: 0, byteCount: 0)
        window.header.avatarAsset = asset
        model.installConversationWindow(window)
        model.applyBlockedAuthors([])
        #expect(!model.fetchesAvatars)
        let tap = try #require(model.avatarReveal())
        await model.revealAvatars(tap) { _, _, _ in throw CancellationError() }
        #expect(!model.showsAvatars)
        #expect(model.avatarReveal() == tap)
        var requests: [String] = []
        await model.revealAvatars(tap) { _, account, target in
            #expect(account == "viewer")
            requests.append(target)
            asset.acquisition = .queued
            return asset
        }
        #expect(requests == ["held-invite"])
        #expect(model.fetchesAvatars)
        #expect(model.avatarReveal() == nil)
        // This session already revealed the chat. A new MDK hold on a
        // different target still needs a fresh, intentional tap.
        asset.target = "replacement"
        asset.acquisition = .heldForPolicy
        window.header.avatarAsset = asset
        model.installConversationWindow(window)
        #expect(model.avatarReveal() != nil)
        await model.revealAvatars(tap) { _, _, _ in Issue.record("Replayed tap"); return nil }
        asset.acquisition = .heldForBlockedAccount
        window.header.avatarAsset = asset
        model.installConversationWindow(window)
        #expect(model.avatarReveal() == nil)
    }

    /// MDK holds the avatars of a chat this account left or was removed from,
    /// and a blocked peer's picture, until the host asks for them. The app
    /// never asks: those chats fetch nothing, and a blocked person reads as
    /// initials wherever they appear. Until the block list and the header
    /// say whose picture it is, nothing is fetched either.
    @Test func endedChatsAndBlockedPeersFetchNoAvatars() {
        let appState = AppState.test()
        let peer = hex("ee")
        let member = hex("ef")
        let stored = AvatarAssetFfi(target: "target", reference: "ref", availability: .ready,
                                    acquisition: nil, contentRevision: 1, byteCount: 1)
        func identity(_ account: String) -> ConversationIdentityFfi {
            ConversationIdentityFfi(accountIdHex: account, displayName: "Someone",
                                    avatar: .placeholder(stableSeed: account, source: .peerProfile),
                                    hasCachedProfile: true, avatarAsset: stored)
        }
        var window = conversationWindowSnapshot(identities: [identity(peer), identity(member)])
        window.header.selected = ConversationPresentationFfi(
            title: .literal(text: "Peer"), avatar: .remoteImage(url: "https://example.com/a.png", cacheKey: "key"),
            titleSource: .peerProfile, avatarSource: .peerProfile, peerId: peer, resolution: .lastKnown
        )
        let direct = ConversationViewModel(appState: appState, group: group(name: "direct"))
        direct.applyBlockedAuthors([])
        #expect(direct.avatarsHeld)
        direct.applyBlockedAuthors(nil)
        direct.installConversationWindow(window)
        #expect(direct.avatarsHeld)
        #expect(direct.selectedAvatarURL == nil)

        direct.applyBlockedAuthors([])
        #expect(!direct.avatarsHeld)
        #expect(direct.selectedAvatarURL != nil)
        #expect(direct.headerAvatarOwnerAccountIdHex == peer)

        direct.applyBlockedAuthors([peer])
        #expect(direct.avatarsHeld)
        #expect(direct.selectedAvatarURL == nil)
        #expect(direct.identityAvatarAsset(for: peer) == nil)
        #expect(direct.identityAvatarAsset(for: member) == stored)

        let shared = ConversationViewModel(appState: appState, group: group(name: "shared", id: hex("cd")))
        // A group of two with a picture of its own.
        var pair = conversationWindowSnapshot(groupIdHex: hex("cd"))
        pair.header.selected.peerId = peer
        shared.installConversationWindow(pair)
        #expect(shared.headerAvatarOwnerAccountIdHex == nil)
        shared.applyBlockedAuthors([peer])
        #expect(!shared.avatarsHeld)
        #expect(!shared.fetchesAvatar(for: peer) && shared.fetchesAvatar(for: member))

        var left = group(name: "left", id: hex("cc"), selfMembership: .removed)
        left.imageHashHex = hex("ab")
        let removed = ConversationViewModel(appState: appState, group: left)
        removed.installConversationWindow(conversationWindowSnapshot(groupIdHex: left.groupIdHex))
        removed.applyBlockedAuthors([])
        #expect(removed.avatarsHeld)
        #expect(removed.showsAvatars && removed.avatarReveal() == nil)
        #expect(removed.selectedImageHash == nil)
    }

    @Test(.sharedAvatarCacheAccess) func policyHeldAvatarsUseOneExplicitTargetAndFollowWindowUpdates() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "acct-1"
        let peer = hex("aa")
        let member = hex("bb")
        let blockedMember = hex("cc")
        let heldMissing = AvatarAssetFfi(
            target: "opaque-header", reference: nil, availability: .missing,
            acquisition: .heldForPolicy, contentRevision: 0, byteCount: 0
        )
        let heldReady = AvatarAssetFfi(
            target: "opaque-header", reference: "ref", availability: .ready,
            acquisition: .heldForPolicy, contentRevision: 1, byteCount: 128
        )
        let idleMissing = AvatarAssetFfi(
            target: "opaque-header", reference: nil, availability: .missing,
            acquisition: .idle, contentRevision: 0, byteCount: 0
        )

        var dmWindow = conversationWindowSnapshot(groupIdHex: hex("11"))
        dmWindow.header.selected = ConversationPresentationFfi(
            title: .literal(text: "Agent"),
            avatar: .remoteImage(url: "https://blossom.primal.net/avatar.jpg", cacheKey: "k1"),
            titleSource: .peerProfile, avatarSource: .peerProfile, peerId: peer, resolution: .lastKnown
        )
        dmWindow.header.avatarAsset = heldMissing

        let direct = ConversationViewModel(appState: appState, group: group(name: "direct", id: hex("11")))
        direct.installConversationWindow(dmWindow)
        // Before the block list loads, `avatarsHeld` stays true and never offers reveal.
        #expect(direct.avatarsHeld && direct.avatarReveal() == nil)

        direct.applyBlockedAuthors([])
        #expect(!direct.avatarsHeld && direct.avatarReveal() != nil)

        let tap = try #require(direct.avatarReveal())
        #expect(direct.avatarReveal(for: peer) == tap)
        var calls = 0
        await direct.revealAvatars(tap) { _, account, target in
            #expect(account == "acct-1")
            #expect(target == "opaque-header")
            #expect(direct.avatarReveal() == nil)
            calls += 1
            var queued = heldMissing
            queued.acquisition = .queued
            return queued
        }
        #expect(direct.windowHeader?.avatarAsset?.acquisition == .queued)
        #expect(!direct.isHeaderAvatarManuallyRevealed)
        #expect(direct.avatarReveal() == nil)
        await direct.revealAvatars(tap) { _, _, _ in calls += 1; return nil }
        #expect(calls == 1)
        var readyWindow = dmWindow
        readyWindow.header.avatarAsset = heldReady
        direct.installConversationWindow(readyWindow)
        #expect(direct.profileAvatarAsset(for: peer) == heldReady)
        #expect(direct.avatarReveal() == nil)

        // Cached bytes, automatic MDK fetch, blocked peer, or removed chat never offer reveal.
        let cachedDirect = ConversationViewModel(appState: appState, group: group(name: "cached", id: hex("12")))
        var cachedWindow = dmWindow
        cachedWindow.header.avatarAsset = heldReady
        cachedDirect.installConversationWindow(cachedWindow)
        cachedDirect.applyBlockedAuthors([])
        #expect(cachedDirect.avatarReveal() == nil)

        let autoFetchDirect = ConversationViewModel(appState: appState, group: group(name: "auto", id: hex("13")))
        var autoWindow = dmWindow
        autoWindow.header.avatarAsset = idleMissing
        autoFetchDirect.installConversationWindow(autoWindow)
        autoFetchDirect.applyBlockedAuthors([])
        #expect(autoFetchDirect.avatarReveal() == nil)

        let blockedDirect = ConversationViewModel(appState: appState, group: group(name: "blocked", id: hex("14")))
        blockedDirect.installConversationWindow(dmWindow)
        blockedDirect.applyBlockedAuthors([peer])
        #expect(blockedDirect.avatarsHeld && blockedDirect.avatarReveal() == nil)

        let removedDirect = ConversationViewModel(
            appState: appState,
            group: group(name: "removed", id: hex("15"), selfMembership: .removed)
        )
        removedDirect.installConversationWindow(dmWindow)
        removedDirect.applyBlockedAuthors([])
        #expect(removedDirect.avatarsHeld && removedDirect.avatarReveal() == nil)

        // A profile tap binds only that member, never a sibling or the group.
        let heldMemberIdentity = ConversationIdentityFfi(
            accountIdHex: member,
            displayName: "Member",
            avatar: .remoteImage(url: "https://nostr.build/m.png", cacheKey: "km"),
            hasCachedProfile: true,
            avatarAsset: AvatarAssetFfi(
                target: "profile:\(member)", reference: nil, availability: .missing,
                acquisition: .heldForPolicy, contentRevision: 0, byteCount: 0
            )
        )
        let heldBlockedIdentity = ConversationIdentityFfi(
            accountIdHex: blockedMember,
            displayName: "Blocked",
            avatar: .remoteImage(url: "https://nostr.build/b.png", cacheKey: "kb"),
            hasCachedProfile: true,
            avatarAsset: AvatarAssetFfi(
                target: "profile:\(blockedMember)", reference: nil, availability: .missing,
                acquisition: .heldForPolicy, contentRevision: 0, byteCount: 0
            )
        )
        let groupWithMember = ConversationViewModel(appState: appState, group: group(name: "team", id: hex("17")))
        groupWithMember.installConversationWindow(
            conversationWindowSnapshot(groupIdHex: hex("17"), identities: [heldMemberIdentity, heldBlockedIdentity])
        )
        groupWithMember.applyBlockedAuthors([blockedMember])
        #expect(groupWithMember.avatarReveal() == nil)
        #expect(groupWithMember.avatarReveal(for: blockedMember) == nil)
        let memberTap = try #require(groupWithMember.avatarReveal(for: member))
        await groupWithMember.revealAvatars(memberTap) { _, account, target in
            #expect(account == "acct-1")
            #expect(target == heldMemberIdentity.avatarAsset?.target)
            var ready = heldReady
            ready.target = target
            return ready
        }
        #expect(groupWithMember.identityAvatarAsset(for: member)?.reference == "ref")
        #expect(groupWithMember.avatarReveal(for: member) == nil)

        let groupWithOnlyBlocked = ConversationViewModel(appState: appState, group: group(name: "only-blocked", id: hex("18")))
        groupWithOnlyBlocked.installConversationWindow(
            conversationWindowSnapshot(groupIdHex: hex("18"), identities: [heldBlockedIdentity])
        )
        groupWithOnlyBlocked.applyBlockedAuthors([blockedMember])
        #expect(groupWithOnlyBlocked.avatarReveal() == nil)
    }

    @Test(.sharedAvatarCacheAccess) func avatarTapCannotCrossAccountsOrOverwriteNewerState() async throws {
        let state = AppState.test()
        state.activeAccountRef = "a"
        let model = ConversationViewModel(appState: state, group: group(name: "chat"))
        model.applyBlockedAuthors([])
        var window = conversationWindowSnapshot()
        let held = AvatarAssetFfi(target: "opaque", reference: nil, availability: .missing,
                                  acquisition: .heldForPolicy, contentRevision: 0, byteCount: 0)
        window.header.avatarAsset = held
        model.installConversationWindow(window)
        let tap = try #require(model.avatarReveal())
        state.activeAccountRef = "b"
        await model.revealAvatars(tap) { _, _, _ in Issue.record("Wrong viewer"); return nil }
        #expect(model.avatarReveal() == nil)
        state.activeAccountRef = "a"
        var ready = held
        ready.availability = .ready
        ready.reference = "new"
        await model.revealAvatars(tap) { _, _, _ in
            state.activeAccountRef = "b"
            return ready
        }
        #expect(model.windowHeader?.avatarAsset == held)
        state.activeAccountRef = "a"
        await model.revealAvatars(tap) { _, _, _ in throw CancellationError() }
        #expect(model.avatarReveal() != nil)
        await model.revealAvatars(tap) { _, _, _ in
            window.header.avatarAsset = ready
            model.installConversationWindow(window)
            return held
        }
        #expect(model.windowHeader?.avatarAsset == ready)
        #expect(model.avatarReveal() == nil)
    }

    private func photo(demand: AttachmentDemand, localData: Data? = nil) -> MessageMediaAttachment {
        var media = MessageMediaAttachment(
            id: "photo", reference: encryptedMediaReference(sourceEpoch: 1), fileName: "a.jpg",
            mediaType: "image/jpeg", dim: nil, localData: localData,
            localTarget: AttachmentLocalTargetFfi(messageIdHex: hex("01"), sourceMessageIdHex: hex("01"), attachmentIndex: 0)
        )
        media.demand = demand
        return media
    }

    private func readError(_ viewModel: ConversationViewModel, _ media: MessageMediaAttachment) async -> AttachmentReadError? {
        do {
            _ = try await viewModel.data(for: media)
            return nil
        } catch {
            return error as? AttachmentReadError
        }
    }
}
