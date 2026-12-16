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

    @Test func identityProofV3AloneDoesNotProveQuantumSafeSuite() {
        #expect(
            ChatEncryptionStatus.resolve(
                isReinitialized: false,
                effectiveSuccessorStatus: nil,
                isActiveGroup: true,
                mlsState: mlsState(required: [0x8003, 0x8011])
            ) == nil
        )
        #expect(
            ChatEncryptionStatus.resolve(
                isReinitialized: false,
                effectiveSuccessorStatus: nil,
                isActiveGroup: true,
                mlsState: mlsState(required: [0x8003, 0x8009])
            ) == nil
        )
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
