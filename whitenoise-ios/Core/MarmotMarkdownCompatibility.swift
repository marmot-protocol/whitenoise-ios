import Foundation
import MarmotKit

extension MarkdownDocumentFfi {
    nonisolated init(blocks: [MarkdownBlockFfi], truncated: Bool) {
        self.init(
            blocks: blocks,
            truncated: truncated,
            blankLinesBefore: Data(repeating: 0, count: blocks.count)
        )
    }

    nonisolated static var emptyDocument: MarkdownDocumentFfi {
        MarkdownDocumentFfi(blocks: [], truncated: false)
    }
}

extension MarkdownListItemFfi {
    init(blocks: [MarkdownBlockFfi], checked: Bool?) {
        self.init(
            blocks: blocks,
            checked: checked,
            blankLinesBefore: Data(repeating: 0, count: blocks.count)
        )
    }
}

extension EncryptedMediaVersionFfi {
    nonisolated init?(wireValue: String) {
        switch wireValue {
        case "encrypted-media-v1":
            self = .v1
        case "encrypted-media-v2":
            self = .v2
        default:
            return nil
        }
    }

    nonisolated var wireValue: String {
        switch self {
        case .v1:
            return "encrypted-media-v1"
        case .v2:
            return "encrypted-media-v2"
        }
    }
}

extension AppGroupEncryptedMediaComponentFfi {
    init(
        componentId: UInt32,
        component: String,
        required: Bool,
        mediaFormat: String,
        allowedLocatorKinds: [String],
        defaultBlobEndpoints: [AppBlobEndpointFfi]
    ) {
        self.init(
            componentId: componentId,
            component: component,
            required: required,
            version: EncryptedMediaVersionFfi(wireValue: mediaFormat),
            mediaFormat: mediaFormat,
            allowedLocatorKinds: allowedLocatorKinds,
            defaultBlobEndpoints: defaultBlobEndpoints
        )
    }
}

extension AppGroupRecordFfi {
    init(
        groupIdHex: String,
        endpoint: String,
        name: String,
        description: String,
        admins: [String],
        relays: [String],
        nostrGroupIdHex: String,
        avatarUrl: String?,
        avatarDim: String?,
        avatarThumbhash: String?,
        imageHashHex: String? = nil,
        encryptedMedia: AppGroupEncryptedMediaComponentFfi,
        disappearingMessageSecs: UInt64 = 0,
        archived: Bool,
        pendingConfirmation: Bool,
        unrecoverable: Bool = false,
        selfMembership: SelfMembershipFfi = .member,
        leaveRequestPending: Bool = false,
        leaveRequestedAtMs: UInt64? = nil,
        leaveBlocked: Bool = false,
        disbanding: Bool = false,
        disbandRequest: DisbandRequestFfi? = nil,
        disbanded: Bool = false,
        reinitialized: Bool = false,
        successorGroupIdHex: String? = nil,
        successorStatus: ReInitSuccessorStatusFfi? = nil,
        welcomerAccountIdHex: String?,
        viaWelcomeMessageIdHex: String?
    ) {
        self.init(
            groupIdHex: groupIdHex,
            protocolProfile: .current,
            endpoint: endpoint,
            profilePresent: true,
            name: name,
            description: description,
            admins: admins,
            relays: relays,
            nostrGroupIdHex: nostrGroupIdHex,
            avatarUrl: avatarUrl,
            avatarDim: avatarDim,
            avatarThumbhash: avatarThumbhash,
            imageHashHex: imageHashHex,
            encryptedMedia: encryptedMedia,
            disappearingMessageSecs: disappearingMessageSecs,
            archived: archived,
            pendingConfirmation: pendingConfirmation,
            unrecoverable: unrecoverable,
            selfMembership: selfMembership,
            leaveRequestPending: leaveRequestPending,
            leaveRequestedAtMs: leaveRequestedAtMs,
            leaveBlocked: leaveBlocked,
            disbanding: disbanding,
            disbandRequest: disbandRequest,
            disbanded: disbanded,
            reinitialized: reinitialized,
            successorGroupIdHex: successorGroupIdHex,
            successorStatus: successorStatus,
            welcomerAccountIdHex: welcomerAccountIdHex,
            viaWelcomeMessageIdHex: viaWelcomeMessageIdHex
        )
    }
}

extension NotificationUpdateFfi {
    init(
        notificationKey: String,
        conversationKey: String,
        trigger: NotificationTriggerFfi,
        accountRef: String,
        accountIdHex: String,
        groupIdHex: String,
        groupName: String?,
        isDm: Bool,
        isMention: Bool,
        messageIdHex: String?,
        sender: NotificationUserFfi,
        receiver: NotificationUserFfi,
        previewText: String?,
        reactionEmoji: String?,
        reactedToPreview: String?,
        timestampMs: Int64,
        isFromSelf: Bool
    ) {
        self.init(
            notificationKey: notificationKey,
            conversationKey: conversationKey,
            trigger: trigger,
            trafficClass: .standard,
            accountRef: accountRef,
            accountIdHex: accountIdHex,
            groupIdHex: groupIdHex,
            groupName: groupName,
            isDm: isDm,
            isMention: isMention,
            messageIdHex: messageIdHex,
            sender: sender,
            receiver: receiver,
            previewText: previewText,
            sticker: nil,
            reactionEmoji: reactionEmoji,
            reactedToPreview: reactedToPreview,
            timestampMs: timestampMs,
            isFromSelf: isFromSelf
        )
    }
}

extension GroupDetailsFfi {
    init(group: AppGroupRecordFfi, members: [GroupMemberDetailsFfi]) {
        self.init(
            group: group,
            members: members,
            mlsState: AppGroupMlsStateFfi(
                groupIdHex: group.groupIdHex,
                protocolProfile: group.protocolProfile,
                lifecycleState: group.disbanded ? .disbanded : .stable,
                epoch: 0,
                memberCount: UInt32(clamping: members.count),
                unrecoverable: group.unrecoverable,
                requiredAppComponents: [],
                disbandingEnabled: false,
                disbanding: group.disbanding,
                disbandingBlockers: [],
                disbandRequest: group.disbandRequest,
                encryptionStatus: .unavailable
            )
        )
    }
}

extension ChatListRowFfi {
    init(
        groupIdHex: String,
        pinned: Bool,
        pinnedPosition: UInt32?,
        archived: Bool,
        pendingConfirmation: Bool,
        title: String,
        groupName: String,
        avatarUrl: String?,
        avatar: ChatListAvatarFfi?,
        lastMessage: ChatListMessagePreviewFfi?,
        unreadCount: UInt64,
        hasUnread: Bool,
        manuallyMarkedUnread: Bool,
        unreadMentionCount: UInt64,
        unreadMention: Bool,
        firstUnreadMessageIdHex: String?,
        lastReadMessageIdHex: String?,
        lastReadTimelineAt: UInt64?,
        conversationCreatedAt: UInt64,
        activitySortAt: UInt64,
        updatedAt: UInt64,
        selfMembership: SelfMembershipFfi,
        conversationKind: ChatConversationKindFfi,
        muted: Bool,
        mutedUntilMs: Int64?,
        leaveRequestPending: Bool,
        leaveRequestedAtMs: UInt64?,
        leaveBlocked: Bool = false
    ) {
        self.init(
            groupIdHex: groupIdHex,
            pinned: pinned,
            pinnedPosition: pinnedPosition,
            archived: archived,
            pendingConfirmation: pendingConfirmation,
            lifecycleState: .stable,
            disbanding: false,
            disbandRequest: nil,
            title: title,
            groupName: groupName,
            avatarUrl: avatarUrl,
            avatar: avatar,
            lastMessage: lastMessage,
            unreadCount: unreadCount,
            hasUnread: hasUnread,
            manuallyMarkedUnread: manuallyMarkedUnread,
            unreadMentionCount: unreadMentionCount,
            unreadMention: unreadMention,
            firstUnreadMessageIdHex: firstUnreadMessageIdHex,
            lastReadMessageIdHex: lastReadMessageIdHex,
            lastReadTimelineAt: lastReadTimelineAt,
            conversationCreatedAt: conversationCreatedAt,
            activitySortAt: activitySortAt,
            updatedAt: updatedAt,
            selfMembership: selfMembership,
            conversationKind: conversationKind,
            muted: muted,
            mutedUntilMs: mutedUntilMs,
            leaveRequestPending: leaveRequestPending,
            leaveRequestedAtMs: leaveRequestedAtMs,
            leaveBlocked: leaveBlocked
        )
    }

    init(
        groupIdHex: String,
        archived: Bool,
        pendingConfirmation: Bool,
        title: String,
        groupName: String,
        avatarUrl: String?,
        avatar: ChatListAvatarFfi?,
        lastMessage: ChatListMessagePreviewFfi?,
        unreadCount: UInt64,
        hasUnread: Bool,
        unreadMentionCount: UInt64,
        unreadMention: Bool,
        firstUnreadMessageIdHex: String?,
        lastReadMessageIdHex: String?,
        lastReadTimelineAt: UInt64?,
        conversationCreatedAt: UInt64,
        activitySortAt: UInt64,
        updatedAt: UInt64,
        selfMembership: SelfMembershipFfi,
        lifecycleState: GroupLifecycleStateFfi = .stable,
        disbanding: Bool = false,
        disbandRequest: DisbandRequestFfi? = nil,
        leaveRequestPending: Bool = false,
        leaveRequestedAtMs: UInt64? = nil,
        leaveBlocked: Bool = false
    ) {
        self.init(
            groupIdHex: groupIdHex,
            pinned: false,
            pinnedPosition: nil,
            archived: archived,
            pendingConfirmation: pendingConfirmation,
            lifecycleState: lifecycleState,
            disbanding: disbanding,
            disbandRequest: disbandRequest,
            title: title,
            groupName: groupName,
            avatarUrl: avatarUrl,
            avatar: avatar,
            lastMessage: lastMessage,
            unreadCount: unreadCount,
            hasUnread: hasUnread,
            manuallyMarkedUnread: false,
            unreadMentionCount: unreadMentionCount,
            unreadMention: unreadMention,
            firstUnreadMessageIdHex: firstUnreadMessageIdHex,
            lastReadMessageIdHex: lastReadMessageIdHex,
            lastReadTimelineAt: lastReadTimelineAt,
            conversationCreatedAt: conversationCreatedAt,
            activitySortAt: activitySortAt,
            updatedAt: updatedAt,
            selfMembership: selfMembership,
            conversationKind: .unknown,
            muted: false,
            mutedUntilMs: nil,
            leaveRequestPending: leaveRequestPending,
            leaveRequestedAtMs: leaveRequestedAtMs,
            leaveBlocked: leaveBlocked
        )
    }

    init(
        groupIdHex: String,
        archived: Bool,
        pendingConfirmation: Bool,
        title: String,
        groupName: String,
        avatarUrl: String?,
        avatar: ChatListAvatarFfi?,
        lastMessage: ChatListMessagePreviewFfi?,
        unreadCount: UInt64,
        hasUnread: Bool,
        unreadMentionCount: UInt64,
        unreadMention: Bool,
        firstUnreadMessageIdHex: String?,
        lastReadMessageIdHex: String?,
        lastReadTimelineAt: UInt64?,
        updatedAt: UInt64,
        lifecycleState: GroupLifecycleStateFfi = .stable,
        disbanding: Bool = false,
        disbandRequest: DisbandRequestFfi? = nil,
        leaveRequestPending: Bool = false,
        leaveRequestedAtMs: UInt64? = nil,
        leaveBlocked: Bool = false
    ) {
        self.init(
            groupIdHex: groupIdHex,
            pinned: false,
            pinnedPosition: nil,
            archived: archived,
            pendingConfirmation: pendingConfirmation,
            lifecycleState: lifecycleState,
            disbanding: disbanding,
            disbandRequest: disbandRequest,
            title: title,
            groupName: groupName,
            avatarUrl: avatarUrl,
            avatar: avatar,
            lastMessage: lastMessage,
            unreadCount: unreadCount,
            hasUnread: hasUnread,
            manuallyMarkedUnread: false,
            unreadMentionCount: unreadMentionCount,
            unreadMention: unreadMention,
            firstUnreadMessageIdHex: firstUnreadMessageIdHex,
            lastReadMessageIdHex: lastReadMessageIdHex,
            lastReadTimelineAt: lastReadTimelineAt,
            conversationCreatedAt: updatedAt,
            activitySortAt: updatedAt,
            updatedAt: updatedAt,
            selfMembership: .member,
            conversationKind: .unknown,
            muted: false,
            mutedUntilMs: nil,
            leaveRequestPending: leaveRequestPending,
            leaveRequestedAtMs: leaveRequestedAtMs,
            leaveBlocked: leaveBlocked
        )
    }

    init(
        groupIdHex: String,
        archived: Bool,
        pendingConfirmation: Bool,
        title: String,
        groupName: String,
        avatarUrl: String?,
        avatar: ChatListAvatarFfi?,
        lastMessage: ChatListMessagePreviewFfi?,
        unreadCount: UInt64,
        hasUnread: Bool,
        unreadMentionCount: UInt64,
        unreadMention: Bool,
        firstUnreadMessageIdHex: String?,
        lastReadMessageIdHex: String?,
        lastReadTimelineAt: UInt64?,
        updatedAt: UInt64,
        selfMembership: SelfMembershipFfi,
        lifecycleState: GroupLifecycleStateFfi = .stable,
        disbanding: Bool = false,
        disbandRequest: DisbandRequestFfi? = nil,
        leaveRequestPending: Bool = false,
        leaveRequestedAtMs: UInt64? = nil,
        leaveBlocked: Bool = false
    ) {
        self.init(
            groupIdHex: groupIdHex,
            pinned: false,
            pinnedPosition: nil,
            archived: archived,
            pendingConfirmation: pendingConfirmation,
            lifecycleState: lifecycleState,
            disbanding: disbanding,
            disbandRequest: disbandRequest,
            title: title,
            groupName: groupName,
            avatarUrl: avatarUrl,
            avatar: avatar,
            lastMessage: lastMessage,
            unreadCount: unreadCount,
            hasUnread: hasUnread,
            manuallyMarkedUnread: false,
            unreadMentionCount: unreadMentionCount,
            unreadMention: unreadMention,
            firstUnreadMessageIdHex: firstUnreadMessageIdHex,
            lastReadMessageIdHex: lastReadMessageIdHex,
            lastReadTimelineAt: lastReadTimelineAt,
            conversationCreatedAt: updatedAt,
            activitySortAt: updatedAt,
            updatedAt: updatedAt,
            selfMembership: selfMembership,
            conversationKind: .unknown,
            muted: false,
            mutedUntilMs: nil,
            leaveRequestPending: leaveRequestPending,
            leaveRequestedAtMs: leaveRequestedAtMs,
            leaveBlocked: leaveBlocked
        )
    }
}

extension GroupManagementStateFfi {
    init(
        myAccountIdHex: String,
        isSelfAdmin: Bool,
        isLastAdmin: Bool,
        canInvite: Bool,
        canLeave: Bool,
        requiresSelfDemoteBeforeLeave: Bool,
        leaveRequestPending: Bool = false,
        leaveRequestedAtMs: UInt64? = nil,
        leaveBlocked: Bool = false,
        canCancelLeave: Bool = false,
        memberActions: [GroupMemberActionStateFfi]
    ) {
        self.init(
            myAccountIdHex: myAccountIdHex,
            isSelfAdmin: isSelfAdmin,
            isLastAdmin: isLastAdmin,
            canInvite: canInvite,
            canLeave: canLeave,
            requiresSelfDemoteBeforeLeave: requiresSelfDemoteBeforeLeave,
            leaveRequestPending: leaveRequestPending,
            leaveRequestedAtMs: leaveRequestedAtMs,
            leaveBlocked: leaveBlocked,
            canCancelLeave: canCancelLeave,
            lifecycleState: .stable,
            disbandingEnabled: false,
            disbanding: false,
            canEnableDisbanding: false,
            canDisband: false,
            disbandingBlockers: [],
            disbandRequest: nil,
            memberActions: memberActions
        )
    }
}

extension AccountSummaryFfi {
    init(
        label: String,
        accountIdHex: String,
        localSigning: Bool,
        signedOut: Bool,
        running: Bool
    ) {
        self.init(
            label: label,
            accountIdHex: accountIdHex,
            localSigning: localSigning,
            externalSigning: false,
            signedOut: signedOut,
            running: running,
            unlinked: false
        )
    }
}

extension SendSummaryFfi {
    init(published: UInt32, messageIds: [String]) {
        self.init(
            published: published,
            messageIds: messageIds,
            acceptDisposition: .published,
            maintenanceDisposition: .ready
        )
    }
}

extension AppMessageRecordFfi {
    init(
        messageIdHex: String,
        direction: String,
        groupIdHex: String,
        sender: String,
        plaintext: String,
        contentTokens: MarkdownDocumentFfi,
        kind: UInt64,
        tags: [MessageTagFfi],
        recordedAt: UInt64,
        receivedAt: UInt64
    ) {
        self.init(
            messageIdHex: messageIdHex,
            direction: direction,
            groupIdHex: groupIdHex,
            sender: sender,
            plaintext: plaintext,
            contentTokens: contentTokens,
            kind: kind,
            tags: tags,
            sticker: nil,
            sourceEpoch: nil,
            retentionSeconds: nil,
            retentionExpiresAt: nil,
            recordedAt: recordedAt,
            receivedAt: receivedAt,
            invalidated: false
        )
    }

    init(
        messageIdHex: String,
        direction: String,
        groupIdHex: String,
        sender: String,
        plaintext: String,
        kind: UInt64,
        tags: [MessageTagFfi],
        recordedAt: UInt64,
        receivedAt: UInt64
    ) {
        self.init(
            messageIdHex: messageIdHex,
            direction: direction,
            groupIdHex: groupIdHex,
            sender: sender,
            plaintext: plaintext,
            contentTokens: .emptyDocument,
            kind: kind,
            tags: tags,
            sticker: nil,
            sourceEpoch: nil,
            retentionSeconds: nil,
            retentionExpiresAt: nil,
            recordedAt: recordedAt,
            receivedAt: receivedAt,
            invalidated: false
        )
    }
}

extension ReceivedMessageFfi {
    init(
        messageIdHex: String,
        groupIdHex: String,
        sender: String,
        senderDisplayName: String?,
        plaintext: String,
        contentTokens: MarkdownDocumentFfi,
        kind: UInt64,
        tags: [MessageTagFfi],
        recordedAt: UInt64
    ) {
        self.init(
            messageIdHex: messageIdHex,
            groupIdHex: groupIdHex,
            sender: sender,
            senderDisplayName: senderDisplayName,
            plaintext: plaintext,
            contentTokens: contentTokens,
            kind: kind,
            tags: tags,
            sticker: nil,
            sourceEpoch: 0,
            retentionSeconds: nil,
            retentionExpiresAt: nil,
            recordedAt: recordedAt,
            receivedAt: 0
        )
    }

    init(
        messageIdHex: String,
        groupIdHex: String,
        sender: String,
        senderDisplayName: String?,
        plaintext: String,
        kind: UInt64,
        tags: [MessageTagFfi],
        recordedAt: UInt64
    ) {
        self.init(
            messageIdHex: messageIdHex,
            groupIdHex: groupIdHex,
            sender: sender,
            senderDisplayName: senderDisplayName,
            plaintext: plaintext,
            contentTokens: .emptyDocument,
            kind: kind,
            tags: tags,
            sticker: nil,
            sourceEpoch: 0,
            retentionSeconds: nil,
            retentionExpiresAt: nil,
            recordedAt: recordedAt,
            receivedAt: 0
        )
    }
}

extension ChatListMessagePreviewFfi {
    init(
        groupSystem: GroupSystemEventFfi? = nil,
        messageIdHex: String,
        sender: String,
        senderDisplayName: String?,
        plaintext: String,
        contentTokens: MarkdownDocumentFfi,
        kind: UInt64,
        timelineAt: UInt64,
        deleted: Bool,
        deletionSource: DeletionSourceFfi = .unknown
    ) {
        self.init(
            groupSystem: groupSystem,
            messageIdHex: messageIdHex,
            sender: sender,
            senderDisplayName: senderDisplayName,
            plaintext: plaintext,
            contentTokens: contentTokens,
            kind: kind,
            sticker: nil,
            timelineAt: timelineAt,
            retentionSeconds: nil,
            retentionExpiresAt: nil,
            deleted: deleted,
            deletionSource: deletionSource,
            attachmentKind: nil,
            attachmentCount: 0,
            deliveryState: .notApplicable
        )
    }

    init(
        groupSystem: GroupSystemEventFfi? = nil,
        messageIdHex: String,
        sender: String,
        senderDisplayName: String?,
        plaintext: String,
        kind: UInt64,
        timelineAt: UInt64,
        deleted: Bool,
        deletionSource: DeletionSourceFfi = .unknown
    ) {
        self.init(
            groupSystem: groupSystem,
            messageIdHex: messageIdHex,
            sender: sender,
            senderDisplayName: senderDisplayName,
            plaintext: plaintext,
            contentTokens: .emptyDocument,
            kind: kind,
            sticker: nil,
            timelineAt: timelineAt,
            retentionSeconds: nil,
            retentionExpiresAt: nil,
            deleted: deleted,
            deletionSource: deletionSource,
            attachmentKind: nil,
            attachmentCount: 0,
            deliveryState: .notApplicable
        )
    }
}

extension TimelineMessageRecordFfi {
    init(
        messageIdHex: String,
        sourceMessageIdHex: String?,
        direction: String,
        groupIdHex: String,
        sender: String,
        plaintext: String,
        contentTokens: MarkdownDocumentFfi,
        kind: UInt64,
        tags: [MessageTagFfi],
        timelineAt: UInt64,
        receivedAt: UInt64,
        replyToMessageIdHex: String?,
        replyPreview: TimelineReplyPreviewFfi?,
        mediaJson: String?,
        media: [MediaAttachmentReferenceFfi],
        thread: TimelineThreadRefFfi? = nil,
        groupSystem: GroupSystemEventFfi?,
        agentItem: AgentItemFfi? = nil,
        agentItemFirstEventMissing: Bool = false,
        poll: PollProjectionFfi? = nil,
        reactions: TimelineReactionSummaryFfi,
        edit: TimelineEditSummaryFfi? = nil,
        hasReports: Bool = false,
        deleted: Bool,
        deletionSource: DeletionSourceFfi = .unknown,
        deletedByMessageIdHex: String?,
        invalidationStatus: String?
    ) {
        self.init(
            clientToken: nil,
            hasReports: hasReports,
            poll: poll,
            messageIdHex: messageIdHex,
            sourceMessageIdHex: sourceMessageIdHex,
            sourceEpoch: nil,
            retentionSeconds: nil,
            retentionExpiresAt: nil,
            direction: direction,
            groupIdHex: groupIdHex,
            sender: sender,
            plaintext: plaintext,
            contentTokens: contentTokens,
            kind: kind,
            tags: tags,
            sticker: nil,
            timelineAt: timelineAt,
            receivedAt: receivedAt,
            replyToMessageIdHex: replyToMessageIdHex,
            replyPreview: replyPreview,
            thread: thread,
            mediaJson: mediaJson,
            media: media.enumerated().map { .accepted(attachmentIndex: UInt32(clamping: $0.offset), reference: $0.element) },
            groupSystem: groupSystem,
            agentItem: agentItem,
            agentItemFirstEventMissing: agentItemFirstEventMissing,
            reactions: reactions,
            edit: edit,
            deleted: deleted,
            deletionSource: deletionSource,
            deletedByMessageIdHex: deletedByMessageIdHex,
            invalidationStatus: invalidationStatus,
            recipientConfirmed: false,
            importedFrom: nil,
            historyImportProvenance: nil
        )
    }

    init(
        messageIdHex: String,
        sourceMessageIdHex: String?,
        direction: String,
        groupIdHex: String,
        sender: String,
        plaintext: String,
        kind: UInt64,
        tags: [MessageTagFfi],
        timelineAt: UInt64,
        receivedAt: UInt64,
        replyToMessageIdHex: String?,
        replyPreview: TimelineReplyPreviewFfi?,
        mediaJson: String?,
        media: [MediaAttachmentReferenceFfi] = [],
        thread: TimelineThreadRefFfi? = nil,
        groupSystem: GroupSystemEventFfi? = nil,
        agentItem: AgentItemFfi? = nil,
        agentItemFirstEventMissing: Bool = false,
        poll: PollProjectionFfi? = nil,
        reactions: TimelineReactionSummaryFfi,
        edit: TimelineEditSummaryFfi? = nil,
        hasReports: Bool = false,
        deleted: Bool,
        deletionSource: DeletionSourceFfi = .unknown,
        deletedByMessageIdHex: String?,
        invalidationStatus: String?
    ) {
        self.init(
            clientToken: nil,
            hasReports: hasReports,
            poll: poll,
            messageIdHex: messageIdHex,
            sourceMessageIdHex: sourceMessageIdHex,
            sourceEpoch: nil,
            retentionSeconds: nil,
            retentionExpiresAt: nil,
            direction: direction,
            groupIdHex: groupIdHex,
            sender: sender,
            plaintext: plaintext,
            contentTokens: .emptyDocument,
            kind: kind,
            tags: tags,
            sticker: nil,
            timelineAt: timelineAt,
            receivedAt: receivedAt,
            replyToMessageIdHex: replyToMessageIdHex,
            replyPreview: replyPreview,
            thread: thread,
            mediaJson: mediaJson,
            media: media.enumerated().map { .accepted(attachmentIndex: UInt32(clamping: $0.offset), reference: $0.element) },
            groupSystem: groupSystem,
            agentItem: agentItem,
            agentItemFirstEventMissing: agentItemFirstEventMissing,
            reactions: reactions,
            edit: edit,
            deleted: deleted,
            deletionSource: deletionSource,
            deletedByMessageIdHex: deletedByMessageIdHex,
            invalidationStatus: invalidationStatus,
            recipientConfirmed: false,
            importedFrom: nil,
            historyImportProvenance: nil
        )
    }
}

extension TimelineReplyPreviewFfi {
    init(
        messageIdHex: String,
        sender: String,
        plaintext: String,
        kind: UInt64,
        mediaJson: String?,
        media: [MediaAttachmentReferenceFfi] = [],
        replyToMessageIdHex: String? = nil,
        thread: TimelineThreadRefFfi? = nil,
        retentionSeconds: UInt64? = nil,
        retentionExpiresAt: UInt64? = nil,
        deleted: Bool,
        deletionSource: DeletionSourceFfi = .unknown
    ) {
        self.init(
            messageIdHex: messageIdHex,
            replyToMessageIdHex: replyToMessageIdHex,
            sender: sender,
            plaintext: plaintext,
            contentTokens: .emptyDocument,
            kind: kind,
            sticker: nil,
            mediaJson: mediaJson,
            media: media.enumerated().map { .accepted(attachmentIndex: UInt32(clamping: $0.offset), reference: $0.element) },
            deleted: deleted,
            deletionSource: deletionSource,
            invalidationStatus: nil,
            thread: thread,
            retentionSeconds: retentionSeconds,
            retentionExpiresAt: retentionExpiresAt
        )
    }
}
