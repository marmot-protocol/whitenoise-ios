import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

struct ChatDeveloperToolsPresentationTests {
    @Test func lifecyclePrioritizesTerminalAndPendingStates() {
        #expect(ChatDeveloperToolsPresentation.lifecycleLabel(
            membership: .member,
            leaveRequestPending: false,
            isDisbanding: false,
            isDisbanded: false
        ) == L10n.string("Active"))
        #expect(ChatDeveloperToolsPresentation.lifecycleLabel(
            membership: .member,
            leaveRequestPending: true,
            isDisbanding: false,
            isDisbanded: false
        ) == L10n.string("Leaving"))
        #expect(ChatDeveloperToolsPresentation.lifecycleLabel(
            membership: .member,
            leaveRequestPending: true,
            isDisbanding: true,
            isDisbanded: false
        ) == L10n.string("Ending"))
        #expect(ChatDeveloperToolsPresentation.lifecycleLabel(
            membership: .member,
            leaveRequestPending: true,
            isDisbanding: true,
            isDisbanded: true
        ) == L10n.string("Ended"))
    }

    @Test func lifecycleReflectsInactiveMembership() {
        #expect(ChatDeveloperToolsPresentation.lifecycleLabel(
            membership: .left,
            leaveRequestPending: false,
            isDisbanding: false,
            isDisbanded: false
        ) == L10n.string("Left"))
        #expect(ChatDeveloperToolsPresentation.lifecycleLabel(
            membership: .removed,
            leaveRequestPending: false,
            isDisbanding: false,
            isDisbanded: false
        ) == L10n.string("Removed"))
    }

    @Test func requiredComponentDisplayTranslatesKnownAndUnknownIDs() {
        #expect(
            ChatDeveloperToolsPresentation.requiredComponentDisplay(0x0001)
                == RequiredComponentDisplay(name: "App Components", hexID: "0x0001")
        )
        #expect(
            ChatDeveloperToolsPresentation.requiredComponentDisplay(0x0002)
                == RequiredComponentDisplay(name: "Safe AAD", hexID: "0x0002")
        )
        #expect(
            ChatDeveloperToolsPresentation.requiredComponentDisplay(0x8001)
                == RequiredComponentDisplay(name: "Group Profile", hexID: "0x8001")
        )
        #expect(
            ChatDeveloperToolsPresentation.requiredComponentDisplay(0x8008)
                == RequiredComponentDisplay(name: "Encrypted Media v1", hexID: "0x8008")
        )
        #expect(
            ChatDeveloperToolsPresentation.requiredComponentDisplay(0x800b)
                == RequiredComponentDisplay(name: "Encrypted Media v2", hexID: "0x800b")
        )
        #expect(
            ChatDeveloperToolsPresentation.requiredComponentDisplay(0x8010)
                == RequiredComponentDisplay(name: "Group ReInit", hexID: "0x8010")
        )
        #expect(
            ChatDeveloperToolsPresentation.requiredComponentDisplay(0x8011)
                == RequiredComponentDisplay(name: "Identity Proof v3 (PQ)", hexID: "0x8011")
        )
        #expect(
            ChatDeveloperToolsPresentation.requiredComponentDisplay(0xf2e3)
                == RequiredComponentDisplay(name: "Push Notifications v2", hexID: "0xf2e3")
        )
        #expect(
            ChatDeveloperToolsPresentation.requiredComponentDisplay(0x9999)
                == RequiredComponentDisplay(name: "Unknown", hexID: "0x9999")
        )
    }

    @Test func chatEncryptionStatusResolvesUpgradingQuantumSafeAndStandard() {
        let upgrading = group(name: "DM", reinitialized: true, successorStatus: .awaiting)
        #expect(ChatEncryptionStatus.resolve(group: upgrading, mlsState: nil) == .upgrading)

        let normal = group(name: "DM")
        #expect(ChatEncryptionStatus.resolve(group: normal, mlsState: nil) == nil)
        #expect(
            ChatEncryptionStatus.resolve(group: normal, mlsState: mlsState(required: [0x8003, 0x8009]))
                == .standard
        )
        #expect(
            ChatEncryptionStatus.resolve(group: normal, mlsState: mlsState(required: [0x8003, 0x8011]))
                == .postQuantum(upgraded: false)
        )
        #expect(
            ChatEncryptionStatus.resolve(group: normal, mlsState: mlsState(required: [0x8003, 0x8010, 0x8011]))
                == .postQuantum(upgraded: true)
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
