import Foundation
import MarmotKit

/// Sends messages and media of one chat on to others.
@MainActor
struct ConversationForwarding {
    weak var appState: AppState?
    /// The chat they're forwarded from. It's never a destination.
    let groupIdHex: () -> String

    func destinations(
        chats: (AppState, _ accountRef: String) async throws -> [PresentedChatRowFfi] = { appState, accountRef in
            try await appState.currentMarmotClient().presentedChatList(accountRef: accountRef, includeArchived: true).rows
        }
    ) async throws -> [MessageForwardDestination] {
        guard let appState, let accountRef = appState.activeAccountRef else { return [] }
        let generation = appState.runtimeGeneration
        let rows = try await chats(appState, accountRef)
        // The names and pictures below are looked up for the active profile.
        guard appState.activeAccountRef == accountRef, appState.runtimeGeneration == generation else {
            throw CancellationError()
        }
        return MessageForwardDestinationPresentation.destinations(
            from: rows,
            excludingGroupIdHex: groupIdHex(),
            nickname: { appState.contactNickname(forAccountIdHex: $0) }
        )
    }

    /// Sends exact plaintext to each selected group as fresh, unattributed
    /// messages, in timeline order. Messages and destinations are processed
    /// sequentially so their ordering stays stable and one destination's
    /// failure cannot cancel successful destinations.
    /// Rows with no forwardable plaintext, such as an uncaptioned image, are
    /// skipped rather than failing the batch — that is what lets the selection
    /// bar enable Forward for a mixed selection.
    func forward(
        _ messages: [AppMessageRecordFfi],
        to groupIds: Set<String>
    ) async -> MessageForwardResult {
        let destinations = groupIds.filter { !$0.isEmpty && $0 != groupIdHex() }
        let texts = messages.prefix(MessageSelectionPolicy.maximumForwardCount).compactMap {
            MessageForwardingPolicy.forwardableText(for: $0)
        }
        guard !texts.isEmpty,
              !destinations.isEmpty,
              let appState,
              let accountRef = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient()
        else {
            return MessageForwardResult(successfulGroupIds: [], failedGroupIds: Set(destinations))
        }

        var successful = Set<String>()
        var failed = Set<String>()
        for destination in destinations {
            do {
                for text in texts {
                    _ = try await client.sendText(
                        accountRef: accountRef,
                        groupIdHex: destination,
                        text: text
                    )
                }
                successful.insert(destination)
            } catch {
                failed.insert(destination)
            }
        }
        if failed.isEmpty {
            Haptics.tap()
        } else {
            Haptics.error()
        }
        return MessageForwardResult(successfulGroupIds: successful, failedGroupIds: failed)
    }

    /// Re-encrypts the selected plaintext media independently for every
    /// destination. Ciphertext references are group-bound and must never be
    /// copied directly between conversations.
    func forward(
        _ media: MessageMediaAttachment,
        data: Data,
        to groupIds: Set<String>
    ) async -> MessageForwardResult {
        let destinations = groupIds.filter { !$0.isEmpty && $0 != groupIdHex() }
        guard !destinations.isEmpty,
              let appState,
              let accountRef = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient()
        else {
            return MessageForwardResult(successfulGroupIds: [], failedGroupIds: Set(destinations))
        }

        let prepared: MediaDraftAttachment
        do {
            prepared = try await MediaDraftProcessor.preparedAttachment(
                from: data,
                fileName: media.fileName,
                typeIdentifier: nil
            )
        } catch {
            return MessageForwardResult(successfulGroupIds: [], failedGroupIds: Set(destinations))
        }

        var successful = Set<String>()
        var failed = Set<String>()
        let route = MediaUploadRoute.route(for: [prepared])
        for destination in destinations {
            do {
                switch route {
                case .bytes:
                    _ = try await client.uploadMedia(
                        accountRef: accountRef,
                        groupIdHex: destination,
                        request: MediaUploadRequestFfi(
                            attachments: [prepared.uploadRequest],
                            caption: nil,
                            send: true,
                            blossomServer: nil
                        )
                    )
                case .files:
                    // One control per destination: each is its own MDK operation.
                    let control = MediaFileTransferControlFfi()
                    _ = try await MediaFileUploadRunner.run(
                        [prepared],
                        control: control,
                        limit: maxFileMediaCiphertextBytes()
                    ) { sources in
                        try await client.uploadMediaFiles(
                            accountRef: accountRef,
                            groupIdHex: destination,
                            request: MediaFileUploadRequestFfi(
                                attachments: sources,
                                caption: nil,
                                send: true,
                                blossomServer: nil
                            ),
                            control: control
                        )
                    }
                }
                successful.insert(destination)
            } catch {
                failed.insert(destination)
            }
        }
        if failed.isEmpty {
            Haptics.tap()
        } else {
            Haptics.error()
        }
        return MessageForwardResult(successfulGroupIds: successful, failedGroupIds: failed)
    }
}
