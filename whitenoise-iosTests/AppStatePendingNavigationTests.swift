import Testing
import Foundation
@testable import whitenoise_ios
@testable import MarmotKit

/// Pending profile/chat navigation and visible-chat tracking on `AppState`.
@MainActor
struct AppStatePendingNavigationTests {
    @Test func routingIsBackedByFocusedNavigationState() async throws {
        let appState = AppState.test()
        appState.accountStore.accounts = [
            AccountSummaryFfi(label: "account-a", accountIdHex: hex("aa"), localSigning: true, signedOut: false, running: true),
            AccountSummaryFfi(label: "account-b", accountIdHex: hex("bb"), localSigning: true, signedOut: false, running: true)
        ]
        appState.activeAccountRef = "account-a"

        appState.presentProfile(npub: "npub1example")
        #expect(appState.navigation.pendingProfile == AppState.ProfileLink(npub: "npub1example"))
        #expect(appState.pendingProfile == appState.navigation.pendingProfile)

        appState.presentChat(
            groupIdHex: "group-a",
            accountRef: "account-b",
            messageIdHex: "  message-a  "
        )
        #expect(appState.activeAccountRef == "account-b")
        #expect(appState.navigation.pendingChatId == "group-a")
        #expect(appState.navigation.pendingChatAccountRef == "account-b")
        #expect(appState.navigation.pendingChatMessageIdHex == "message-a")

        appState.clearPendingChat()
        #expect(appState.navigation.pendingChatId == nil)
        #expect(appState.navigation.pendingChatAccountRef == nil)
        #expect(appState.navigation.pendingChatMessageIdHex == nil)
    }

    @Test func deferredChatPresentationPublishesNavigationIntentImmediately() async throws {
        let appState = AppState.test()
        appState.accountStore.accounts = [
            AccountSummaryFfi(
                label: "account-a",
                accountIdHex: hex("aa"),
                localSigning: true,
                signedOut: false,
                running: true
            )
        ]
        appState.activeAccountRef = "account-a"

        DeferredChatPresentation.present(groupIdHex: "group-a", using: appState)

        #expect(appState.navigation.pendingChatId == "group-a")
    }

    @Test func routedChatIgnoresMissingOrSignedOutAccounts() async throws {
        let appState = AppState.test()
        appState.accountStore.accounts = [
            AccountSummaryFfi(label: "account-a", accountIdHex: hex("aa"), localSigning: true, signedOut: false, running: true),
            AccountSummaryFfi(label: "account-b", accountIdHex: hex("bb"), localSigning: true, signedOut: true, running: false)
        ]
        appState.activeAccountRef = "account-a"

        appState.presentChat(groupIdHex: "group-stale", accountRef: "removed-account")

        #expect(appState.activeAccountRef == "account-a")
        #expect(appState.navigation.pendingChatId == nil)

        appState.presentChat(groupIdHex: "group-signed-out", accountRef: "account-b")

        #expect(appState.activeAccountRef == "account-a")
        #expect(appState.navigation.pendingChatId == nil)
    }

    @Test func visibleChatRouteTracksAccountAndClearsOnlyMatchingRoute() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account-a"

        let route = appState.beginViewingChat(groupIdHex: "group-a")

        #expect(route == VisibleChatRoute(accountRef: "account-a", groupIdHex: "group-a"))
        #expect(appState.visibleChat == route)
        #expect(appState.isViewingNotificationDestination(accountRef: "account-a", groupIdHex: "group-a"))
        #expect(!appState.isViewingNotificationDestination(accountRef: "account-a", groupIdHex: "group-b"))

        appState.setAppSceneActive(false)
        #expect(!appState.isViewingNotificationDestination(accountRef: "account-a", groupIdHex: "group-a"))

        appState.setAppSceneActive(true)
        appState.endViewingChat(VisibleChatRoute(accountRef: "account-b", groupIdHex: "group-a"))
        #expect(appState.visibleChat == route)

        if let route {
            appState.endViewingChat(route)
        }
        #expect(appState.visibleChat == nil)
    }

    private let routeA = VisibleChatRoute(accountRef: "account-a", groupIdHex: "group-a")
    private let routeB = VisibleChatRoute(accountRef: "account-a", groupIdHex: "group-b")

    @Test func filesArrivingBeforeAChatIsPickedJoinOneShareWithoutDuplicates() {
        let navigation = NavigationState()
        let first = URL(fileURLWithPath: "/tmp/Inbox/a.zip")
        let second = URL(fileURLWithPath: "/tmp/Inbox/b.pdf")

        for url in [first, second, first] {
            navigation.receiveIncomingFile(url)
        }

        #expect(navigation.incomingFileShare?.urls == [first, second])
    }

    @Test func filesWaitingForAChatCannotBeTaken() {
        let navigation = NavigationState()
        navigation.receiveIncomingFile(URL(fileURLWithPath: "/tmp/Inbox/a.zip"))

        #expect(navigation.takeIncomingFiles(for: routeA).isEmpty)
    }

    @Test func routedFilesStayWithTheFirstChatPicked() {
        let navigation = NavigationState()
        navigation.receiveIncomingFile(URL(fileURLWithPath: "/tmp/Inbox/a.zip"))

        navigation.routeIncomingFiles(to: routeA)
        navigation.routeIncomingFiles(to: routeB)

        #expect(navigation.takeIncomingFiles(for: routeB).isEmpty)
    }

    @Test func routedFilesAreTakenOnlyOnce() {
        let navigation = NavigationState()
        let file = URL(fileURLWithPath: "/tmp/Inbox/a.zip")
        navigation.receiveIncomingFile(file)
        navigation.routeIncomingFiles(to: routeA)

        #expect(navigation.takeIncomingFiles(for: routeA) == [file])
        #expect(navigation.takeIncomingFiles(for: routeA).isEmpty)
    }

    @Test func routedFilesBelongToTheAccountThatPickedTheChat() {
        let navigation = NavigationState()
        navigation.receiveIncomingFile(URL(fileURLWithPath: "/tmp/Inbox/a.zip"))
        navigation.routeIncomingFiles(to: routeA)

        let otherAccount = VisibleChatRoute(accountRef: "account-b", groupIdHex: routeA.groupIdHex)
        #expect(!navigation.hasIncomingFiles(for: otherAccount))
        #expect(navigation.takeIncomingFiles(for: otherAccount).isEmpty)
        #expect(navigation.hasIncomingFiles(for: routeA))
    }

    @Test func aFileArrivingAfterAChatWasPickedWaitsSeparatelyAndKeepsTheRoutedOne() {
        let navigation = NavigationState()
        let routed = URL(fileURLWithPath: "/tmp/Inbox/a.zip")
        let next = URL(fileURLWithPath: "/tmp/Inbox/b.zip")
        navigation.receiveIncomingFile(routed)
        navigation.routeIncomingFiles(to: routeA)

        navigation.receiveIncomingFile(next)

        #expect(navigation.incomingFileShare?.urls == [next])
        #expect(Set(navigation.pendingIncomingFiles) == [routed, next])
        #expect(navigation.discardIncomingFiles() == [next])
        #expect(navigation.takeIncomingFiles(for: routeA) == [routed])
    }

    @Test func cancellingAShareKeepsFilesARoutedShareStillOwns() {
        let navigation = NavigationState()
        let routed = URL(fileURLWithPath: "/tmp/Inbox/a.zip")
        let next = URL(fileURLWithPath: "/tmp/Inbox/b.zip")
        navigation.receiveIncomingFile(routed)
        navigation.routeIncomingFiles(to: routeA)
        navigation.receiveIncomingFile(routed)
        navigation.receiveIncomingFile(next)

        #expect(navigation.discardIncomingFiles() == [next])
        #expect(navigation.takeIncomingFiles(for: routeA) == [routed])
    }

    @Test func filesHandedBackToAChatJoinItsRoutedFiles() {
        let navigation = NavigationState()
        let first = URL(fileURLWithPath: "/tmp/Inbox/a.zip")
        let second = URL(fileURLWithPath: "/tmp/Inbox/b.zip")
        navigation.receiveIncomingFile(first)
        navigation.routeIncomingFiles(to: routeA)

        navigation.returnIncomingFiles([second, first], to: routeA)

        #expect(navigation.takeIncomingFiles(for: routeA) == [first, second])
    }

    @Test func switchingAccountsReleasesOnlyOtherAccountsRoutedFiles() {
        let appState = AppState.test()
        appState.activeAccountRef = "account-a"
        let kept = URL(fileURLWithPath: "/tmp/Inbox/a.zip")
        appState.navigation.receiveIncomingFile(kept)
        appState.sendIncomingFiles(toGroupIdHex: "group-a", accountRef: "account-a")

        appState.activeAccountRef = "account-b"

        #expect(appState.navigation.routedIncomingFiles.isEmpty)
    }

    @Test func filesPickedForAnotherAccountStayPending() {
        let appState = AppState.test()
        appState.activeAccountRef = "account-b"
        let file = URL(fileURLWithPath: "/tmp/Inbox/a.zip")
        appState.navigation.receiveIncomingFile(file)

        appState.sendIncomingFiles(toGroupIdHex: "group-a", accountRef: "account-a")

        #expect(appState.navigation.incomingFileShare?.urls == [file])
        #expect(appState.navigation.routedIncomingFiles.isEmpty)
        #expect(appState.navigation.pendingChatId == nil)
    }

    @Test func sendingFilesToTheVisibleChatLeavesItOnScreen() {
        let appState = AppState.test()
        appState.activeAccountRef = "account-a"
        appState.beginViewingChat(groupIdHex: "group-a")
        appState.navigation.receiveIncomingFile(URL(fileURLWithPath: "/tmp/Inbox/a.zip"))

        appState.sendIncomingFiles(toGroupIdHex: "group-a", accountRef: "account-a")

        #expect(appState.navigation.pendingChatId == nil)
    }

    @Test func sendingFilesToAnotherChatPresentsIt() {
        let appState = AppState.test()
        appState.activeAccountRef = "account-a"
        appState.beginViewingChat(groupIdHex: "group-a")
        appState.navigation.receiveIncomingFile(URL(fileURLWithPath: "/tmp/Inbox/a.zip"))

        appState.sendIncomingFiles(toGroupIdHex: "group-b", accountRef: "account-a")

        #expect(appState.navigation.pendingChatId == "group-b")
    }

    @Test func overlappingConversationInstancesKeepMountedAndOverlayTokensForIncomingView() {
        let navigation = NavigationState()
        let outgoingToken = UUID()
        let incomingToken = UUID()

        navigation.setMountedConversation(active: true, accountRef: "account-a", groupIdHex: "group-1", token: outgoingToken)
        navigation.setConversationOverlay(active: true, accountRef: "account-a", groupIdHex: "group-1", token: outgoingToken)
        navigation.setConversationComposerSheet(active: true, accountRef: "account-a", groupIdHex: "group-1", token: outgoingToken)

        // Incoming instance mounts before outgoing onDisappear runs.
        navigation.setMountedConversation(active: true, accountRef: "account-a", groupIdHex: "group-1", token: incomingToken)
        navigation.setConversationOverlay(active: true, accountRef: "account-a", groupIdHex: "group-1", token: incomingToken)
        navigation.setConversationComposerSheet(active: true, accountRef: "account-a", groupIdHex: "group-1", token: incomingToken)

        // Outgoing onDisappear clears only its own token.
        navigation.setMountedConversation(active: false, accountRef: "account-a", groupIdHex: "group-1", token: outgoingToken)
        navigation.setConversationOverlay(active: false, accountRef: "account-a", groupIdHex: "group-1", token: outgoingToken)
        navigation.setConversationComposerSheet(active: false, accountRef: "account-a", groupIdHex: "group-1", token: outgoingToken)

        #expect(navigation.canConsumeInPlaceJump(accountRef: "account-a", groupIdHex: "group-1"))
        #expect(navigation.hasConversationOverlay(accountRef: "account-a", groupIdHex: "group-1"))

        // Incoming instance clearing its own tokens removes the registration.
        navigation.setMountedConversation(active: false, accountRef: "account-a", groupIdHex: "group-1", token: incomingToken)
        navigation.setConversationOverlay(active: false, accountRef: "account-a", groupIdHex: "group-1", token: incomingToken)
        navigation.setConversationComposerSheet(active: false, accountRef: "account-a", groupIdHex: "group-1", token: incomingToken)

        #expect(!navigation.canConsumeInPlaceJump(accountRef: "account-a", groupIdHex: "group-1"))
        #expect(!navigation.hasConversationOverlay(accountRef: "account-a", groupIdHex: "group-1"))
    }

    @Test func conversationNavigationStateAndInPlaceJumpsAreScopedByAccountAndGroup() {
        let navigation = NavigationState()
        let token = UUID()

        navigation.setMountedConversation(active: true, accountRef: "account-a", groupIdHex: "group-1", token: token)
        navigation.setConversationOverlay(active: true, accountRef: "account-a", groupIdHex: "group-1", token: token)
        navigation.setMountedConversation(active: true, accountRef: "account-b", groupIdHex: "group-1", token: token)

        #expect(navigation.canConsumeInPlaceJump(accountRef: "account-a", groupIdHex: "group-1"))
        #expect(navigation.canConsumeInPlaceJump(accountRef: "account-b", groupIdHex: "group-1"))
        #expect(!navigation.canConsumeInPlaceJump(accountRef: "account-a", groupIdHex: "group-2"))
        #expect(navigation.hasConversationOverlay(accountRef: "account-a", groupIdHex: "group-1"))
        #expect(!navigation.hasConversationOverlay(accountRef: "account-b", groupIdHex: "group-1"))

        navigation.requestInPlaceJump(accountRef: "account-a", groupIdHex: "group-1", messageIdHex: "  msg-1  ", performance: nil)
        #expect(navigation.pendingInPlaceJump?.accountRef == "account-a")
        #expect(navigation.pendingInPlaceJump?.groupIdHex == "group-1")
        #expect(navigation.pendingInPlaceJump?.messageIdHex == "msg-1")

        if let jumpId = navigation.pendingInPlaceJump?.id {
            navigation.clearInPlaceJump(id: jumpId)
        }
        #expect(navigation.pendingInPlaceJump == nil)

        navigation.clearConversationNavigationState(accountRef: "account-a", groupIdHex: "group-1")
        #expect(!navigation.canConsumeInPlaceJump(accountRef: "account-a", groupIdHex: "group-1"))
        #expect(!navigation.hasConversationOverlay(accountRef: "account-a", groupIdHex: "group-1"))
        #expect(navigation.canConsumeInPlaceJump(accountRef: "account-b", groupIdHex: "group-1"))
    }
}
