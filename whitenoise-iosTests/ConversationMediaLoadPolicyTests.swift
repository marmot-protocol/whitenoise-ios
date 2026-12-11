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
    @Test func pendingInviteHoldsAvatarsUntilTheUserTapsToLoad() {
        let appState = AppState.test()
        appState.activeAccountRef = "first"
        var invited = group(name: "invited", pendingConfirmation: true)
        invited.imageHashHex = hex("ab")
        var otherInvite = group(name: "other", id: hex("bb"), pendingConfirmation: true)
        otherInvite.imageHashHex = hex("cd")
        let pending = ConversationViewModel(appState: appState, group: invited)
        let other = ConversationViewModel(appState: appState, group: otherInvite)
        let accepted = ConversationViewModel(appState: appState, group: group(name: "joined", id: hex("cc")))

        #expect(pending.selectedImageHash == nil)
        #expect(pending.offersAvatarReveal)
        #expect(accepted.showsAvatars && !accepted.offersAvatarReveal)

        pending.revealAvatars()
        #expect(pending.selectedImageHash == hex("ab"))
        #expect(!pending.offersAvatarReveal)
        #expect(other.selectedImageHash == nil)

        appState.activeAccountRef = "second"
        #expect(pending.selectedImageHash == nil)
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
