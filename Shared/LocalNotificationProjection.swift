import Foundation
import MarmotKit

nonisolated struct LocalNotificationRoute: Equatable, Hashable {
    let accountRef: String
    let groupIdHex: String
    let notificationKey: String
    let messageIdHex: String?
}

nonisolated enum DeviceSecurityNotificationKind: String, Equatable, Hashable, Sendable {
    case signIn = "sign_in"
    case compromise = "compromise"
}

nonisolated struct LocalDevicesNotificationRoute: Equatable, Hashable, Sendable {
    let accountIdHex: String
    let accountRef: String
    let kind: DeviceSecurityNotificationKind
}

nonisolated struct DeviceSecurityNotificationPresentation: Equatable, Sendable {
    let identifier: String
    let threadIdentifier: String
    let title: String
    let body: String
    let categoryIdentifier: String
    let quiet: Bool
    let highPriority: Bool
    let userInfo: [String: String]
}

/// Session-scoped cleanup generation stamped onto app-scheduled notifications so
/// current-session recreated chats survive an in-flight deletion sweep without
/// letting notifications from prior app launches collide with a reset epoch.
nonisolated struct ConversationCleanupStamp: Equatable, Hashable, Sendable {
    let sessionID: String
    let generation: UInt64

    var encoded: String { "\(sessionID):\(generation)" }

    init(sessionID: String, generation: UInt64) {
        self.sessionID = sessionID
        self.generation = generation
    }

    init?(encoded: String) {
        guard let separator = encoded.lastIndex(of: ":") else { return nil }
        let session = String(encoded[..<separator])
        let generationRaw = encoded[encoded.index(after: separator)...]
        guard !session.isEmpty, let generation = UInt64(generationRaw) else { return nil }
        self.sessionID = session
        self.generation = generation
    }

    func protects(against sweep: ConversationCleanupStamp) -> Bool {
        sessionID == sweep.sessionID && generation >= sweep.generation
    }
}

nonisolated struct LocalNotificationPresentation: Equatable {
    let identifier: String
    let threadIdentifier: String
    let title: String
    let body: String
    let route: LocalNotificationRoute
    let timestamp: Date
    let userInfo: [String: String]
    // Defaulted so display-only presentations (summaries, failure fallbacks)
    // stay action-free without touching every construction site.
    var categoryIdentifier: String? = nil
    // Communication-notification decoration inputs; defaulted so summaries and
    // fallbacks stay undecorated. The picture URL is pre-sanitized.
    var senderName: String? = nil
    var senderAccountIdHex: String? = nil
    var senderPictureUrl: String? = nil
    var isGroupConversation: Bool = false
}

/// Projects Marmot's per-account unread aggregates into the single numeric
/// badge iOS can render on the app icon. Marmot's aggregate carries pending
/// invites and manual-only reminders without overlapping message totals.
nonisolated enum ApplicationBadgeCountProjection {
    static func count<S: Sequence>(for summaries: S) -> Int
    where S.Element == AccountUnreadFfi {
        var total: UInt64 = 0
        for summary in summaries {
            let contribution = contribution(for: summary)
            let (sum, overflow) = total.addingReportingOverflow(contribution)
            total = overflow ? UInt64.max : sum
        }
        return Int(min(total, UInt64(Int.max)))
    }

    static func contribution(for summary: AccountUnreadFfi) -> UInt64 {
        let (count, overflow) = summary.unreadCount.addingReportingOverflow(
            summary.attentionOnlyConversations
        )
        let boundedCount = overflow ? UInt64.max : count
        return boundedCount == 0 && summary.hasUnread ? 1 : boundedCount
    }
}

nonisolated enum LocalNotificationProjection {
    static let accountRefKey = "dm_account_ref"
    static let groupIdHexKey = "dm_group_id_hex"
    static let notificationKeyKey = "dm_notification_key"
    static let messageIdHexKey = "dm_message_id_hex"
    static let isMentionKey = "dm_is_mention"
    static let accountIdHexKey = "dm_account_id_hex"
    static let quickReactionEmojiKey = "dm_quick_reaction_emoji"
    static let deliveryDispositionKey = "dm_delivery_disposition"
    static let aggregateOverflowSummaryKey = "dm_is_aggregate_overflow_summary"
    static let conversationCleanupGenerationKey = "dm_conversation_cleanup_generation"
    static let quietDisposition = "quiet"
    static let fallbackDisposition = "fallback"
    static let actionFailureDisposition = "action_failure"
    static let deviceSecurityKindKey = "dm_device_security_kind"
    static let deviceSecurityQuietKey = "dm_device_security_quiet"

    private static let maxPreviewLength = 240

    /// `nickname` resolves the viewer's private label for a (owner, contact)
    /// pair — the same App-Group-backed override the in-app UI reads — so a set
    /// nickname wins over the kind:0 sender name in notification titles too.
    /// Defaults to none so the many test/summary call sites stay unchanged.
    ///
    /// `previewMode` is the single redaction point for every delivery path: the
    /// foreground presenter, the extension's primary content, its additional
    /// presentations, and overflow summaries all build their content here, so a
    /// presentation that carries no sender or preview cannot leak one
    /// downstream. It defaults to the fully revealing mode to match the
    /// permissive defaults of the other policy inputs; the two production call
    /// sites pass `NotificationPreviewStore.mode()`.
    ///
    /// `knownName` names a mentioned account from local profile state that
    /// the caller read beforehand (see `mentionLookupAccountIdHexes`).
    static func makePresentation(
        for update: NotificationUpdateFfi,
        nickname: (String, String) -> String? = { _, _ in nil },
        knownName: (String) -> String? = { _ in nil },
        previewMode: NotificationPreviewMode = .senderAndMessage,
        quickReactionEmoji: String? = nil
    ) -> LocalNotificationPresentation? {
        guard !update.isFromSelf else { return nil }

        let route = LocalNotificationRoute(
            accountRef: update.accountRef,
            groupIdHex: update.groupIdHex,
            notificationKey: notificationIdentifier(for: update),
            messageIdHex: update.messageIdHex
        )

        let senderName = displayName(
            for: update.sender,
            nickname: nickname(update.accountIdHex, update.sender.accountIdHex)
        )
        let mentionName: (String) -> String? = { accountIdHex in
            mentionedName(
                accountIdHex,
                in: update,
                nickname: nickname(update.accountIdHex, accountIdHex),
                knownName: knownName
            )
        }
        // A withheld preview reuses the existing "no preview text" wording
        // ("Alice sent a message", "Alice mentioned you"), so sender-only
        // delivery needs no separate copy.
        let preview = previewMode.revealsMessageContent
            ? notificationPreview(update.previewText, isSticker: update.sticker != nil, mentionName: mentionName)
            : nil
        let reaction = previewMode.revealsMessageContent
            ? reactionContent(for: update, mentionName: mentionName)
            : nil
        let content = previewMode.revealsSenderIdentity
            ? contentText(
                trigger: update.trigger,
                isDm: update.isDm,
                isMention: update.isMention,
                senderName: senderName,
                groupName: ContentSanitizer.groupName(update.groupName),
                preview: preview,
                reaction: reaction
            )
            : genericContentText()

        // Quick-react is offered only on non-reaction messages when the active
        // preview policy reveals message content, binding the exact emoji shown
        // at delivery so later quick-reaction edits never change what a delivered
        // notification sends.
        let boundQuickReactionEmoji: String? = if update.trigger == .newMessage,
                                                   let messageIdHex = update.messageIdHex,
                                                   !messageIdHex.isEmpty,
                                                   update.reactionEmoji == nil,
                                                   previewMode.revealsMessageContent
        {
            NotificationQuickReactionStore.validatedEmoji(quickReactionEmoji)
        } else {
            nil
        }

        var extraUserInfo: [String: String] = [
            isMentionKey: update.isMention ? "1" : "0",
            accountIdHexKey: update.accountIdHex,
        ]
        if let boundQuickReactionEmoji {
            extraUserInfo[quickReactionEmojiKey] = boundQuickReactionEmoji
        }

        return LocalNotificationPresentation(
            identifier: route.notificationKey,
            threadIdentifier: threadIdentifier(for: update),
            title: content.title,
            body: content.body,
            route: route,
            timestamp: Date(timeIntervalSince1970: TimeInterval(update.timestampMs) / 1000),
            userInfo: userInfo(for: route).merging(
                extraUserInfo,
                uniquingKeysWith: { _, new in new }
            ),
            categoryIdentifier: NotificationActionCategory.identifier(
                trigger: update.trigger,
                messageIdHex: update.messageIdHex,
                quickReactionEmoji: boundQuickReactionEmoji
            ),
            // Dropping the sender fields is what keeps the generic mode out of
            // the communication intent: the decorator returns the content
            // untouched without a sender name, so no name, avatar, or intent
            // `content` is donated, and no avatar is fetched.
            senderName: previewMode.revealsSenderIdentity ? senderName : nil,
            senderAccountIdHex: previewMode.revealsSenderIdentity ? update.sender.accountIdHex : nil,
            // Only message notifications may carry a sender picture URL; group
            // invites and membership notices never expose an untrusted URL.
            senderPictureUrl: previewMode.revealsSenderIdentity && update.trigger == .newMessage
                ? ContentSanitizer.imageURL(update.sender.pictureUrl)?.absoluteString
                : nil,
            isGroupConversation: previewMode.revealsSenderIdentity && !update.isDm
        )
    }

    /// Indistinguishable from the extension's fallback content, so a generic
    /// notification does not disclose that local state existed for it.
    static func genericContentText() -> (title: String, body: String) {
        (title: L10n.string("White Noise"), body: L10n.string("New encrypted message"))
    }

    /// Accounts mentioned in the previews these updates will show, for one
    /// local profile read before presenting them. Empty when the preview mode
    /// hides message text, and skips accounts the update already names.
    static func mentionLookupAccountIdHexes(
        in updates: [NotificationUpdateFfi],
        previewMode: NotificationPreviewMode
    ) -> [String] {
        guard previewMode.revealsMessageContent else { return [] }
        var ids: [String] = []
        for update in updates where !update.isFromSelf {
            for text in [update.previewText, update.reactedToPreview].compactMap({ $0 }) {
                for id in NotificationMentionText.mentionedAccountIdHexes(in: text)
                where !ids.contains(id) && namedUser(id, in: update) == nil {
                    ids.append(id)
                    if ids.count == NotificationMentionText.maxLookups { return ids }
                }
            }
        }
        return ids
    }

    /// Mention bit persisted alongside the route so `willPresent` can
    /// re-evaluate a mode change against the original message, not a guess.
    /// Absent (pre-upgrade notifications) reads as a mention so only an
    /// explicit non-mention is suppressible by a later mentions-only switch.
    static func isMention(from userInfo: [AnyHashable: Any]) -> Bool {
        guard let raw = stringValue(userInfo[isMentionKey]) else { return true }
        return raw != "0"
    }

    static func accountIdHex(from userInfo: [AnyHashable: Any]) -> String? {
        guard let value = stringValue(userInfo[accountIdHexKey]), !value.isEmpty else { return nil }
        return value
    }

    static func quickReactionEmoji(from userInfo: [AnyHashable: Any]) -> String? {
        NotificationQuickReactionStore.validatedEmoji(stringValue(userInfo[quickReactionEmojiKey]))
    }

    static func isQuietOrFallback(from userInfo: [AnyHashable: Any]) -> Bool {
        guard let disposition = stringValue(userInfo[deliveryDispositionKey]) else { return false }
        return disposition == quietDisposition || disposition == fallbackDisposition
    }

    static func isActionFailure(from userInfo: [AnyHashable: Any]) -> Bool {
        stringValue(userInfo[deliveryDispositionKey]) == actionFailureDisposition
    }

    static func deviceSecurityNotificationIdentifier(
        accountIdHex: String,
        kind: DeviceSecurityNotificationKind
    ) -> String {
        "device-security:\(kind.rawValue):\(accountIdHex)"
    }

    /// Builds a privacy-preserving local notification for an unknown sign-in
    /// review or key-compromise warning. Never includes the account name,
    /// public key, or untrusted self-reported client name.
    static func makeDeviceSecurityPresentation(
        accountIdHex: String,
        accountRef: String,
        kind: DeviceSecurityNotificationKind,
        count: Int = 1,
        previewMode: NotificationPreviewMode = .generic,
        quiet: Bool = false
    ) -> DeviceSecurityNotificationPresentation {
        let boundedCount = max(count, 1)
        let title: String
        let body: String
        let categoryIdentifier: String
        switch kind {
        case .signIn:
            categoryIdentifier = NotificationActionCategory.deviceSecuritySignIn
            if previewMode.revealsSenderIdentity {
                title = boundedCount == 1
                    ? L10n.string("New sign-in to review")
                    : L10n.plural("%lld new sign-ins to review", Int64(boundedCount))
                body = L10n.string("A device you haven’t linked signed in to your account. Open White Noise to check whether it’s yours.")
            } else {
                title = L10n.string("White Noise")
                body = L10n.string("Sign-in to review")
            }
        case .compromise:
            categoryIdentifier = NotificationActionCategory.deviceSecurityCompromise
            if previewMode.revealsSenderIdentity {
                title = L10n.string("Security check needed")
                body = L10n.string("Open White Noise to see what happened and what to do.")
            } else {
                title = L10n.string("White Noise")
                body = L10n.string("Security check needed")
            }
        }
        var userInfo = [
            accountIdHexKey: accountIdHex,
            accountRefKey: accountRef,
            deviceSecurityKindKey: kind.rawValue,
        ]
        if quiet {
            userInfo[deviceSecurityQuietKey] = "1"
        }
        return DeviceSecurityNotificationPresentation(
            identifier: deviceSecurityNotificationIdentifier(accountIdHex: accountIdHex, kind: kind),
            threadIdentifier: "device-security:\(accountIdHex)",
            title: title,
            body: body,
            categoryIdentifier: categoryIdentifier,
            quiet: quiet,
            highPriority: kind == .compromise && !quiet,
            userInfo: userInfo
        )
    }

    static func devicesRoute(from userInfo: [AnyHashable: Any]) -> LocalDevicesNotificationRoute? {
        guard let rawKind = stringValue(userInfo[deviceSecurityKindKey]),
              let kind = DeviceSecurityNotificationKind(rawValue: rawKind),
              let accountIdHex = stringValue(userInfo[accountIdHexKey]), !accountIdHex.isEmpty,
              let accountRef = stringValue(userInfo[accountRefKey]), !accountRef.isEmpty
        else { return nil }
        return LocalDevicesNotificationRoute(
            accountIdHex: accountIdHex,
            accountRef: accountRef,
            kind: kind
        )
    }

    static func isQuietDeviceSecurityNotification(from userInfo: [AnyHashable: Any]) -> Bool {
        stringValue(userInfo[deviceSecurityQuietKey]) == "1"
    }

    static func isAggregateOverflowSummary(from userInfo: [AnyHashable: Any]) -> Bool {
        stringValue(userInfo[aggregateOverflowSummaryKey]) == "1"
    }

    static func conversationCleanupStamp(from userInfo: [AnyHashable: Any]) -> ConversationCleanupStamp? {
        guard let raw = stringValue(userInfo[conversationCleanupGenerationKey]) else { return nil }
        return ConversationCleanupStamp(encoded: raw)
    }

    static func route(from userInfo: [AnyHashable: Any]) -> LocalNotificationRoute? {
        guard let accountRef = stringValue(userInfo[accountRefKey]), !accountRef.isEmpty,
              let groupIdHex = stringValue(userInfo[groupIdHexKey]), !groupIdHex.isEmpty,
              let notificationKey = stringValue(userInfo[notificationKeyKey]), !notificationKey.isEmpty
        else { return nil }

        return LocalNotificationRoute(
            accountRef: accountRef,
            groupIdHex: groupIdHex,
            notificationKey: notificationKey,
            messageIdHex: stringValue(userInfo[messageIdHexKey])
        )
    }

    static func userInfo(for route: LocalNotificationRoute) -> [String: String] {
        var userInfo = [
            accountRefKey: route.accountRef,
            groupIdHexKey: route.groupIdHex,
            notificationKeyKey: route.notificationKey
        ]
        if let messageIdHex = route.messageIdHex {
            userInfo[messageIdHexKey] = messageIdHex
        }
        return userInfo
    }

    private static func contentText(
        trigger: NotificationTriggerFfi,
        isDm: Bool,
        isMention: Bool,
        senderName: String,
        groupName: String?,
        preview: String?,
        reaction: (emoji: String, target: String?)?
    ) -> (title: String, body: String) {
        switch trigger {
        case .groupInvite:
            return (
                title: L10n.string("Group invite"),
                body: groupName.map { L10n.formatted("Invitation to %@", $0) }
                    ?? L10n.string("Open White Noise to view the invite")
            )
        case .removedFromGroup:
            return (
                title: groupName ?? L10n.string("White Noise"),
                body: L10n.string("You were removed from this chat.")
            )
        case .madeAdmin:
            return (
                title: groupName ?? L10n.string("White Noise"),
                body: L10n.string("You are now an admin.")
            )
        case .removedAsAdmin:
            return (
                title: groupName ?? L10n.string("White Noise"),
                body: L10n.string("You are no longer an admin.")
            )
        case .newMessage:
            if let reaction {
                return reactionContentText(
                    isDm: isDm,
                    senderName: senderName,
                    groupName: groupName,
                    reaction: reaction
                )
            }
            if isDm {
                return (title: senderName, body: preview ?? L10n.string("New encrypted message"))
            }
            if isMention {
                return (
                    title: groupName ?? L10n.string("Group message"),
                    body: preview.map { L10n.formatted("%@ mentioned you: %@", senderName, $0) }
                        ?? L10n.formatted("%@ mentioned you", senderName)
                )
            }
            return (
                title: groupName ?? L10n.string("Group message"),
                body: preview.map { L10n.formatted("%@: %@", senderName, $0) }
                    ?? L10n.formatted("%@ sent a message", senderName)
            )
        }
    }

    private static func reactionContentText(
        isDm: Bool,
        senderName: String,
        groupName: String?,
        reaction: (emoji: String, target: String?)
    ) -> (title: String, body: String) {
        if isDm {
            return (
                title: senderName,
                body: reaction.target.map { L10n.formatted("Reacted %@ to: “%@”", reaction.emoji, $0) }
                    ?? L10n.formatted("Reacted %@", reaction.emoji)
            )
        }
        return (
            title: groupName ?? L10n.string("Group message"),
            body: reaction.target.map {
                L10n.formatted("%@ reacted %@ to: “%@”", senderName, reaction.emoji, $0)
            } ?? L10n.formatted("%@ reacted %@", senderName, reaction.emoji)
        )
    }

    private static func reactionContent(
        for update: NotificationUpdateFfi,
        mentionName: (String) -> String?
    ) -> (emoji: String, target: String?)? {
        guard let raw = update.reactionEmoji else { return nil }
        let emoji = ContentSanitizer.reactionEmoji(raw)
        guard !emoji.isEmpty else { return nil }
        return (emoji: emoji, target: notificationPreview(update.reactedToPreview, mentionName: mentionName))
    }

    /// A mention reads as the conversation shows it: the viewer's nickname,
    /// then the name MDK attached for the receiver or sender, then the
    /// caller's profile read.
    private static func mentionedName(
        _ accountIdHex: String,
        in update: NotificationUpdateFfi,
        nickname: String?,
        knownName: (String) -> String?
    ) -> String? {
        usableName(nickname)
            ?? namedUser(accountIdHex, in: update)
            ?? usableName(knownName(accountIdHex))
    }

    private static func namedUser(_ accountIdHex: String, in update: NotificationUpdateFfi) -> String? {
        [update.receiver, update.sender]
            .first { $0.accountIdHex.caseInsensitiveCompare(accountIdHex) == .orderedSame }
            .flatMap { usableName($0.displayName) }
    }

    /// `IdentityPresentation` won't show a name that is itself a 32-byte key,
    /// so treat one as no name and let the next source answer.
    private static func usableName(_ raw: String?) -> String? {
        ContentSanitizer.displayName(raw).flatMap { Hex.is32Bytes($0) ? nil : $0 }
    }

    private static func displayName(for user: NotificationUserFfi, nickname: String?) -> String {
        // A private nickname overrides the kind:0 sender name; it is already
        // sanitized at the store boundary but re-checked here for safety.
        IdentityPresentation.text(
            accountIdHex: user.accountIdHex,
            knownName: ContentSanitizer.displayName(nickname) ?? user.displayName,
            unknown: .sender
        )
    }

    private static func sanitizedPreview(_ raw: String?) -> String? {
        ContentSanitizer.compactSingleLine(raw, maxLength: maxPreviewLength)
    }

    private static func notificationPreview(
        _ raw: String?,
        isSticker: Bool = false,
        mentionName: (String) -> String?
    ) -> String? {
        // A sticker message's content is empty; its `sticker` tag is the message.
        if isSticker, raw?.isEmpty ?? true { return L10n.string("Sticker") }
        guard let raw else { return nil }
        if let label = RemoteGiphyMedia.envelopePreviewText(for: raw) {
            return label
        }
        return sanitizedPreview(NotificationMentionText.replacingMentions(
            in: MarkdownTimestampTokenText.replacingTokens(in: raw),
            name: mentionName
        ))
    }

    private static func notificationIdentifier(for update: NotificationUpdateFfi) -> String {
        if !update.notificationKey.isEmpty {
            return update.notificationKey
        }
        if let messageIdHex = update.messageIdHex, !messageIdHex.isEmpty {
            return "\(update.accountRef):\(update.groupIdHex):\(messageIdHex)"
        }
        return "\(update.accountRef):\(update.groupIdHex):\(update.timestampMs)"
    }

    private static func threadIdentifier(for update: NotificationUpdateFfi) -> String {
        if !update.conversationKey.isEmpty {
            return update.conversationKey
        }
        return "\(update.accountRef):\(update.groupIdHex)"
    }

    private static func stringValue(_ value: Any?) -> String? {
        value as? String
    }
}
