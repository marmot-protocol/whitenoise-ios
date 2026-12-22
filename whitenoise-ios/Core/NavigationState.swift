import Foundation
import Observation

struct AppProfileLink: Identifiable, Equatable {
    let npub: String
    var id: String { npub }
}

struct ConversationNavigationKey: Equatable, Hashable {
    let accountRef: String
    let groupIdHex: String
}

struct InPlaceChatJump: Equatable {
    let id = UUID()
    let accountRef: String
    let groupIdHex: String
    let messageIdHex: String?
    let performance: ConversationOpenPerformance?

    static func == (lhs: InPlaceChatJump, rhs: InPlaceChatJump) -> Bool {
        lhs.id == rhs.id
    }
}

@Observable
final class NavigationState {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    private(set) var pendingProfile: AppProfileLink?
    private(set) var pendingChatPerformance: ConversationOpenPerformance?
    private(set) var pendingChatId: String?
    private(set) var pendingChatAccountRef: String?
    private(set) var pendingChatMessageIdHex: String?
    private(set) var pendingInPlaceJump: InPlaceChatJump?
    private(set) var mountedConversationTokens: [ConversationNavigationKey: Set<UUID>] = [:]
    private(set) var conversationOverlayTokens: [ConversationNavigationKey: Set<UUID>] = [:]
    private(set) var conversationComposerSheetTokens: [ConversationNavigationKey: Set<UUID>] = [:]
    private(set) var visibleChat: VisibleChatRoute?
    /// The route token returned by `beginViewingChat` before any in-place ReInit
    /// successor follow, so `endViewingChat(originalRoute)` still clears `visibleChat`.
    private var visibleChatOriginRoute: VisibleChatRoute?
    private(set) var incomingFileShare: IncomingFileShare?
    private(set) var routedIncomingFiles: [VisibleChatRoute: IncomingFileShare] = [:]

    var pendingIncomingFiles: [URL] {
        (incomingFileShare?.urls ?? []) + routedIncomingFiles.values.flatMap(\.urls)
    }

    @MainActor
    func receiveIncomingFile(_ url: URL) {
        incomingFileShare = incomingFileShare?.receiving([url]) ?? IncomingFileShare(urls: [url])
    }

    @MainActor
    func routeIncomingFiles(to route: VisibleChatRoute) {
        guard let share = incomingFileShare else { return }
        incomingFileShare = nil
        returnIncomingFiles(share.urls, to: route)
    }

    @MainActor
    func returnIncomingFiles(_ urls: [URL], to route: VisibleChatRoute) {
        guard !urls.isEmpty else { return }
        routedIncomingFiles[route] = routedIncomingFiles[route]?.receiving(urls) ?? IncomingFileShare(urls: urls)
    }

    func hasIncomingFiles(for route: VisibleChatRoute) -> Bool {
        routedIncomingFiles[route] != nil
    }

    @MainActor
    func takeIncomingFiles(for route: VisibleChatRoute) -> [URL] {
        routedIncomingFiles.removeValue(forKey: route)?.urls ?? []
    }

    @MainActor
    func discardIncomingFiles() -> [URL] {
        let routed = Set(routedIncomingFiles.values.flatMap(\.urls))
        let urls = (incomingFileShare?.urls ?? []).filter { !routed.contains($0) }
        incomingFileShare = nil
        return urls
    }

    @MainActor
    func discardRoutedIncomingFiles(outside accountRef: String?) -> [URL] {
        let released = routedIncomingFiles.filter { $0.key.accountRef != accountRef }
        for route in released.keys { routedIncomingFiles[route] = nil }
        return released.values.flatMap(\.urls)
    }

    @MainActor
    func presentProfile(npub: String) {
        pendingProfile = AppProfileLink(npub: npub)
    }

    @MainActor
    func clearPendingProfile() {
        pendingProfile = nil
    }

    @MainActor
    func presentChat(
        groupIdHex: String,
        accountRef: String? = nil,
        messageIdHex: String? = nil,
        performance: ConversationOpenPerformance? = nil
    ) -> String? {
        pendingInPlaceJump = nil
        pendingChatPerformance = performance
        let activatedAccountRef: String?
        if let accountRef, !accountRef.isEmpty {
            pendingChatAccountRef = accountRef
            activatedAccountRef = accountRef
        } else {
            pendingChatAccountRef = nil
            activatedAccountRef = nil
        }

        let messageId = messageIdHex?.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingChatMessageIdHex = messageId?.isEmpty == false ? messageId : nil
        pendingChatId = groupIdHex
        return activatedAccountRef
    }

    @MainActor
    func clearPendingChat() {
        pendingChatPerformance = nil
        pendingChatId = nil
        pendingChatAccountRef = nil
        pendingChatMessageIdHex = nil
    }

    @MainActor
    func requestInPlaceJump(
        accountRef: String,
        groupIdHex: String,
        messageIdHex: String?,
        performance: ConversationOpenPerformance?
    ) {
        let trimmed = messageIdHex?.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingInPlaceJump = InPlaceChatJump(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            messageIdHex: trimmed?.isEmpty == false ? trimmed : nil,
            performance: performance
        )
    }

    @MainActor
    func clearInPlaceJump(id: UUID) {
        if pendingInPlaceJump?.id == id {
            pendingInPlaceJump = nil
        }
    }

    @MainActor
    func setMountedConversation(active: Bool, accountRef: String?, groupIdHex: String, token: UUID) {
        updateTokenSet(&mountedConversationTokens, active: active, accountRef: accountRef, groupIdHex: groupIdHex, token: token)
    }

    func canConsumeInPlaceJump(accountRef: String?, groupIdHex: String?) -> Bool {
        hasActiveToken(in: mountedConversationTokens, accountRef: accountRef, groupIdHex: groupIdHex)
    }

    @MainActor
    func setConversationOverlay(active: Bool, accountRef: String?, groupIdHex: String, token: UUID) {
        updateTokenSet(&conversationOverlayTokens, active: active, accountRef: accountRef, groupIdHex: groupIdHex, token: token)
    }

    @MainActor
    func setConversationComposerSheet(active: Bool, accountRef: String?, groupIdHex: String, token: UUID) {
        updateTokenSet(&conversationComposerSheetTokens, active: active, accountRef: accountRef, groupIdHex: groupIdHex, token: token)
    }

    @MainActor
    func clearConversationNavigationState(accountRef: String?, groupIdHex: String) {
        guard let accountRef, !accountRef.isEmpty else { return }
        let key = ConversationNavigationKey(accountRef: accountRef, groupIdHex: groupIdHex)
        mountedConversationTokens.removeValue(forKey: key)
        conversationOverlayTokens.removeValue(forKey: key)
        conversationComposerSheetTokens.removeValue(forKey: key)
    }

    func hasConversationOverlay(accountRef: String?, groupIdHex: String?) -> Bool {
        hasActiveToken(in: conversationOverlayTokens, accountRef: accountRef, groupIdHex: groupIdHex)
            || hasActiveToken(in: conversationComposerSheetTokens, accountRef: accountRef, groupIdHex: groupIdHex)
    }

    private func updateTokenSet(
        _ storage: inout [ConversationNavigationKey: Set<UUID>],
        active: Bool,
        accountRef: String?,
        groupIdHex: String,
        token: UUID
    ) {
        guard let accountRef, !accountRef.isEmpty else { return }
        let key = ConversationNavigationKey(accountRef: accountRef, groupIdHex: groupIdHex)
        if active {
            storage[key, default: []].insert(token)
        } else if var tokens = storage[key] {
            tokens.remove(token)
            if tokens.isEmpty {
                storage.removeValue(forKey: key)
            } else {
                storage[key] = tokens
            }
        }
    }

    private func hasActiveToken(
        in storage: [ConversationNavigationKey: Set<UUID>],
        accountRef: String?,
        groupIdHex: String?
    ) -> Bool {
        guard let accountRef, !accountRef.isEmpty, let groupIdHex else { return false }
        let key = ConversationNavigationKey(accountRef: accountRef, groupIdHex: groupIdHex)
        return !(storage[key]?.isEmpty ?? true)
    }

    @MainActor
    @discardableResult
    func beginViewingChat(groupIdHex: String, activeAccountRef: String?) -> VisibleChatRoute? {
        guard let activeAccountRef else { return nil }
        let route = VisibleChatRoute(accountRef: activeAccountRef, groupIdHex: groupIdHex)
        visibleChat = route
        visibleChatOriginRoute = route
        return route
    }

    @MainActor
    func endViewingChat(_ route: VisibleChatRoute) {
        if visibleChat == route || visibleChatOriginRoute == route {
            visibleChat = nil
            visibleChatOriginRoute = nil
        }
    }

    @MainActor
    func followReinitializedChat(from oldGroupIdHex: String, to newGroupIdHex: String) {
        guard let current = visibleChat, current.groupIdHex == oldGroupIdHex else { return }
        visibleChat = VisibleChatRoute(accountRef: current.accountRef, groupIdHex: newGroupIdHex)
    }

    func isViewingNotificationDestination(
        accountRef: String,
        groupIdHex: String,
        appSceneActive: Bool
    ) -> Bool {
        !LocalNotificationSuppressionPolicy.shouldPresent(
            localNotificationsEnabled: true,
            appSceneActive: appSceneActive,
            updateAccountRef: accountRef,
            updateGroupIdHex: groupIdHex,
            visibleChat: visibleChat
        )
    }
}
