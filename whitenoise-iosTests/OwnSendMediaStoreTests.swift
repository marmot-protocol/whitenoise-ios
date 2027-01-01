import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

struct OwnSendMediaStoreTests {
    @Test func sentRowMediaRendersFromTheBytesThatWereJustSent() {
        var store = OwnSendMediaStore()
        store.retain(draftItem(Data([1, 2, 3])), plaintextSha256: "ABC")

        let overlaid = store.overlay(rowItem(plaintextSha256: "abc"))

        #expect(overlaid.localData == Data([1, 2, 3]))
        #expect(overlaid.reference?.plaintextSha256 == "abc")
        #expect(overlaid.id == "row:abc")
    }

    @Test func otherMediaIsLeftForMdkToLoad() {
        var store = OwnSendMediaStore()
        store.retain(draftItem(Data([1])), plaintextSha256: "abc")

        #expect(store.overlay(rowItem(plaintextSha256: "def")).localData == nil)
    }

    @Test func oldestSendIsEvictedPastTheItemLimit() {
        var store = OwnSendMediaStore()
        for index in 0...OwnSendMediaStore.itemLimit {
            store.retain(draftItem(Data([UInt8(index)])), plaintextSha256: "sha\(index)")
        }

        #expect(store.overlay(rowItem(plaintextSha256: "sha0")).localData == nil)
        #expect(store.overlay(rowItem(plaintextSha256: "sha1")).localData == Data([1]))
    }

    @Test func sanitizedOwnSendDisplaysPreviewButKeepsBytesDisplayOnly() async throws {
        var store = OwnSendMediaStore()
        let preSanitized = Data([0xff, 0xd8, 0x01, 0x02])
        let published = Data([0xff, 0xd8, 0x09, 0x0a])
        store.retain(
            draftItem(preSanitized),
            plaintextSha256: "sanitized-sha",
            matchesPublishedPlaintext: false
        )

        var baseRow = rowItem(plaintextSha256: "sanitized-sha")
        baseRow.ownerMessageIdHex = "owner-message-id"
        let overlaid = store.overlay(baseRow)

        #expect(overlaid.localData == preSanitized)
        #expect(overlaid.ownerMessageIdHex == "owner-message-id")
        #expect(overlaid.localDataIsDisplayOnly)
        #expect(overlaid.exportableLocalData == nil)
        #expect(!overlaid.canShareOwnBytesWithoutLease(direction: "sent"))

        let exportCopy = overlaid.forPublishedExport
        #expect(exportCopy.localData == nil)
        #expect(exportCopy.localDataToken == nil)
        #expect(!exportCopy.localDataIsDisplayOnly)
        #expect(exportCopy.ownerMessageIdHex == "owner-message-id")

        // Forwarding a display-only overlay resolves published bytes with localData stripped,
        // even if the overlay was evicted after preparedData was captured.
        #expect(
            MessageMediaFullscreenPresentation.forwardSource(
                for: overlaid,
                preparedData: preSanitized,
                preparedDataIsDisplayOnly: true
            ) == .loadPublished(exportCopy)
        )
        #expect(
            MessageMediaFullscreenPresentation.forwardSource(
                for: baseRow,
                preparedData: preSanitized,
                preparedDataIsDisplayOnly: true
            ) == .loadPublished(baseRow)
        )

        // Re-selecting a fullscreen page after the overlay is evicted still remembers
        // that its cached bytes came from a display-only preview.
        var pageBytes = MessageMediaFullscreenPresentation.PreparedPageBytes()
        pageBytes.adoptInitialIfNeeded(overlaid.localData, isDisplayOnly: overlaid.localDataIsDisplayOnly)
        #expect(pageBytes.data == preSanitized)
        #expect(pageBytes.isDisplayOnly)
        // Overlay evicted: live gallery item now has `localData == nil` and `localDataIsDisplayOnly == false`,
        // yet re-reporting `pageBytes` still forces published-byte resolution.
        #expect(
            MessageMediaFullscreenPresentation.forwardSource(
                for: baseRow,
                preparedData: pageBytes.data,
                preparedDataIsDisplayOnly: pageBytes.isDisplayOnly
            ) == .loadPublished(baseRow)
        )

        // A pending photo that confirms as display-only while the Forward chooser is open
        // resolves published bytes at submission and revalidates authorization after the load.
        var loadedItem: MessageMediaAttachment?
        var verifyCalls = 0
        let submitted = try await MessageMediaFullscreenPresentation.resolveSubmittedForwardData(
            verify: {
                verifyCalls += 1
                return overlaid
            },
            initialData: preSanitized,
            loadPublished: { item in
                loadedItem = item
                return published
            }
        )
        #expect(verifyCalls == 2)
        #expect(loadedItem?.localData == nil)
        #expect(loadedItem?.ownerMessageIdHex == "owner-message-id")
        #expect(submitted == published)

        // If the source is deleted or hidden while the published-byte load is suspended,
        // submission refuses to forward the downloaded bytes.
        var sourceStillVisible = true
        let revokedSubmission = try await MessageMediaFullscreenPresentation.resolveSubmittedForwardData(
            verify: { sourceStillVisible ? overlaid : nil },
            initialData: preSanitized,
            loadPublished: { _ in
                sourceStillVisible = false
                return published
            }
        )
        #expect(revokedSubmission == nil)

        let unchangedData = Data([0x01, 0x02, 0x03])
        store.retain(draftItem(unchangedData), plaintextSha256: "unchanged-sha", matchesPublishedPlaintext: true)
        let unchanged = store.overlay(rowItem(plaintextSha256: "unchanged-sha"))
        #expect(!unchanged.localDataIsDisplayOnly)
        #expect(unchanged.exportableLocalData == unchangedData)
        #expect(unchanged.canShareOwnBytesWithoutLease(direction: "sent"))
        #expect(!unchanged.canShareOwnBytesWithoutLease(direction: "received"))
        #expect(
            MessageMediaFullscreenPresentation.forwardSource(
                for: unchanged,
                preparedData: unchangedData,
                preparedDataIsDisplayOnly: false
            ) == .immediate(unchangedData)
        )
        let unchangedSubmitted = try await MessageMediaFullscreenPresentation.resolveSubmittedForwardData(
            verify: { unchanged },
            initialData: unchangedData,
            loadPublished: { _ in Issue.record("Unchanged own send should not reload"); return Data() }
        )
        #expect(unchangedSubmitted == unchangedData)
        let missingSubmitted = try await MessageMediaFullscreenPresentation.resolveSubmittedForwardData(
            verify: { nil },
            initialData: unchangedData,
            loadPublished: { _ in Issue.record("Unavailable source should not reload"); return Data() }
        )
        #expect(missingSubmitted == nil)
    }

    @Test func oldestSendIsEvictedPastTheByteBudget() {
        var store = OwnSendMediaStore()
        let half = OwnSendMediaStore.byteBudget / 2 + 1
        store.retain(draftItem(Data(count: half)), plaintextSha256: "first")
        store.retain(draftItem(Data(count: half)), plaintextSha256: "second")

        #expect(store.overlay(rowItem(plaintextSha256: "first")).localData == nil)
        #expect(store.overlay(rowItem(plaintextSha256: "second")).localData?.count == half)
    }
}

private func draftItem(_ data: Data) -> MessageMediaAttachment {
    MediaDraftAttachment(fileName: "photo.jpg", mediaType: "image/jpeg", data: data, dim: nil).displayItem
}

private func rowItem(plaintextSha256: String) -> MessageMediaAttachment {
    MessageMediaAttachment(
        id: "row:\(plaintextSha256)",
        reference: MediaAttachmentReferenceFfi(
            locators: [MediaLocatorFfi(kind: "blossom-v1", value: "https://example.com/photo")],
            ciphertextSha256: String(repeating: "a", count: 64),
            plaintextSha256: plaintextSha256,
            nonceHex: String(repeating: "2", count: 24),
            fileName: "photo.jpg",
            mediaType: "image/jpeg",
            version: .v1,
            sourceEpoch: 1,
            dim: nil,
            thumbhash: nil
        ),
        fileName: "photo.jpg",
        mediaType: "image/jpeg",
        dim: nil,
        localData: nil
    )
}
