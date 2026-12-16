import Testing
import Foundation
import MarmotKit
@testable import whitenoise_ios

/// #53 — the key-package relay preview must strip bidi / zero-width characters,
/// not just C0/DEL, so relay URLs can't be visually spoofed.
@MainActor
struct KeyPackageRelayPreviewTests {

    @Test func stripsBidiAndZeroWidthFromRelayPreview() {
        let preview = KeyPackagesView.sanitizedRelays([
            "wss://relay\u{202E}evil.example",
            "wss://a\u{200B}b.example"
        ])
        #expect(!preview.unicodeScalars.contains { $0.value == 0x202E })
        #expect(!preview.unicodeScalars.contains { $0.value == 0x200B })
        #expect(preview.contains("wss://relayevil.example"))
        #expect(preview.contains("wss://ab.example"))
    }

    /// #306 — the preview must also strip the invisible format characters the
    /// shared sanitizer preserves for general text: ZWNJ, ZWJ, WORD JOINER.
    @Test func stripsResidualInvisibleFormatCharactersFromRelayPreview() {
        let preview = KeyPackagesView.sanitizedRelays([
            "wss://re\u{200C}lay\u{200D}evil\u{2060}.example"
        ])
        #expect(preview == "wss://relayevil.example")
        #expect(!preview.unicodeScalars.contains { [0x200C, 0x200D, 0x2060].contains($0.value) })
    }

    @Test func limitsToFourRelays() {
        let many = (0..<10).map { "wss://r\($0).example" }
        #expect(KeyPackagesView.sanitizedRelays(many).components(separatedBy: ", ").count == 4)
    }

    /// #252 — relay-influenced numeric fields must clamp at the display boundary.
    /// `Int64(bytes)` traps on hostile values near `UInt64.max`; clamping must
    /// not crash and must match `ByteCountFormatter` on the clamped bound.
    @Test func byteCountClampsHostileSizeWithoutTrapping() {
        let hostile = KeyPackagesView.byteCount(UInt64.max)
        let expected = ByteCountFormatter.string(fromByteCount: Int64.max, countStyle: .file)
        #expect(hostile == expected)
        // A normal value is unaffected by clamping.
        #expect(KeyPackagesView.byteCount(1_536)
            == ByteCountFormatter.string(fromByteCount: 1_536, countStyle: .file))
    }

    @Test func publishedDescriptionClampsHostileTimestampWithoutTrapping() {
        // Must not trap on a hostile far-future timestamp near UInt64.max.
        #expect(KeyPackagesView.publishedDescription(UInt64.max) != nil)
        // Zero/empty timestamps render nothing.
        #expect(KeyPackagesView.publishedDescription(0) == nil)
    }

    @Test func currentPackageUsesLifecycleReferenceInsteadOfNewestTimestamp() {
        let current = keyPackage(eventId: "current", publishedAt: 10, local: true, relay: true)
        let other = keyPackage(eventId: "other", publishedAt: 100, local: false, relay: true)
        let presentation = KeyPackagesPresentation(
            packages: [other, current],
            currentReference: current.keyPackageRefHex,
            currentEventID: current.eventIdHex
        )
        #expect(presentation.current?.identifier == "current")
        #expect(presentation.current?.bytes == 32)
        #expect(presentation.otherRelayPackages.map(\.eventIdHex) == ["other"])
    }

    @Test func normalCurrentPackageHasNoAdditionalRelaySection() {
        let current = keyPackage(local: true, relay: true)
        let presentation = KeyPackagesPresentation(
            packages: [current],
            currentReference: current.keyPackageRefHex,
            currentEventID: current.eventIdHex
        )
        #expect(presentation.current != nil)
        #expect(presentation.otherRelayPackages.isEmpty)
    }

    @Test func additionalPackagesRequireRelayEvidenceRegardlessOfLocalOwnership() {
        let local = keyPackage(eventId: "local", local: true, relay: false)
        let unclassified = keyPackage(eventId: "unknown", local: false, relay: false)
        let retained = keyPackage(eventId: "retained", local: true, relay: true)
        let remote = keyPackage(eventId: "remote", publishedAt: 10, local: false, relay: true)
        let presentation = KeyPackagesPresentation(
            packages: [local, unclassified, retained, remote, remote],
            currentReference: "current-ref",
            currentEventID: "current-event"
        )
        #expect(presentation.otherRelayPackages.map(\.eventIdHex) == ["remote", "retained"])
    }

    @Test func relayCopiesOfCurrentMaterialAreNotOtherPackages() {
        let current = keyPackage(local: true, relay: true)
        var echo = current
        echo.eventIdHex = "different-event"
        echo.local = false
        let presentation = KeyPackagesPresentation(
            packages: [current, echo],
            currentReference: current.keyPackageRefHex,
            currentEventID: current.eventIdHex
        )
        #expect(presentation.otherRelayPackages.isEmpty)
    }

    @Test func lifecycleCurrentPackageRemainsVisibleWhenInventoryMissesIt() {
        let presentation = KeyPackagesPresentation(
            packages: [], currentReference: "reference", currentEventID: "event", publishedAt: 123
        )
        #expect(presentation.current?.identifier == "event")
        #expect(presentation.current?.publishedAt == 123)
        #expect(presentation.current?.bytes == nil)
    }

    @Test func missingLifecycleNeverPromotesAnArbitraryLocalOrRelayPackage() {
        let presentation = KeyPackagesPresentation(
            packages: [keyPackage(local: true, relay: true)],
            currentReference: nil, currentEventID: nil
        )
        #expect(presentation.current == nil)
        #expect(presentation.otherRelayPackages.count == 1)
    }

    @Test func absentAuthoredEventCanUseMatchingReference() {
        let current = keyPackage(local: true, relay: false)
        let presentation = KeyPackagesPresentation(
            packages: [current], currentReference: current.keyPackageRefHex, currentEventID: nil
        )
        #expect(presentation.current?.identifier == current.eventIdHex)
        #expect(presentation.current?.bytes == 32)
    }

    @Test func newLifecycleEventDoesNotBorrowOldPublicationDetails() {
        let old = keyPackage(local: true, relay: true)
        let presentation = KeyPackagesPresentation(
            packages: [old], currentReference: old.keyPackageRefHex,
            currentEventID: "new-event", publishedAt: 55
        )
        #expect(presentation.current?.identifier == "new-event")
        #expect(presentation.current?.publishedAt == 55)
        #expect(presentation.current?.bytes == nil)
        #expect(presentation.otherRelayPackages.isEmpty)
    }
}

extension KeyPackageRelayPreviewTests {
    @Test func typedInventoryDoesNotElectTheNewestRelayPackageAsCurrent() {
        let local = keyPackage(eventId: "local", publishedAt: 1, local: true, relay: false)
        let remote = keyPackage(eventId: "remote", publishedAt: 100, local: false, relay: true)
        let presentation = KeyPackagesPresentation(inventory: [
            AccountKeyPackageInventoryEntryFfi(record: remote, localState: .notLocal),
            AccountKeyPackageInventoryEntryFfi(record: local, localState: .current),
        ])
        #expect(presentation.current?.identifier == "local")
        #expect(presentation.otherRelayPackages.map(\.eventIdHex) == ["remote"])
    }

    @Test func securityStatusOrdersQuantumSafeFirstExcludesActiveSlotsAndClassifiesHistory() {
        var classicalCurrent = keyPackage(eventId: "classical-evt", publishedAt: 10, local: true, relay: true)
        classicalCurrent.keyPackageId = "slot-classical"
        classicalCurrent.keyPackageBytes = 1_200

        var pqCurrent = keyPackage(eventId: "PQ-EVT", publishedAt: 20, local: true, relay: true)
        pqCurrent.keyPackageId = "slot-pq"
        pqCurrent.keyPackageBytes = 16_400

        // Older superseded relay event sharing the PQ slot's d-tag must not be borrowed by the active slot
        // and must stay visible as a previous key.
        var oldPqSameSlot = keyPackage(eventId: "old-pq-evt", publishedAt: 5, local: false, relay: true)
        oldPqSameSlot.keyPackageId = "slot-pq"
        oldPqSameSlot.keyPackageBytes = 999

        let securityStatus = DeviceSecurityStatusFfi(
            deviceGroup: nil,
            accountPqKeyHashHex: "pqkey1234",
            keyPackageSlots: [
                KeyPackageSlotStatusFfi(
                    ciphersuite: 0x0001,
                    primary: true,
                    slotIdHex: "slot-classical",
                    published: true,
                    eventIdHex: "classical-evt",
                    publishedAt: 10,
                    replacementPending: false,
                    accountPqKeyHashHex: "pqkey1234"
                ),
                KeyPackageSlotStatusFfi(
                    ciphersuite: 0x0020,
                    primary: false,
                    slotIdHex: "slot-pq",
                    published: true,
                    eventIdHex: "pq-evt",
                    publishedAt: 20,
                    replacementPending: false,
                    accountPqKeyHashHex: "pqkey1234"
                ),
            ]
        )

        let presentation = KeyPackagesPresentation(
            packages: [classicalCurrent, pqCurrent, oldPqSameSlot],
            currentReference: classicalCurrent.keyPackageRefHex,
            currentEventID: classicalCurrent.eventIdHex,
            securityStatus: securityStatus
        )

        #expect(presentation.currentSlots.map(\.ciphersuite) == [0x0020, 0x0001])
        #expect(presentation.currentSlots.map(\.kind) == [.postQuantum, .classical])
        #expect(presentation.currentSlots[0].bytes == 16_400)
        #expect(presentation.currentSlots[0].ciphersuiteSummary == "0x0020 · X-Wing + ML-DSA-44")
        #expect(presentation.currentSlots[1].ciphersuiteSummary == "0x0001 · X25519 + Ed25519")
        #expect(presentation.otherRelayPackages.map(\.eventIdHex) == ["old-pq-evt"])

        let pqHistoryEvent = AccountKeyPackageRelayEventFfi(
            accountIdHex: "account",
            keyPackageId: "slot-pq",
            keyPackageRefHex: "ref",
            eventIdHex: "PQ-EVT",
            createdAt: 20,
            keyPackageBytes: 16_400,
            sourceRelays: [],
            isCurrent: false
        )
        #expect(presentation.isCurrentEvent(pqHistoryEvent))
        #expect(presentation.classifyKind(eventIdHex: "PQ-EVT", keyPackageId: "slot-pq") == .postQuantum)
        // Same PQ d-tag identifies a previous PQ event for this device's slot.
        #expect(presentation.classifyKind(eventIdHex: "old-pq-evt", keyPackageId: "slot-pq") == .postQuantum)
        // Unmatched relay events (e.g. classical packages carrying an 8 KB V3 proof)
        // stay unknown rather than being guessed from byte size.
        #expect(presentation.classifyKind(eventIdHex: "other-device-event", keyPackageId: "other-slot") == .unknown)
    }

    @Test func unpublishedSlotDoesNotMarkHistoryEventAsCurrent() {
        let securityStatus = DeviceSecurityStatusFfi(
            deviceGroup: nil,
            accountPqKeyHashHex: "pqkey1234",
            keyPackageSlots: [
                KeyPackageSlotStatusFfi(
                    ciphersuite: 0x0020,
                    primary: false,
                    slotIdHex: "slot-pq",
                    published: false,
                    eventIdHex: "pending-evt",
                    publishedAt: nil,
                    replacementPending: true,
                    accountPqKeyHashHex: "pqkey1234"
                ),
            ]
        )
        let presentation = KeyPackagesPresentation(
            packages: [],
            currentReference: nil,
            currentEventID: nil,
            securityStatus: securityStatus
        )
        let historyEvent = AccountKeyPackageRelayEventFfi(
            accountIdHex: "account",
            keyPackageId: "slot-pq",
            keyPackageRefHex: "ref",
            eventIdHex: "pending-evt",
            createdAt: 20,
            keyPackageBytes: 16_400,
            sourceRelays: [],
            isCurrent: false
        )
        #expect(!presentation.isCurrentEvent(historyEvent))
    }

    @Test func allCurrentInventoryEntriesAreExcludedEvenWithoutSecurityStatus() {
        let classical = keyPackage(eventId: "cl-current", publishedAt: 10, local: true, relay: true)
        let postQuantum = keyPackage(eventId: "pq-current", publishedAt: 20, local: true, relay: true)
        let other = keyPackage(eventId: "other-device", publishedAt: 5, local: false, relay: true)
        let presentation = KeyPackagesPresentation(
            inventory: [
                AccountKeyPackageInventoryEntryFfi(record: classical, localState: .current),
                AccountKeyPackageInventoryEntryFfi(record: postQuantum, localState: .current),
                AccountKeyPackageInventoryEntryFfi(record: other, localState: .notLocal),
            ],
            securityStatus: nil
        )
        #expect(presentation.otherRelayPackages.map(\.eventIdHex) == ["other-device"])
    }
}
