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

    @Test func lockdownModeStoreRefreshesAndNotifiesOnlyOnTransition() {
        var enabled = false
        var notifications = 0
        let store = LockdownModeStore(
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
        #expect(notifications == 2)
    }

    @Test func mediaAutoDownloadStoreDeniesAllAutomaticDownloadsUnderLockdownAndRestoresAfter() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var enabled = true
        let lockdown = LockdownModeStore(detect: { enabled }, onChange: {})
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

    @Test func linkPreviewAndRemoteGIFStoresSuppressAutomaticFetchingUnderLockdown() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var enabled = false
        let lockdown = LockdownModeStore(detect: { enabled }, onChange: {})
        let linkStore = LinkPreviewSettingsStore(defaults: defaults, lockdownMode: lockdown)
        let gifStore = RemoteGIFLoadingStore(defaults: defaults, lockdownMode: lockdown)

        linkStore.setShowsPreviews(true)
        gifStore.setAutomaticallyLoads(true)
        #expect(linkStore.showsPreviews)
        #expect(gifStore.automaticallyLoads)

        enabled = true
        lockdown.refresh()
        #expect(!linkStore.showsPreviews)
        #expect(!gifStore.automaticallyLoads)
        #expect(linkStore.isRestrictedByLockdownMode)
        #expect(gifStore.isRestrictedByLockdownMode)

        // Persisted preferences survive Lockdown Mode turning back off.
        enabled = false
        lockdown.refresh()
        #expect(linkStore.showsPreviews)
        #expect(gifStore.automaticallyLoads)
    }

    @Test func customEmojiStoreSkipsAutomaticFetchAndDecodeUnderLockdown() async {
        let lockdown = LockdownModeStore(detect: { true }, onChange: {})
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
        let lockdown = LockdownModeStore(detect: { enabled }, onChange: {})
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
}
