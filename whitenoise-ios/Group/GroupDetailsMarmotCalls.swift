import Foundation
import MarmotKit

/// The Marmot calls `GroupDetailsViewModel` makes. Most take the runtime client
/// their call site resolved; the ones that take `AppState` resolve it themselves,
/// right before the call, as their call sites did.
nonisolated struct GroupDetailsMarmotCalls: Sendable {
    var inviteMembers: @MainActor (
        AppState, _ accountRef: String, _ groupIdHex: String, _ memberRefs: [String], _ initialAdminRefs: [String]
    ) async throws -> GroupInviteResultFfi
    var updateGroupProfile: @MainActor (
        MarmotClient, _ accountRef: String, _ groupIdHex: String, _ name: String, _ description: String
    ) async throws -> SendSummaryFfi
    var updateGroupAvatarUrl: @MainActor (
        MarmotClient, _ accountRef: String, _ groupIdHex: String, _ url: String?
    ) async throws -> SendSummaryFfi
    var updateGroupImage: @MainActor (
        MarmotClient, _ accountRef: String, _ groupIdHex: String, _ plaintext: Data, _ mediaType: String
    ) async throws -> SendSummaryFfi
    var clearGroupImage: @MainActor (
        MarmotClient, _ accountRef: String, _ groupIdHex: String
    ) async throws -> SendSummaryFfi
    var updateMessageRetention: @MainActor (
        AppState, _ accountRef: String, _ groupIdHex: String, _ disappearingMessageSecs: UInt64
    ) async throws -> SendSummaryFfi
    /// The first page of shared media, history version, and optional link count.
    var sharedMedia: @MainActor (
        MarmotClient, _ accountRef: String, _ groupIdHex: String
    ) async throws -> GroupSharedMediaPreview
    var setGroupArchived: @MainActor (
        AppState, _ accountRef: String, _ groupIdHex: String, _ archived: Bool
    ) async throws -> AppGroupRecordFfi
    var leaveGroup: @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> SendSummaryFfi
    var enableGroupDisbanding: @MainActor (
        MarmotClient, _ accountRef: String, _ groupIdHex: String
    ) async throws -> GroupMutationResultFfi
    var disbandGroup: @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> DisbandRequestFfi
    var acknowledgeDisbandFailure: @MainActor (AppState, _ accountRef: String, _ groupIdHex: String) async throws -> Bool
    var forgetGroupLocal: @MainActor (MarmotClient, _ accountRef: String, _ groupIdHex: String) async throws -> Bool
    /// Clears every decrypted media file after a local group reset; false if some remain.
    var clearResetMedia: @MainActor () async -> Bool
    var groupManagementState: @MainActor (AppState, _ accountRef: String, _ groupIdHex: String) async throws -> GroupManagementStateFfi
    var deleteGroupLocal: @MainActor (
        AppState,
        _ accountRef: String,
        _ groupIdHex: String,
        _ onDeleted: @escaping @MainActor () -> Void
    ) async throws -> Bool
    var cancelLeave: @MainActor (
        MarmotClient, _ accountRef: String, _ groupIdHex: String
    ) async throws -> Void

    static let marmot = GroupDetailsMarmotCalls(
        inviteMembers: { appState, accountRef, groupIdHex, memberRefs, initialAdminRefs in
            try await appState.currentMarmotClient().inviteMembersDetailed(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                memberRefs: memberRefs,
                initialAdminRefs: initialAdminRefs
            )
        },
        updateGroupProfile: { client, accountRef, groupIdHex, name, description in
            try await client.updateGroupProfile(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                name: name,
                description: description
            )
        },
        updateGroupAvatarUrl: { client, accountRef, groupIdHex, url in
            try await client.updateGroupAvatarUrl(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                url: url,
                dim: nil,
                thumbhash: nil
            )
        },
        updateGroupImage: { client, accountRef, groupIdHex, plaintext, mediaType in
            try await client.updateGroupImage(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                plaintext: plaintext,
                mediaType: mediaType
            )
        },
        clearGroupImage: { client, accountRef, groupIdHex in
            try await client.clearGroupImage(accountRef: accountRef, groupIdHex: groupIdHex)
        },
        updateMessageRetention: { appState, accountRef, groupIdHex, disappearingMessageSecs in
            try await appState.currentMarmotClient().updateMessageRetention(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                disappearingMessageSecs: disappearingMessageSecs
            )
        },
        sharedMedia: { client, accountRef, groupIdHex in
            let page = try await client.attachmentPreview(accountRef: accountRef, groupID: groupIdHex)
            let items = GroupSharedMediaPresentation.items(entries: page.entries)
            let authoritativeLinkCount: Int?
            if GroupSharedMediaPresentation.needsLinkScan(
                items: items,
                hasMoreAttachments: page.hasMore
            ) {
                authoritativeLinkCount = try await Self.scanAuthoritativeLinkCount(
                    client: client,
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    stopAfterFirstLink: !items.isEmpty
                )
            } else {
                authoritativeLinkCount = nil
            }
            return GroupSharedMediaPreview(
                items: items,
                version: page.version,
                hasMoreAttachments: page.hasMore,
                authoritativeLinkCount: authoritativeLinkCount
            )
        },
        setGroupArchived: { appState, accountRef, groupIdHex, archived in
            try await appState.currentMarmotClient().setGroupArchived(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                archived: archived
            )
        },
        leaveGroup: { client, accountRef, groupIdHex in
            try await client.leaveGroup(accountRef: accountRef, groupIdHex: groupIdHex)
        },
        enableGroupDisbanding: { client, accountRef, groupIdHex in
            try await client.enableGroupDisbanding(accountRef: accountRef, groupIdHex: groupIdHex)
        },
        disbandGroup: { client, accountRef, groupIdHex in
            try await client.disbandGroup(accountRef: accountRef, groupIdHex: groupIdHex)
        },
        acknowledgeDisbandFailure: { appState, accountRef, groupIdHex in
            try await appState.currentMarmotClient().acknowledgeDisbandFailure(
                accountRef: accountRef,
                groupIdHex: groupIdHex
            )
        },
        forgetGroupLocal: { client, accountRef, groupIdHex in
            try await client.forgetGroupLocal(accountRef: accountRef, groupIdHex: groupIdHex)
        },
        clearResetMedia: {
            await MessageMediaCache.purgeAllDecryptedMedia()
        },
        groupManagementState: { appState, accountRef, groupIdHex in
            try await appState.currentMarmotClient().groupManagementState(
                accountRef: accountRef,
                groupIdHex: groupIdHex
            )
        },
        deleteGroupLocal: { appState, accountRef, groupIdHex, onDeleted in
            try await appState.currentMarmotClient().deleteGroupLocal(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                onDeleted: onDeleted
            )
        },
        cancelLeave: { client, accountRef, groupIdHex in
            try await client.cancelLeave(accountRef: accountRef, groupIdHex: groupIdHex)
        }
    )

    private static func scanAuthoritativeLinkCount(
        client: MarmotClient,
        accountRef: String,
        groupIdHex: String,
        stopAfterFirstLink: Bool
    ) async throws -> Int? {
        do {
            guard let scan = try await client.scanSharedMediaLinks(
                accountRef: accountRef,
                groupIdHex: groupIdHex,
                stopAfterFirstLink: stopAfterFirstLink
            ), !scan.isTruncated else { return nil }
            return scan.links.count
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }
}
