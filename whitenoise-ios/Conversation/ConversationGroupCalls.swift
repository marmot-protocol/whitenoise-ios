import Foundation
import MarmotKit

/// The Marmot calls a conversation makes about its group: accepting an
/// invitation, reading the group's current conversation snapshot, and
/// checking or enabling account-devices activation.
nonisolated struct ConversationGroupCalls: Sendable {
    var acceptInvite: @MainActor (
        AppState, _ accountRef: String, _ groupIdHex: String
    ) async throws -> AppGroupRecordFfi
    var conversationSnapshot: @MainActor (
        AppState, _ accountRef: String, _ groupIdHex: String
    ) async throws -> GroupConversationSnapshotFfi
    var accountDevicesActivation: @MainActor (
        MarmotClient, _ accountRef: String, _ groupIdHex: String
    ) async throws -> AccountDevicesReadinessFfi = { client, accountRef, groupIdHex in
        try await client.marmot.accountDevicesActivation(accountRef: accountRef, groupIdHex: groupIdHex)
    }
    var groupPendingCommit: @MainActor (
        MarmotClient, _ accountRef: String, _ groupIdHex: String
    ) async throws -> GroupPendingCommitFfi? = { client, accountRef, groupIdHex in
        try await client.marmot.groupPendingCommit(accountRef: accountRef, groupIdHex: groupIdHex)
    }
    var enableAccountDevices: @MainActor (
        MarmotClient, _ accountRef: String, _ groupIdHex: String
    ) async throws -> GroupMutationResultFfi = { client, accountRef, groupIdHex in
        try await client.marmot.enableAccountDevices(accountRef: accountRef, groupIdHex: groupIdHex)
    }

    static let live = ConversationGroupCalls(
        acceptInvite: { appState, accountRef, groupIdHex in
            try await appState.currentMarmotClient().acceptGroupInvite(
                accountRef: accountRef,
                groupIdHex: groupIdHex
            )
        },
        conversationSnapshot: { appState, accountRef, groupIdHex in
            try await appState.currentMarmotClient().groupConversationSnapshot(
                accountRef: accountRef,
                groupIdHex: groupIdHex
            )
        }
    )
}
