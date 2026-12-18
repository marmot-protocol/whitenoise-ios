import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

struct ChatEncryptionStatusTests {
    @Test func reinitializedChatReflectsEffectiveSuccessorState() {
        #expect(
            ChatEncryptionStatus.resolve(
                isReinitialized: true,
                effectiveSuccessorStatus: .awaiting,
                isActiveGroup: false,
                mlsState: nil
            ) == .upgrading
        )
        #expect(
            ChatEncryptionStatus.resolve(
                isReinitialized: true,
                effectiveSuccessorStatus: .notReceived,
                isActiveGroup: false,
                mlsState: nil
            ) == .upgradeNotReceived
        )
        #expect(
            ChatEncryptionStatus.resolve(
                isReinitialized: true,
                effectiveSuccessorStatus: .dismissed,
                isActiveGroup: false,
                mlsState: nil
            ) == .upgradedPredecessor
        )
        #expect(
            ChatEncryptionStatus.resolve(
                isReinitialized: true,
                effectiveSuccessorStatus: nil,
                isActiveGroup: false,
                mlsState: nil
            ) == .upgradedPredecessor
        )
    }

    @Test func activeGroupWithReInitOriginIsQuantumSafeEvenWhenIdentityProofV2Preserved() {
        #expect(
            ChatEncryptionStatus.resolve(
                isReinitialized: false,
                effectiveSuccessorStatus: nil,
                isActiveGroup: true,
                mlsState: mlsState(required: [0x8003, 0x8009, 0x8010])
            ) == .upgradedToQuantumSafe
        )
        #expect(
            ChatEncryptionStatus.resolve(
                isReinitialized: false,
                effectiveSuccessorStatus: nil,
                isActiveGroup: true,
                mlsState: mlsState(required: [0x8003, 0x8010, 0x8011])
            ) == .upgradedToQuantumSafe
        )
    }

    @Test func identityProofV3WithoutReInitResolvesAsQuantumSafePendingMdk4504() {
        #expect(
            ChatEncryptionStatus.resolve(
                isReinitialized: false,
                effectiveSuccessorStatus: nil,
                isActiveGroup: true,
                mlsState: mlsState(required: [0x8003, 0x8011])
            ) == .quantumSafe
        )
        #expect(
            ChatEncryptionStatus.resolve(
                isReinitialized: false,
                effectiveSuccessorStatus: nil,
                isActiveGroup: true,
                mlsState: mlsState(required: [0x8003, 0x8009])
            ) == .standard
        )
        #expect(
            ChatEncryptionStatus.resolve(
                isReinitialized: false,
                effectiveSuccessorStatus: nil,
                isActiveGroup: true,
                mlsState: nil
            ) == nil
        )
    }

    @Test func presentationSymbolsAndTitlesMatchMac() {
        #expect(ChatEncryptionStatus.quantumSafe.symbolName == "lock.circle.fill")
        #expect(ChatEncryptionStatus.upgradedToQuantumSafe.symbolName == "lock.circle.fill")
        #expect(ChatEncryptionStatus.upgradedPredecessor.symbolName == "lock.circle.fill")
        #expect(ChatEncryptionStatus.standard.symbolName == "lock.circle.dotted")
        #expect(ChatEncryptionStatus.quantumSafe.title == L10n.string("Quantum-Safe"))
        #expect(ChatEncryptionStatus.quantumSafe.subtitle == L10n.string("Protected with quantum-safe encryption."))
        #expect(ChatEncryptionStatus.upgradedToQuantumSafe.title == L10n.string("Quantum-Safe"))
        #expect(ChatEncryptionStatus.upgradedToQuantumSafe.subtitle == L10n.string("Upgraded to quantum-safe encryption."))
        #expect(ChatEncryptionStatus.standard.title == L10n.string("Standard encryption"))
    }

    @Test func inactiveGroupHidesEncryptionSection() {
        #expect(
            ChatEncryptionStatus.resolve(
                isReinitialized: false,
                effectiveSuccessorStatus: nil,
                isActiveGroup: false,
                mlsState: mlsState(required: [0x8003, 0x8010, 0x8011])
            ) == nil
        )
    }

    private func mlsState(required: [UInt16]) -> AppGroupMlsStateFfi {
        AppGroupMlsStateFfi(
            groupIdHex: hex("aa"),
            protocolProfile: .current,
            lifecycleState: .stable,
            epoch: 1,
            memberCount: 2,
            unrecoverable: false,
            requiredAppComponents: required,
            disbandingEnabled: false,
            disbanding: false,
            hasDisbandingBlockers: false,
            ownAccountBlocksDisbanding: false,
            disbandingBlockers: [],
            disbandRequest: nil,
            convergenceParked: false
        )
    }
}
