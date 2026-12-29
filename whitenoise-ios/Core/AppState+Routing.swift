import Foundation
import MarmotKit

extension AppState {
    func beginConversationOpenPerformance() -> ConversationOpenPerformance {
        conversationOpenPerformance?.finish(.cancelled, recorder: productAnalytics)
        let attempt = ConversationOpenPerformance(start: .now, ticket: productAnalytics.ticket())
        conversationOpenPerformance = attempt
        return attempt
    }

    @MainActor
    func presentProfile(npub: String) {
        guard !blocksAccountWork else { return }
        navigation.presentProfile(npub: npub)
    }

    @MainActor
    func clearPendingProfile() {
        navigation.clearPendingProfile()
    }

    /// Request navigation into a chat (e.g. just after creating one).
    @MainActor
    func presentChat(groupIdHex: String, accountRef: String? = nil, messageIdHex: String? = nil) {
        guard !blocksAccountWork else { return }
        let requestedAccountRef = accountRef?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let requestedAccountRef, !requestedAccountRef.isEmpty {
            guard canRoute(toAccountRef: requestedAccountRef) else { return }
            if let accountRef = navigation.presentChat(
                groupIdHex: groupIdHex,
                accountRef: requestedAccountRef,
                messageIdHex: messageIdHex,
                performance: beginConversationOpenPerformance()
            ) {
                activeAccountRef = accountRef
            }
            return
        }

        _ = navigation.presentChat(
            groupIdHex: groupIdHex,
            accountRef: nil,
            messageIdHex: messageIdHex,
            performance: beginConversationOpenPerformance()
        )
    }

    @MainActor
    func presentNotification(route: LocalNotificationRoute) {
        presentChat(
            groupIdHex: route.groupIdHex,
            accountRef: route.accountRef,
            messageIdHex: route.messageIdHex
        )
    }

    @MainActor
    func presentDevices(route: LocalDevicesNotificationRoute) {
        guard let account = accounts.first(where: {
            $0.accountIdHex.caseInsensitiveCompare(route.accountIdHex) == .orderedSame
        }), isAccountEligibleForDeviceSecurity(
            accountIdHex: account.accountIdHex,
            accountRef: account.label
        ) else {
            return
        }
        clearPendingChat()
        deviceLinks.sheetDismissed()
        if activeAccountRef != account.label {
            activeAccountRef = account.label
        }
        navigation.presentDevices(accountIdHex: account.accountIdHex, accountRef: account.label)
    }

    @MainActor
    func presentDevicesForActiveAccount() {
        guard let account = activeAccount,
              isAccountEligibleForDeviceSecurity(
                  accountIdHex: account.accountIdHex,
                  accountRef: account.label
              ) else { return }
        clearPendingChat()
        navigation.presentDevices(accountIdHex: account.accountIdHex, accountRef: account.label)
    }

    @MainActor
    func canConsumePendingDevicesRoute(_ route: PendingDevicesRoute) -> Bool {
        guard let activeAccount,
              activeAccount.accountIdHex.caseInsensitiveCompare(route.accountIdHex) == .orderedSame
        else {
            return false
        }
        return isAccountEligibleForDeviceSecurity(
            accountIdHex: route.accountIdHex,
            accountRef: route.accountRef
        )
    }

    @MainActor
    func clearPendingDevicesRoute() {
        navigation.clearPendingDevicesRoute()
    }

    @MainActor
    func clearPendingChat() {
        navigation.clearPendingChat()
    }

    @MainActor
    @discardableResult
    func beginViewingChat(groupIdHex: String) -> VisibleChatRoute? {
        navigation.beginViewingChat(groupIdHex: groupIdHex, activeAccountRef: activeAccountRef)
    }

    @MainActor
    func endViewingChat(_ route: VisibleChatRoute) {
        navigation.endViewingChat(route)
    }

    @MainActor
    func followReinitializedChat(from oldGroupIdHex: String, to newGroupIdHex: String) {
        navigation.followReinitializedChat(from: oldGroupIdHex, to: newGroupIdHex)
    }

    func isViewingNotificationDestination(accountRef: String, groupIdHex: String) -> Bool {
        navigation.isViewingNotificationDestination(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            appSceneActive: isAppSceneActive
        )
    }

    /// Route an inbound deep link (from `.onOpenURL`).
    @MainActor
    func handle(url: URL) {
        if url.isFileURL {
            receiveIncomingFile(url)
            return
        }
        productActivation(.foregroundDeepLink)
        switch DeepLink.parse(url) {
        case .profile(let npub):
            presentProfile(npub: npub)
        case .chat(let groupIdHex):
            presentChat(groupIdHex: groupIdHex)
        case nil:
            break
        }
    }

    @MainActor
    private func receiveIncomingFile(_ url: URL) {
        navigation.receiveIncomingFile(url)
        let pending = navigation.pendingIncomingFiles
        Task.detached(priority: .utility) { IncomingFileInbox.removeStale(keeping: pending) }
    }

    @MainActor
    func sendIncomingFiles(toGroupIdHex groupIdHex: String, accountRef: String) {
        guard let activeAccountRef, activeAccountRef == accountRef else { return }
        navigation.routeIncomingFiles(to: VisibleChatRoute(accountRef: activeAccountRef, groupIdHex: groupIdHex))
        guard visibleChat?.groupIdHex != groupIdHex else { return }
        presentChat(groupIdHex: groupIdHex)
    }

    @MainActor
    func releaseIncomingFiles(outside accountRef: String?) {
        let urls = navigation.discardRoutedIncomingFiles(outside: accountRef)
        guard !urls.isEmpty else { return }
        Task.detached(priority: .utility) { IncomingFileInbox.remove(urls) }
    }

    @MainActor
    func discardIncomingFiles() {
        let urls = navigation.discardIncomingFiles()
        Task.detached(priority: .utility) { IncomingFileInbox.remove(urls) }
    }

    private func canRoute(toAccountRef accountRef: String) -> Bool {
        accounts.contains { account in
            account.label == accountRef && !account.signedOut
        }
    }
}
