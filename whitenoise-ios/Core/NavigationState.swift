import Foundation
import Observation

struct AppProfileLink: Identifiable, Equatable {
    let npub: String
    var id: String { npub }
}

struct InPlaceChatJump: Equatable {
    let id = UUID()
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
    private(set) var conversationOverlayGroupIdHex: String?
    private(set) var conversationComposerSheetGroupIdHex: String?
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
        groupIdHex: String,
        messageIdHex: String?,
        performance: ConversationOpenPerformance?
    ) {
        let trimmed = messageIdHex?.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingInPlaceJump = InPlaceChatJump(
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
    func setConversationOverlay(active: Bool, groupIdHex: String) {
        if active {
            conversationOverlayGroupIdHex = groupIdHex
        } else if conversationOverlayGroupIdHex == groupIdHex {
            conversationOverlayGroupIdHex = nil
        }
    }

    @MainActor
    func setConversationComposerSheet(active: Bool, groupIdHex: String) {
        if active {
            conversationComposerSheetGroupIdHex = groupIdHex
        } else if conversationComposerSheetGroupIdHex == groupIdHex {
            conversationComposerSheetGroupIdHex = nil
        }
    }

    func hasConversationOverlay(for groupIdHex: String?) -> Bool {
        guard let groupIdHex else { return false }
        return conversationOverlayGroupIdHex == groupIdHex
            || conversationComposerSheetGroupIdHex == groupIdHex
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
