import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

struct TimelineWindowEvictionTests {
    @MainActor
    @Test func completeConversationReplacementRemovesFilteredAndEvictedRows() throws {
        let viewModel = ConversationViewModel(appState: AppState.test(), group: testGroup())
        let hidden = timelineRecord(
            messageIdHex: hexId(1),
            sourceMessageIdHex: .absent,
            groupIdHex: testGroupId,
            sender: hex("aa"),
            plaintext: "message 1",
            timelineAt: 1
        )
        let retained = timelineRecord(
            messageIdHex: hexId(2),
            sourceMessageIdHex: .absent,
            groupIdHex: testGroupId,
            sender: hex("aa"),
            plaintext: "message 2",
            timelineAt: 2
        )
        viewModel.timelineStore.applyConversationWindowPage(TimelinePageFfi(messages: [hidden, retained], hasMoreBefore: true, hasMoreAfter: true))
        viewModel.timelineStore.applyConversationWindowPage(TimelinePageFfi(messages: [retained], hasMoreBefore: true, hasMoreAfter: true))
        #expect(timelineMessageIds(in: viewModel) == [retained.messageIdHex])
        viewModel.timelineStore.applyConversationWindowPage(TimelinePageFfi(messages: [], hasMoreBefore: true, hasMoreAfter: true))
        #expect(timelineMessageIds(in: viewModel).isEmpty)
    }

    @MainActor
    @Test func visibleRowFrameLookupTouchesOnlyRequestedRecords() throws {
        let viewModel = ConversationViewModel(
            appState: AppState.test(),
            group: testGroup()
        )
        let first = timelineRecord(
            messageIdHex: hexId(11),
            sourceMessageIdHex: .absent,
            groupIdHex: testGroupId,
            sender: hex("aa"),
            plaintext: "message 1",
            timelineAt: 1
        )
        let second = timelineRecord(
            messageIdHex: hexId(12),
            sourceMessageIdHex: .absent,
            groupIdHex: testGroupId,
            sender: hex("aa"),
            plaintext: "message 2",
            timelineAt: 2
        )
        viewModel.show(TimelinePageFfi(messages: [first, second], hasMoreBefore: false, hasMoreAfter: false))
        let firstItem = try #require(viewModel.timeline.first { item in
            guard case .message(let record, _) = item.kind else { return false }
            return record.messageIdHex == first.messageIdHex
        })

        let records = viewModel.records(forRowFrameKeys: [firstItem.rowFrameKey, "missing-row"])

        #expect(records.map(\.messageIdHex) == [first.messageIdHex])
    }
}

private let testGroupId = String(repeating: "b", count: 64)

@MainActor
private func timelineMessageIds(in viewModel: ConversationViewModel) -> [String] {
    viewModel.timeline.compactMap { item in
        if case .message(let record, _) = item.kind {
            return record.messageIdHex
        }
        return nil
    }
}

private func testGroup() -> AppGroupRecordFfi {
    AppGroupRecordFfi(
        groupIdHex: testGroupId,
        endpoint: "",
        name: "Test Group",
        description: "",
        admins: [],
        relays: [],
        nostrGroupIdHex: "",
        avatarUrl: nil,
        avatarDim: nil,
        avatarThumbhash: nil,
        encryptedMedia: AppGroupEncryptedMediaComponentFfi(
            componentId: 0x8008,
            component: "marmot.group.encrypted-media.v1",
            required: true,
            mediaFormat: EncryptedMediaVersionFfi.v1.wireValue,
            allowedLocatorKinds: ["blossom-v1"],
            defaultBlobEndpoints: [
                AppBlobEndpointFfi(locatorKind: "blossom-v1", baseUrl: "https://blossom.primal.net")
            ]
        ),
        archived: false,
        pendingConfirmation: false,
        welcomerAccountIdHex: nil,
        viaWelcomeMessageIdHex: nil
    )
}

private func hexId(_ n: Int) -> String {
    String(format: "%064x", n)
}
