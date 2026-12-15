import Testing
@testable import whitenoise_ios
@testable import MarmotKit

struct QuantumChatReadinessPresentationTests {
    @Test func readyWhenPostQuantumSlotIsPublishedWithPqKey() {
        let status = DeviceSecurityStatusFfi(
            deviceGroup: nil,
            accountPqKeyHashHex: "abcd1234",
            keyPackageSlots: [
                makeSlot(ciphersuite: 0x0001, primary: true, published: true, pqKeyHash: "abcd1234"),
                makeSlot(ciphersuite: 0x0020, primary: false, published: true, pqKeyHash: "abcd1234")
            ]
        )
        #expect(QuantumChatReadinessPresentation.isReady(for: status))
    }

    @Test func notReadyWhenOnlyClassicalSlotIsPublished() {
        let status = DeviceSecurityStatusFfi(
            deviceGroup: nil,
            accountPqKeyHashHex: "abcd1234",
            keyPackageSlots: [
                makeSlot(ciphersuite: 0x0001, primary: true, published: true, pqKeyHash: "abcd1234"),
                makeSlot(ciphersuite: 0x0020, primary: false, published: false, pqKeyHash: "abcd1234")
            ]
        )
        #expect(!QuantumChatReadinessPresentation.isReady(for: status))
    }

    @Test func notReadyWhenPqKeyIsMissing() {
        let status = DeviceSecurityStatusFfi(
            deviceGroup: nil,
            accountPqKeyHashHex: nil,
            keyPackageSlots: [
                makeSlot(ciphersuite: 0x0020, primary: false, published: true, pqKeyHash: nil)
            ]
        )
        #expect(!QuantumChatReadinessPresentation.isReady(for: status))
    }

    @Test func notReadyWhenPublishedSlotLacksAccountPqKeyHash() {
        let status = DeviceSecurityStatusFfi(
            deviceGroup: nil,
            accountPqKeyHashHex: "abcd1234",
            keyPackageSlots: [
                makeSlot(ciphersuite: 0x0020, primary: false, published: true, pqKeyHash: nil)
            ]
        )
        #expect(!QuantumChatReadinessPresentation.isReady(for: status))
    }

    @Test func notReadyForRetiredPostQuantumCiphersuites() {
        let status = DeviceSecurityStatusFfi(
            deviceGroup: nil,
            accountPqKeyHashHex: "abcd1234",
            keyPackageSlots: [
                makeSlot(ciphersuite: 0x0021, primary: false, published: true, pqKeyHash: "abcd1234"),
                makeSlot(ciphersuite: 0x0022, primary: false, published: true, pqKeyHash: "abcd1234")
            ]
        )
        #expect(!QuantumChatReadinessPresentation.isReady(for: status))
    }

    private func makeSlot(
        ciphersuite: UInt16,
        primary: Bool,
        published: Bool,
        pqKeyHash: String?
    ) -> KeyPackageSlotStatusFfi {
        KeyPackageSlotStatusFfi(
            ciphersuite: ciphersuite,
            primary: primary,
            slotIdHex: "slot",
            published: published,
            eventIdHex: published ? "event" : nil,
            publishedAt: published ? 1_760_000_000 : nil,
            replacementPending: false,
            accountPqKeyHashHex: pqKeyHash
        )
    }
}
