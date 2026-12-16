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
                == RequiredComponentDisplay(name: L10n.string("Unknown"), hexID: "0x9999")
        )
    }
}
