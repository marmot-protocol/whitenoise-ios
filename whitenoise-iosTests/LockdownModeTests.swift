import Foundation
import MarmotKit
import Testing
import UIKit
@testable import whitenoise_ios

@MainActor
struct LockdownModeTests {
    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "LockdownModeTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    @Test func lockdownModeStoreRefreshesAndNotifiesOnlyOnTransition() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var enabled = false
        var notifications = 0
        let store = LockdownModeStore(
            defaults: defaults,
            detect: { enabled },
            onChange: { notifications += 1 }
        )

        #expect(!store.isEnabled)
        store.refresh()
        #expect(notifications == 0)

        enabled = true
        store.refresh()
        #expect(store.isEnabled)
        #expect(notifications == 1)

        store.refresh()
        #expect(notifications == 1)

        enabled = false
        store.refresh()
        #expect(!store.isEnabled)
        #expect(!store.isEnabledSnapshot)
        #expect(notifications == 2)

        store.setSimulated(true)
        #expect(store.isEnabled)
        #expect(store.isEnabledSnapshot)

        store.resetOverrides()
        #expect(!store.isEnabled)
        #expect(!store.isEnabledSnapshot)
    }

    @Test func mediaAutoDownloadStoreDeniesAllAutomaticDownloadsUnderLockdownAndRestoresAfter() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var enabled = true
        let lockdown = LockdownModeStore(defaults: defaults, detect: { enabled }, onChange: {})
        let store = MediaAutoDownloadStore(defaults: defaults, lockdownMode: lockdown)
        store.apply(
            MediaConnectivityState.Reading(generation: .max, satisfied: true, networks: [.wifi])
        )

        let lockdownRevision = store.attachmentPolicyRevision
        for type in MediaAutoDownloadType.allCases {
            #expect(!store.shouldAutoDownload(type))
        }
        let denied = store.attachmentPermission(accountID: "acct-1")
        #expect(!denied.images && !denied.videos && !denied.audio && !denied.files)

        // Turning Lockdown Mode off restores the user's saved policy without mutating it.
        enabled = false
        lockdown.refresh()
        #expect(store.attachmentPolicyRevision != lockdownRevision)
        #expect(store.shouldAutoDownload(.image))
        #expect(store.shouldAutoDownload(.video))
        #expect(store.attachmentPermission(accountID: "acct-1").images)
    }

    @Test func linkPreviewAndRemoteGIFStoresFollowModeDefaultsPersistExplicitChoicesAndEnforceContacts() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var enabled = false
        let lockdown = LockdownModeStore(defaults: defaults, detect: { enabled }, onChange: {})
        let linkStore = LinkPreviewSettingsStore(defaults: defaults, lockdownMode: lockdown, onChange: {})
        let gifStore = RemoteGIFLoadingStore(defaults: defaults, lockdownMode: lockdown, onChange: {})
        let account = String(repeating: "a", count: 64)
        let contact = String(repeating: "b", count: 64)
        let stranger = String(repeating: "c", count: 64)
        lockdown.updateContacts([contact], forAccountIdHex: account)

        // With no explicit override, Lockdown Mode controls the default (.acceptedChats vs .off).
        #expect(linkStore.scope == .acceptedChats)
        #expect(gifStore.scope == .acceptedChats)
        #expect(!linkStore.hasCustomScope)
        #expect(!gifStore.hasCustomScope)
        #expect(linkStore.showsPreviews)
        #expect(gifStore.automaticallyLoads)

        enabled = true
        lockdown.refresh()
        #expect(linkStore.scope == .off)
        #expect(gifStore.scope == .off)
        #expect(!linkStore.showsPreviews)
        #expect(!gifStore.automaticallyLoads)

        // Explicit choices persist and override the Lockdown Mode default.
        linkStore.setScope(.contacts)
        gifStore.setScope(.contacts)
        #expect(linkStore.hasCustomScope)
        #expect(gifStore.hasCustomScope)
        #expect(linkStore.showsPreview(forSender: contact, isFromMe: false, viewerAccountKey: account))
        #expect(linkStore.showsPreview(forSender: stranger, isFromMe: true, viewerAccountKey: account))
        #expect(!linkStore.showsPreview(forSender: stranger, isFromMe: false, viewerAccountKey: account))
        #expect(gifStore.loadsAutomatically(forSender: contact, isFromMe: false, viewerAccountKey: account))
        #expect(!gifStore.loadsAutomatically(forSender: stranger, isFromMe: false, viewerAccountKey: account))

        // Turning Lockdown Mode off preserves the explicit choice.
        enabled = false
        lockdown.refresh()
        #expect(linkStore.scope == .contacts)
        #expect(gifStore.scope == .contacts)

        // Resetting restores the mode-appropriate default.
        linkStore.resetToDefault()
        gifStore.resetToDefault()
        #expect(!linkStore.hasCustomScope)
        #expect(!gifStore.hasCustomScope)
        #expect(linkStore.scope == .acceptedChats)
        #expect(gifStore.scope == .acceptedChats)

        enabled = true
        lockdown.refresh()
        #expect(linkStore.scope == .off)
        #expect(gifStore.scope == .off)
    }

    @Test func customEmojiStoreSkipsAutomaticFetchAndDecodeUnderLockdown() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let lockdown = LockdownModeStore(defaults: defaults, detect: { true }, onChange: {})
        var loadedData = false
        var decoded = false
        let store = ConversationCustomEmojiStore(
            scopeProvider: { CustomEmojiScope(accountRef: "acct", runtimeGeneration: 1, groupIdHex: "group") },
            loadData: { _ in
                loadedData = true
                return Data([0x89, 0x50, 0x4E, 0x47])
            },
            decode: { _, _, _ in
                decoded = true
                return nil
            },
            lockdownMode: lockdown
        )

        let ref = MediaAttachmentReferenceFfi(
            locators: [],
            ciphertextSha256: String(repeating: "a", count: 64),
            plaintextSha256: String(repeating: "b", count: 64),
            nonceHex: String(repeating: "c", count: 24),
            fileName: "emoji.png",
            mediaType: "image/png",
            version: .v2,
            sourceEpoch: 1,
            dim: nil,
            thumbhash: nil
        )
        let item = MessageMediaAttachment.displayItems(from: [ref], ownerId: "m1")[0]
        let result = await store.inlineImage(for: item, pixelSize: 32, scale: 2, policyRevision: "rev")

        #expect(result == nil)
        #expect(!loadedData)
        #expect(!decoded)
    }

    @Test func mediaAutoDownloadStoreReportsRestrictedNetworkClassUnderLockdownAndRestoresAfter() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var enabled = false
        let lockdown = LockdownModeStore(defaults: defaults, detect: { enabled }, onChange: {})
        let store = MediaAutoDownloadStore(defaults: defaults, lockdownMode: lockdown)

        #expect(store.runtimeNetworkClass == .unknown)

        store.apply(MediaConnectivityState.Reading(generation: 1, satisfied: false, networks: []))
        #expect(store.runtimeNetworkClass == .offline)

        store.apply(MediaConnectivityState.Reading(generation: 2, satisfied: true, networks: [.wifi]))
        #expect(store.runtimeNetworkClass == .unmetered)

        store.apply(MediaConnectivityState.Reading(generation: 3, satisfied: true, networks: [.mobile]))
        #expect(store.runtimeNetworkClass == .metered)

        store.apply(MediaConnectivityState.Reading(generation: 4, satisfied: true, networks: [.wifi, .metered]))
        #expect(store.runtimeNetworkClass == .metered)

        store.apply(MediaConnectivityState.Reading(generation: 5, satisfied: true, networks: [.wifi]))
        enabled = true
        lockdown.refresh()
        #expect(store.runtimeNetworkClass == .restricted)

        enabled = false
        lockdown.refresh()
        #expect(store.runtimeNetworkClass == .unmetered)
    }

    @Test func giphySearchPreviewsAndActivePlaybackRespectLockdownMode() {
        #expect(GiphySearchPreviewPolicy.allowsAutomaticLoad(lockdownModeEnabled: false, loadRequested: false))
        #expect(!GiphySearchPreviewPolicy.allowsAutomaticLoad(lockdownModeEnabled: true, loadRequested: false))
        #expect(GiphySearchPreviewPolicy.allowsAutomaticLoad(lockdownModeEnabled: true, loadRequested: true))

        // Under Lockdown Mode, an unloaded tile stays enabled so the user can tap to load its preview.
        #expect(GiphySearchPreviewPolicy.isTileEnabled(lockdownModeEnabled: true, loadRequested: false, loadState: .loading))
        #expect(!GiphySearchPreviewPolicy.isTileEnabled(lockdownModeEnabled: true, loadRequested: true, loadState: .loading))
        #expect(GiphySearchPreviewPolicy.isTileEnabled(lockdownModeEnabled: true, loadRequested: true, loadState: .playable))
        #expect(!GiphySearchPreviewPolicy.isTileEnabled(lockdownModeEnabled: false, loadRequested: false, loadState: .loading))

        #expect(!RemoteGiphyPlaybackTransition.shouldStop(isVisible: true, shouldLoad: true))
        #expect(RemoteGiphyPlaybackTransition.shouldStop(isVisible: true, shouldLoad: false))
        #expect(RemoteGiphyPlaybackTransition.shouldStop(isVisible: false, shouldLoad: true))
    }

    @Test func lockdownModeStoreScopesFollowModeDefaultsPersistAndReset() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var enabled = false
        var notifications = 0
        let store = LockdownModeStore(
            defaults: defaults,
            detect: { enabled },
            onChange: { notifications += 1 }
        )

        // Lockdown off -> defaults to .acceptedChats.
        #expect(store.avatarScope == .acceptedChats)
        #expect(store.attachmentScope == .acceptedChats)
        #expect(!store.hasCustomAvatarScope)
        #expect(!store.hasCustomAttachmentScope)

        // Lockdown on -> defaults switch to .off when not explicitly set.
        enabled = true
        store.refresh()
        #expect(store.avatarScope == .off)
        #expect(store.attachmentScope == .off)
        #expect(notifications == 1)

        store.setAvatarScope(.contacts)
        #expect(store.avatarScope == .contacts)
        #expect(store.hasCustomAvatarScope)
        #expect(notifications == 2)

        // Setting the same value is a no-op.
        store.setAvatarScope(.contacts)
        #expect(notifications == 2)

        store.setAttachmentScope(.acceptedChats)
        #expect(store.attachmentScope == .acceptedChats)
        #expect(store.hasCustomAttachmentScope)
        #expect(notifications == 3)

        // Fresh instance reads persisted overrides regardless of Lockdown Mode.
        let reloaded = LockdownModeStore(defaults: defaults, detect: { false }, onChange: {})
        #expect(reloaded.avatarScope == .contacts)
        #expect(reloaded.attachmentScope == .acceptedChats)

        // Resetting restores mode defaults (.off while Lockdown is on, .acceptedChats when off).
        store.resetMediaScopes()
        #expect(store.avatarScope == .off)
        #expect(store.attachmentScope == .off)
        #expect(!store.hasCustomAvatarScope)
        #expect(!store.hasCustomAttachmentScope)
        #expect(notifications == 4)

        enabled = false
        store.refresh()
        #expect(store.avatarScope == .acceptedChats)
        #expect(store.attachmentScope == .acceptedChats)
        #expect(notifications == 5)
    }

    @Test func developerSimulationEnablesLockdownModeAndNotifiesOnTransition() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var systemEnabled = false
        var notifications = 0
        let store = LockdownModeStore(
            defaults: defaults,
            detect: { systemEnabled },
            onChange: { notifications += 1 }
        )

        #expect(!store.isEnabled)
        #expect(!store.isSimulated)

        store.setSimulated(true)
        #expect(store.isEnabled)
        #expect(store.isSimulated)
        #expect(!store.systemIsEnabled)
        #expect(notifications == 1)

        // System transition while simulated does not double-notify because effective state is unchanged.
        systemEnabled = true
        store.refresh()
        #expect(store.isEnabled)
        #expect(store.systemIsEnabled)
        #expect(notifications == 1)

        // Turning off simulation while system Lockdown Mode is still on keeps Lockdown Mode active.
        store.setSimulated(false)
        #expect(store.isEnabled)
        #expect(!store.isSimulated)
        #expect(notifications == 1)

        // Turning off system Lockdown Mode then notifies.
        systemEnabled = false
        store.refresh()
        #expect(!store.isEnabled)
        #expect(notifications == 2)
    }

    @Test func lockdownAvatarPolicyMatrix() {
        // .off: only manual reveal allows.
        #expect(!LockdownAvatarPolicy.allowsAvatar(
            scope: .off, isOwnAccount: true, isContact: true, isManuallyRevealed: false
        ))
        #expect(LockdownAvatarPolicy.allowsAvatar(
            scope: .off, isOwnAccount: false, isContact: false, isManuallyRevealed: true
        ))

        // .contacts: own account, contacts, and manual reveals allow; strangers wait.
        #expect(LockdownAvatarPolicy.allowsAvatar(
            scope: .contacts, isOwnAccount: true, isContact: false, isManuallyRevealed: false
        ))
        #expect(LockdownAvatarPolicy.allowsAvatar(
            scope: .contacts, isOwnAccount: false, isContact: true, isManuallyRevealed: false
        ))
        #expect(!LockdownAvatarPolicy.allowsAvatar(
            scope: .contacts, isOwnAccount: false, isContact: false, isManuallyRevealed: false
        ))
        #expect(LockdownAvatarPolicy.allowsAvatar(
            scope: .contacts, isOwnAccount: false, isContact: false, isManuallyRevealed: true
        ))

        // .acceptedChats: all accepted chats allow.
        #expect(LockdownAvatarPolicy.allowsAvatar(
            scope: .acceptedChats, isOwnAccount: false, isContact: false, isManuallyRevealed: false
        ))
    }

    @Test func avatarManualRevealStoreIsolatesAccountsAndClears() {
        let reveals = AvatarManualRevealStore()
        let acctA = String(repeating: "a", count: 64)
        let acctB = String(repeating: "b", count: 64)
        let peer = String(repeating: "c", count: 64)
        let group = String(repeating: "d", count: 64)

        reveals.revealChat(account: acctA, groupIdHex: group, directPeerAccountIdHex: peer)
        #expect(reveals.isChatRevealed(account: acctA, groupIdHex: group))
        #expect(reveals.isProfileRevealed(account: acctA, profileAccountIdHex: peer))
        #expect(!reveals.isChatRevealed(account: acctB, groupIdHex: group))
        #expect(!reveals.isProfileRevealed(account: acctB, profileAccountIdHex: peer))

        reveals.revealProfile(account: acctB, profileAccountIdHex: peer)
        #expect(reveals.isProfileRevealed(account: acctB, profileAccountIdHex: peer))

        reveals.clear(account: acctA)
        #expect(!reveals.isChatRevealed(account: acctA, groupIdHex: group))
        #expect(!reveals.isProfileRevealed(account: acctA, profileAccountIdHex: peer))
        #expect(reveals.isProfileRevealed(account: acctB, profileAccountIdHex: peer))

        reveals.clearAll()
        #expect(!reveals.isProfileRevealed(account: acctB, profileAccountIdHex: peer))
    }

    @Test func mediaAutoDownloadStoreHonorsLockdownScopesAndRestoresBaseline() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var enabled = true
        let lockdown = LockdownModeStore(defaults: defaults, detect: { enabled }, onChange: {})
        let store = MediaAutoDownloadStore(
            defaults: defaults,
            lockdownMode: lockdown,
            externalContactsSyncNeeded: { false }
        )
        let account = String(repeating: "1", count: 64)
        let contact = String(repeating: "2", count: 64)
        let stranger = String(repeating: "3", count: 64)
        store.setActiveAccount(account)
        store.apply(MediaConnectivityState.Reading(generation: 1, satisfied: true, networks: [.wifi]))
        lockdown.updateContacts([contact], forAccountIdHex: account)

        let baseline = AutomaticFetchPolicyFfi(
            images: .always,
            videos: .unmeteredOnly,
            audio: .always,
            files: .unmeteredOnly,
            remoteAvatars: .always,
            senderAudience: .allMembers,
            hostPolicy: .trustedServersOnly
        )

        // Strict Lockdown (.off / .off) reports .restricted.
        #expect(store.runtimeNetworkClass == .restricted)
        #expect(store.isRestrictedByLockdownMode)
        #expect(!store.shouldAutoDownload(.image, senderAccountIdHex: contact))

        // Avatars = .contacts, Attachments = .off.
        lockdown.setAvatarScope(.contacts)
        #expect(store.runtimeNetworkClass == .unmetered)
        #expect(store.isRestrictedByLockdownMode)
        let avatarsOnlyUpdate = store.automaticFetchPolicy(accountID: account, existing: baseline)
        #expect(!avatarsOnlyUpdate.clearsBaseline)
        let avatarsOnlyPolicy = avatarsOnlyUpdate.policy
        #expect(avatarsOnlyPolicy.images == .never)
        #expect(avatarsOnlyPolicy.videos == .never)
        #expect(avatarsOnlyPolicy.audio == .never)
        #expect(avatarsOnlyPolicy.files == .never)
        #expect(avatarsOnlyPolicy.remoteAvatars == .always)
        #expect(avatarsOnlyPolicy.senderAudience == .trustedOnly)
        #expect(avatarsOnlyPolicy.hostPolicy == .trustedServersOnly)

        // Avatars = .off, Attachments = .contacts.
        lockdown.setAvatarScope(.off)
        lockdown.setAttachmentScope(.contacts)
        #expect(store.runtimeNetworkClass == .unmetered)
        #expect(!store.isRestrictedByLockdownMode)
        #expect(store.shouldAutoDownload(.image, senderAccountIdHex: contact))
        #expect(store.shouldAutoDownload(.image, senderAccountIdHex: stranger, isFromMe: true))
        #expect(!store.shouldAutoDownload(.image, senderAccountIdHex: stranger))
        let contactsAttachmentsUpdate = store.automaticFetchPolicy(accountID: account, existing: avatarsOnlyPolicy)
        #expect(!contactsAttachmentsUpdate.clearsBaseline)
        let contactsAttachmentsPolicy = contactsAttachmentsUpdate.policy
        #expect(contactsAttachmentsPolicy.images == .always)
        #expect(contactsAttachmentsPolicy.remoteAvatars == .never)
        #expect(contactsAttachmentsPolicy.senderAudience == .trustedOnly)
        #expect(contactsAttachmentsPolicy.hostPolicy == .trustedServersOnly)

        // Mixed: Avatars = .contacts, Attachments = .acceptedChats keeps MDK remoteAvatars `.never`
        // so MDK cannot auto-fetch non-contact avatars while attachments use `.allMembers`.
        lockdown.setAvatarScope(.contacts)
        lockdown.setAttachmentScope(.acceptedChats)
        let mixedContactsAvatars = store.automaticFetchPolicy(accountID: account, existing: contactsAttachmentsPolicy)
        #expect(!mixedContactsAvatars.clearsBaseline)
        #expect(mixedContactsAvatars.policy.images == .always)
        #expect(mixedContactsAvatars.policy.remoteAvatars == .never)
        #expect(mixedContactsAvatars.policy.senderAudience == .allMembers)
        #expect(mixedContactsAvatars.policy.hostPolicy == .trustedServersOnly)

        // Mixed: Avatars = .acceptedChats, Attachments = .contacts keeps MDK `.trustedOnly`
        // for attachments (while NativeAvatarBubble fetches `.heldForPolicy` avatars explicitly).
        lockdown.setAvatarScope(.acceptedChats)
        lockdown.setAttachmentScope(.contacts)
        let mixedAllAvatars = store.automaticFetchPolicy(accountID: account, existing: mixedContactsAvatars.policy)
        #expect(!mixedAllAvatars.clearsBaseline)
        #expect(mixedAllAvatars.policy.images == .always)
        #expect(mixedAllAvatars.policy.remoteAvatars == .always)
        #expect(mixedAllAvatars.policy.senderAudience == .trustedOnly)
        #expect(mixedAllAvatars.policy.hostPolicy == .trustedServersOnly)

        // Avatars = .acceptedChats, Attachments = .off allows sender locators for avatars only.
        lockdown.setAvatarScope(.acceptedChats)
        lockdown.setAttachmentScope(.off)
        let allAvatarsPolicy = store.automaticFetchPolicy(accountID: account, existing: mixedAllAvatars.policy).policy
        #expect(allAvatarsPolicy.images == .never)
        #expect(allAvatarsPolicy.remoteAvatars == .always)
        #expect(allAvatarsPolicy.senderAudience == .allMembers)
        #expect(allAvatarsPolicy.hostPolicy == .allowSenderLocators)

        // Avatars = .acceptedChats, Attachments = .acceptedChats restores baseline and flags clearsBaseline.
        lockdown.setAttachmentScope(.acceptedChats)
        #expect(store.shouldAutoDownload(.image, senderAccountIdHex: stranger))
        let allChatsUpdate = store.automaticFetchPolicy(accountID: account, existing: allAvatarsPolicy)
        #expect(allChatsUpdate.clearsBaseline)
        #expect(allChatsUpdate.policy.images == .always)
        #expect(allChatsUpdate.policy.remoteAvatars == .always)
        #expect(allChatsUpdate.policy.senderAudience == .allMembers)
        #expect(allChatsUpdate.policy.hostPolicy == .trustedServersOnly)

        // Applying clearsBaseline removes the stored baseline key so future defaults track MDK's existing policy.
        store.didApplyAutomaticFetchPolicy(accountID: account, clearsBaseline: allChatsUpdate.clearsBaseline)
        let customMdkPolicy = AutomaticFetchPolicyFfi(
            images: .always,
            videos: .unmeteredOnly,
            audio: .always,
            files: .unmeteredOnly,
            remoteAvatars: .unmeteredOnly,
            senderAudience: .allMembers,
            hostPolicy: .allowSenderLocators
        )
        let afterClear = store.automaticFetchPolicy(accountID: account, existing: customMdkPolicy).policy
        #expect(afterClear.remoteAvatars == .unmeteredOnly)
        #expect(afterClear.hostPolicy == .allowSenderLocators)
    }

    @Test func avatarExplicitFallbackPolicyMatrix() {
        func asset(_ acquisition: AvatarAcquisitionStateFfi?) -> AvatarAssetFfi {
            AvatarAssetFfi(
                target: "profile:abc",
                reference: nil,
                availability: .missing,
                acquisition: acquisition,
                contentRevision: 0,
                byteCount: 0
            )
        }

        // Only mixed avatar/attachment scopes enable non-manual fallback; default
        // `.acceptedChats/.acceptedChats` preserves MDK's `TrustedServersOnly` host policy.
        #expect(!AvatarExplicitFallbackPolicy.usesMixedAvatarFallback(avatarScope: .acceptedChats, attachmentScope: .acceptedChats))
        #expect(!AvatarExplicitFallbackPolicy.usesMixedAvatarFallback(avatarScope: .off, attachmentScope: .off))
        #expect(!AvatarExplicitFallbackPolicy.usesMixedAvatarFallback(avatarScope: .contacts, attachmentScope: .contacts))
        #expect(!AvatarExplicitFallbackPolicy.usesMixedAvatarFallback(avatarScope: .acceptedChats, attachmentScope: .off))
        #expect(AvatarExplicitFallbackPolicy.usesMixedAvatarFallback(avatarScope: .acceptedChats, attachmentScope: .contacts))
        #expect(AvatarExplicitFallbackPolicy.usesMixedAvatarFallback(avatarScope: .contacts, attachmentScope: .acceptedChats))

        // Blocked accounts never fetch explicitly, even on manual reveal.
        #expect(!AvatarExplicitFallbackPolicy.shouldFetchExplicitly(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: true,
            asset: asset(.heldForBlockedAccount), hasFallbackSource: true,
            usesMixedAvatarFallback: true, policyReconciled: true, isOnline: true
        ))
        #expect(!AvatarExplicitFallbackPolicy.shouldFetchExplicitly(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: true,
            asset: asset(.blocked), hasFallbackSource: true,
            usesMixedAvatarFallback: true, policyReconciled: true, isOnline: true
        ))

        // Pending/unaccepted chats (`requestsAssets == false`) never fetch explicitly.
        #expect(!AvatarExplicitFallbackPolicy.shouldFetchExplicitly(
            allowsAvatar: true, requestsAssets: false, isManuallyRevealed: true,
            asset: asset(.heldForPolicy), hasFallbackSource: true,
            usesMixedAvatarFallback: true, policyReconciled: true, isOnline: true
        ))

        // Disallowed scope (`allowsAvatar == false`) never fetches explicitly.
        #expect(!AvatarExplicitFallbackPolicy.shouldFetchExplicitly(
            allowsAvatar: false, requestsAssets: true, isManuallyRevealed: false,
            asset: asset(.heldForPolicy), hasFallbackSource: true,
            usesMixedAvatarFallback: true, policyReconciled: true, isOnline: true
        ))

        // Default `.acceptedChats/.acceptedChats` (`usesMixedAvatarFallback == false`) never
        // overrides MDK's `TrustedServersOnly` host policy without an explicit tap.
        #expect(!AvatarExplicitFallbackPolicy.shouldFetchExplicitly(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: false,
            asset: asset(.heldForPolicy), hasFallbackSource: true,
            usesMixedAvatarFallback: false, policyReconciled: true, isOnline: true
        ))

        // Mixed scope held by MDK policy fetches only while policy is reconciled and online.
        #expect(AvatarExplicitFallbackPolicy.shouldFetchExplicitly(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: false,
            asset: asset(.heldForPolicy), hasFallbackSource: true,
            usesMixedAvatarFallback: true, policyReconciled: true, isOnline: true
        ))
        #expect(!AvatarExplicitFallbackPolicy.shouldFetchExplicitly(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: false,
            asset: asset(.heldForPolicy), hasFallbackSource: true,
            usesMixedAvatarFallback: true, policyReconciled: false, isOnline: true
        ))
        #expect(!AvatarExplicitFallbackPolicy.shouldFetchExplicitly(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: false,
            asset: asset(.heldForPolicy), hasFallbackSource: true,
            usesMixedAvatarFallback: true, policyReconciled: true, isOnline: false
        ))

        // Idle/queued MDK avatar without manual reveal waits for MDK rather than double-fetching.
        #expect(!AvatarExplicitFallbackPolicy.shouldFetchExplicitly(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: false,
            asset: asset(.idle), hasFallbackSource: true,
            usesMixedAvatarFallback: true, policyReconciled: true, isOnline: true
        ))
        #expect(!AvatarExplicitFallbackPolicy.shouldFetchExplicitly(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: false,
            asset: asset(.fetching), hasFallbackSource: true,
            usesMixedAvatarFallback: true, policyReconciled: true, isOnline: true
        ))

        // Manual reveal triggers explicit fetch even under `.restricted` / non-mixed scope.
        #expect(AvatarExplicitFallbackPolicy.shouldFetchExplicitly(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: true,
            asset: asset(.idle), hasFallbackSource: true,
            usesMixedAvatarFallback: false, policyReconciled: true, isOnline: true
        ))

        // Without a fallback source URL/hash, never attempts explicit fetch.
        #expect(!AvatarExplicitFallbackPolicy.shouldFetchExplicitly(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: true,
            asset: asset(.heldForPolicy), hasFallbackSource: false,
            usesMixedAvatarFallback: true, policyReconciled: true, isOnline: true
        ))

        // Non-mixed request-key state ignores reconciliation/connectivity/revision churn.
        let defaultBeforeSync = AvatarExplicitFallbackPolicy.MixedFallbackTaskState(
            usesMixedAvatarFallback: false, policyReconciled: true, isOnline: true, permissionRevision: 1
        )
        let defaultDuringSync = AvatarExplicitFallbackPolicy.MixedFallbackTaskState(
            usesMixedAvatarFallback: false, policyReconciled: false, isOnline: false, permissionRevision: 2
        )
        #expect(defaultBeforeSync == defaultDuringSync)

        // Mixed-scope request-key state reflects reconciliation and permission revision changes.
        let mixedBeforeSync = AvatarExplicitFallbackPolicy.MixedFallbackTaskState(
            usesMixedAvatarFallback: true, policyReconciled: true, isOnline: true, permissionRevision: 1
        )
        let mixedAfterSync = AvatarExplicitFallbackPolicy.MixedFallbackTaskState(
            usesMixedAvatarFallback: true, policyReconciled: true, isOnline: true, permissionRevision: 2
        )
        #expect(mixedBeforeSync != mixedAfterSync)
    }

    @Test func avatarExplicitFallbackAbortsWhenReconciliationRevokesMidRequest() async throws {
        let heldAsset = AvatarAssetFfi(
            target: "profile:abc",
            reference: nil,
            availability: .missing,
            acquisition: .heldForPolicy,
            contentRevision: 0,
            byteCount: 0
        )
        let entered = TestLatch()
        let release = TestLatch()
        var reconciled = true
        var fallbackCalls = 0

        let task = Task { @MainActor in
            try await NativeAvatarBubble.resolveOrFallback(
                asset: heldAsset,
                account: "acct-1",
                generation: 1,
                maxPixelSize: 64,
                allowsAvatar: true,
                requestsAssets: true,
                isManuallyRevealed: false,
                hasFallbackSource: true,
                usesMixedAvatarFallback: true,
                isCurrent: { true },
                isPolicyReconciled: { reconciled },
                isOnline: { true },
                requestAssets: { _, _ in
                    entered.signal()
                    try await release.wait()
                    return [heldAsset]
                },
                readAssets: { _, _, _ in [] },
                fetchFallback: {
                    fallbackCalls += 1
                    return nil
                }
            )
        }

        // Wait until `requestAvatarAssets` is suspended, then revoke reconciliation
        // before releasing it: the explicit fallback downloader must never run.
        try await entered.wait()
        reconciled = false
        release.signal()

        let result = try await task.value
        #expect(result == nil)
        #expect(fallbackCalls == 0)
    }

    @Test func avatarExplicitFallbackNeedsManualRevealMatrix() {
        func asset(
            availability: AvatarAvailabilityFfi = .missing,
            acquisition: AvatarAcquisitionStateFfi? = .heldForPolicy
        ) -> AvatarAssetFfi {
            AvatarAssetFfi(
                target: "profile:abc",
                reference: availability == .ready || availability == .stale ? "ref" : nil,
                availability: availability,
                acquisition: acquisition,
                contentRevision: 1,
                byteCount: availability == .ready || availability == .stale ? 64 : 0
            )
        }

        // Uncached `.heldForPolicy` avatar in non-mixed scope needs a manual tap to load.
        #expect(AvatarExplicitFallbackPolicy.needsManualReveal(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: false,
            asset: asset(availability: .missing, acquisition: .heldForPolicy),
            hasFallbackSource: true, usesMixedAvatarFallback: false
        ))
        #expect(AvatarExplicitFallbackPolicy.needsManualReveal(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: false,
            asset: asset(availability: .invalidated, acquisition: .heldForPolicy),
            hasFallbackSource: true, usesMixedAvatarFallback: false
        ))

        // Cached bytes already render; never overlay a reveal badge on a visible photo.
        #expect(!AvatarExplicitFallbackPolicy.needsManualReveal(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: false,
            asset: asset(availability: .ready, acquisition: .heldForPolicy),
            hasFallbackSource: true, usesMixedAvatarFallback: false
        ))
        #expect(!AvatarExplicitFallbackPolicy.needsManualReveal(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: false,
            asset: asset(availability: .stale, acquisition: .heldForPolicy),
            hasFallbackSource: true, usesMixedAvatarFallback: false
        ))

        // Already revealed, mixed-scope auto-fallback, missing fallback URL, held chat,
        // or Lockdown-disallowed scope (handled by Lockdown reveal itself) return false.
        #expect(!AvatarExplicitFallbackPolicy.needsManualReveal(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: true,
            asset: asset(), hasFallbackSource: true, usesMixedAvatarFallback: false
        ))
        #expect(!AvatarExplicitFallbackPolicy.needsManualReveal(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: false,
            asset: asset(), hasFallbackSource: true, usesMixedAvatarFallback: true
        ))
        #expect(!AvatarExplicitFallbackPolicy.needsManualReveal(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: false,
            asset: asset(), hasFallbackSource: false, usesMixedAvatarFallback: false
        ))
        #expect(!AvatarExplicitFallbackPolicy.needsManualReveal(
            allowsAvatar: true, requestsAssets: false, isManuallyRevealed: false,
            asset: asset(), hasFallbackSource: true, usesMixedAvatarFallback: false
        ))
        #expect(!AvatarExplicitFallbackPolicy.needsManualReveal(
            allowsAvatar: false, requestsAssets: true, isManuallyRevealed: false,
            asset: asset(), hasFallbackSource: true, usesMixedAvatarFallback: false
        ))

        // Non-policy acquisition states (automatic MDK fetch or blocked accounts) never offer reveal.
        for acquisition: AvatarAcquisitionStateFfi? in [.idle, .queued, .fetching, .retryScheduled, .blocked, .heldForBlockedAccount, nil] {
            #expect(!AvatarExplicitFallbackPolicy.needsManualReveal(
                allowsAvatar: true, requestsAssets: true, isManuallyRevealed: false,
                asset: asset(availability: .missing, acquisition: acquisition),
                hasFallbackSource: true, usesMixedAvatarFallback: false
            ))
        }
        #expect(!AvatarExplicitFallbackPolicy.needsManualReveal(
            allowsAvatar: true, requestsAssets: true, isManuallyRevealed: false,
            asset: nil, hasFallbackSource: true, usesMixedAvatarFallback: false
        ))
    }

    @Test func customEmojiStoreAllowsFetchWhenLockdownAttachmentScopeIsEnabled() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let lockdown = LockdownModeStore(defaults: defaults, detect: { true }, onChange: {})
        lockdown.setAttachmentScope(.contacts)

        var loadedData = false
        let store = ConversationCustomEmojiStore(
            scopeProvider: { CustomEmojiScope(accountRef: "acct", runtimeGeneration: 1, groupIdHex: "group") },
            loadData: { _ in
                loadedData = true
                return Data([0x89, 0x50, 0x4E, 0x47])
            },
            decode: { _, _, _ in nil },
            lockdownMode: lockdown
        )

        let ref = MediaAttachmentReferenceFfi(
            locators: [],
            ciphertextSha256: String(repeating: "a", count: 64),
            plaintextSha256: String(repeating: "b", count: 64),
            nonceHex: String(repeating: "c", count: 24),
            fileName: "emoji.png",
            mediaType: "image/png",
            version: .v2,
            sourceEpoch: 1,
            dim: nil,
            thumbhash: nil
        )
        let item = MessageMediaAttachment.displayItems(from: [ref], ownerId: "m1")[0]
        _ = await store.inlineImage(for: item, pixelSize: 32, scale: 2, policyRevision: "rev")
        #expect(loadedData)
    }
}
