import Testing
import Foundation
@testable import whitenoise_ios
@testable import MarmotKit

/// Toast presentation on `AppState` and its focused `ToastState`.
@MainActor
struct AppStateToastTests {
    @Test func presentingAToastUpdatesActiveToast() async throws {
        let appState = AppState.test()
        await MainActor.run {
            appState.present(.success("Hello"))
        }
        #expect(appState.activeToast?.title == "Hello")
        #expect(appState.activeToast?.style == .success)

        await MainActor.run { appState.dismissToast() }
        #expect(appState.activeToast == nil)
    }

    @Test func toastPresentationIsBackedByFocusedToastState() async throws {
        let appState = AppState.test()
        await MainActor.run {
            appState.present(.success("Hello"))
        }

        #expect(appState.toastState.activeToast?.title == "Hello")
        #expect(appState.activeToast == appState.toastState.activeToast)

        await MainActor.run { appState.dismissToast() }
        #expect(appState.toastState.activeToast == nil)
    }

    @Test func backToBackQueuedToastsAreEachShownBeforeTheyCountAsSeen() {
        let state = ToastState()
        let invite = Toast.warning("Invitation not sent", duration: .infinity)
        let rename = Toast.warning("Group details not updated", duration: .infinity)
        let unrelated = Toast.success("Copied", duration: .infinity)
        var seen: [UUID] = []

        state.enqueue(invite, accountID: hex("a1"), groupID: hex("e1"), commitID: hex("c1")) { seen.append(invite.id) }
        state.enqueue(rename, accountID: hex("a1"), groupID: hex("e2"), commitID: hex("c2")) { seen.append(rename.id) }
        #expect(state.activeToast?.id == invite.id)
        #expect(seen.isEmpty)

        state.present(unrelated)
        #expect(seen.isEmpty)

        state.dismiss()
        #expect(state.activeToast?.id == invite.id)
        #expect(seen.isEmpty)

        state.dismiss()
        #expect(seen == [invite.id])
        #expect(state.activeToast?.id == rename.id)

        state.dismiss()
        #expect(seen == [invite.id, rename.id])
        #expect(state.activeToast == nil)
    }

    @Test func queuedToastIsNotSeenWhileItIsNotVisible() async throws {
        let sleeper = ControlledSleeper()
        let state = ToastState { try await sleeper.sleep(.nanoseconds($0)) }
        let warning = Toast.warning("Invitation not sent")
        var seen: [UUID] = []

        state.setVisible(false)
        state.enqueue(warning, accountID: hex("a1"), groupID: hex("e1"), commitID: hex("c1")) { seen.append(warning.id) }
        #expect(state.activeToast?.id == warning.id)
        #expect(sleeper.requestedDelays.isEmpty)

        state.setVisible(true)
        try await eventually { sleeper.sleepingCount == 1 }
        sleeper.releaseAll()
        try await eventually { seen == [warning.id] }
        #expect(state.activeToast == nil)
    }

    @Test func hidingTheToastRestartsItsFullDuration() async throws {
        let sleeper = ControlledSleeper()
        let state = ToastState { try await sleeper.sleep(.nanoseconds($0)) }
        let warning = Toast.warning("Invitation not sent")
        var seen: [UUID] = []

        state.enqueue(warning, accountID: hex("a1"), groupID: hex("e1"), commitID: hex("c1")) { seen.append(warning.id) }
        try await eventually { sleeper.sleepingCount == 1 }

        state.setVisible(false)
        try await eventually { sleeper.cancelledCount == 1 }
        #expect(seen.isEmpty)
        #expect(state.activeToast?.id == warning.id)

        state.setVisible(true)
        try await eventually { sleeper.sleepingCount == 1 }
        #expect(sleeper.requestedDelays.count == 2)
        #expect(sleeper.requestedDelays.last == sleeper.requestedDelays.first)
        sleeper.releaseAll()
        try await eventually { seen == [warning.id] }
    }

    @Test func signingOutHandsBackThatProfilesQueuedChangesWithoutCountingThemSeen() {
        let state = ToastState()
        let leaving = Toast.warning("Invitation not sent", duration: .infinity)
        let staying = Toast.warning("Group details not updated", duration: .infinity)
        let leavingLater = Toast.warning("Member not removed", duration: .infinity)
        var seen: [UUID] = []

        state.enqueue(leaving, accountID: hex("a1"), groupID: hex("e1"), commitID: hex("c1")) { seen.append(leaving.id) }
        state.enqueue(staying, accountID: hex("b2"), groupID: hex("e2"), commitID: hex("c2")) { seen.append(staying.id) }
        state.enqueue(leavingLater, accountID: hex("a1"), groupID: hex("e3"), commitID: hex("c3")) { seen.append(leavingLater.id) }

        let discarded = state.discardQueued(forAccount: hex("a1"))
        #expect(discarded == [
            ToastState.DiscardedChange(groupID: hex("e1"), commitID: hex("c1")),
            ToastState.DiscardedChange(groupID: hex("e3"), commitID: hex("c3")),
        ])
        #expect(state.activeToast?.id == staying.id)
        #expect(seen.isEmpty)

        state.dismiss()
        #expect(seen == [staying.id])
        #expect(state.activeToast == nil)
    }

    /// A launch can find several chats to repair next to one that needs a restart.
    @Test func noticesWithNothingToAcknowledgeStillShowInTurn() {
        let state = ToastState()
        let restart = Toast.warning("Restart White Noise", duration: .infinity)
        let first = Toast.warning("A chat needs a repair", message: "First", duration: .infinity)
        let second = Toast.warning("A chat needs a repair", message: "Second", duration: .infinity)

        state.present(restart)
        state.enqueue(first, accountID: hex("a1"))
        state.enqueue(second, accountID: hex("a1"))
        #expect(state.activeToast?.id == restart.id)

        state.dismiss()
        #expect(state.activeToast?.id == first.id)
        #expect(state.discardQueued(forAccount: hex("a1")).isEmpty)
        #expect(state.activeToast == nil)
    }

    /// Settings knows the profile by its label, and signing out by its public key.
    @Test func aRelayNoticeLeavesWithTheProfileItIsAbout() {
        let appState = AppState.test()
        appState.accountStore.accounts = [accountSummary("primary", byte: "a1")]

        appState.enqueue(.warning("Relay lists updated", duration: .infinity), accountRef: "primary")
        #expect(appState.toastState.activeToast != nil)
        appState.toastState.discardQueued(forAccount: hex("a1"))
        #expect(appState.toastState.activeToast == nil)
    }

    @Test func erasingDropsEveryQueuedToastWithoutCountingThemSeen() {
        let state = ToastState()
        let first = Toast.warning("Invitation not sent", duration: .infinity)
        let second = Toast.warning("Group details not updated", duration: .infinity)
        var seen: [UUID] = []

        state.enqueue(first, accountID: hex("a1"), groupID: hex("e1"), commitID: hex("c1")) { seen.append(first.id) }
        state.enqueue(second, accountID: hex("b2"), groupID: hex("e2"), commitID: hex("c2")) { seen.append(second.id) }

        state.discardAllQueued()
        #expect(state.activeToast == nil)

        state.dismiss()
        #expect(seen.isEmpty)
        #expect(state.activeToast == nil)
    }

    @Test func queuedToastWaitsForTheAppLockShieldToComeDown() async throws {
        let sleeper = ControlledSleeper()
        let state = ToastState { try await sleeper.sleep(.nanoseconds($0)) }
        let warning = Toast.warning("Invitation not sent")
        var seen: [UUID] = []
        let visible = { (active: Bool, shield: AppLockController.Shield) in
            state.setVisible(active && shield == .hidden)
        }

        visible(true, .locked)
        state.enqueue(warning, accountID: hex("a1"), groupID: hex("e1"), commitID: hex("c1")) { seen.append(warning.id) }
        #expect(state.activeToast?.id == warning.id)
        #expect(sleeper.requestedDelays.isEmpty)

        visible(true, .hidden)
        try await eventually { sleeper.sleepingCount == 1 }
        sleeper.releaseAll()
        try await eventually { seen == [warning.id] }
        #expect(state.activeToast == nil)
    }
}
