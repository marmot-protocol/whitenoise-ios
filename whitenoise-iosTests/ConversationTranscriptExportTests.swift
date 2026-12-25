import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

struct ConversationTranscriptExportTests {
    @Test func documentEncodesInnerEventFields() throws {
        let groupId = String(repeating: "aa", count: 32)
        let firstId = String(repeating: "11", count: 32)
        let secondId = String(repeating: "22", count: 32)
        let records = [
            timelineRecord(
                messageIdHex: firstId,
                sourceMessageIdHex: .absent,
                sender: hex("99"),
                plaintext: "",
                kind: MessageSemantics.kindAgentActivity,
                tags: [
                    MessageTagFfi(values: ["status", "thinking"]),
                ],
                timelineAt: 1
            ),
            timelineRecord(
                messageIdHex: secondId,
                sourceMessageIdHex: .absent,
                sender: hex("99"),
                plaintext: "final answer",
                kind: MessageSemantics.kindChat,
                tags: [
                    MessageTagFfi(values: ["client", "agent"]),
                ],
                timelineAt: 2
            ),
        ]

        let document = ConversationTranscriptExport.makeDocument(
            group: testExportGroup(name: "Hermes 2", groupIdHex: groupId),
            messages: records,
            exportedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        #expect(document.eventCount == 2)
        #expect(document.events[0].messageIdHex == firstId)
        #expect(document.events[0].kind == MessageSemantics.kindAgentActivity)
        #expect(document.events[1].messageIdHex == secondId)
        #expect(document.events[1].kind == MessageSemantics.kindChat)
        #expect(document.events[1].content == "final answer")
        #expect(document.events[1].tags.first == ["client", "agent"])

        let data = try ConversationTranscriptExport.encodeJSON(document)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["group_name"] as? String == "Hermes 2")
        #expect((json["events"] as? [[String: Any]])?.count == 2)
    }

    @Test func documentSanitizesGroupNameBeforeExporting() throws {
        let groupId = String(repeating: "ab", count: 32)
        let document = ConversationTranscriptExport.makeDocument(
            group: testExportGroup(
                name: "\u{202E}  Secret\n\tRoom \u{200B}",
                groupIdHex: groupId
            ),
            messages: []
        )

        #expect(document.groupName == "Secret Room")

        let data = try ConversationTranscriptExport.encodeJSON(document)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["group_name"] as? String == "Secret Room")
    }

    @Test func documentFallsBackToShortGroupIdWhenGroupNameSanitizesEmpty() {
        let groupId = String(repeating: "ab", count: 32)
        let document = ConversationTranscriptExport.makeDocument(
            group: testExportGroup(name: "\u{202E}\u{200B}\n\t", groupIdHex: groupId),
            messages: []
        )

        #expect(document.groupName == IdentityFormatter.short(groupId))
    }

    @Test func aLongChatIsReadOncePerPageAndEachMessageAppearsOnce() throws {
        // The timestamps run backwards, as they can between epochs. MDK's order
        // is the one on screen.
        let history = (0..<1_000).map { index in
            timelineRecord(messageIdHex: String(format: "%064x", index), timelineAt: UInt64(2_000 - index))
        }
        let reader = FakeTranscriptTimelineReader(history: history)

        let messages = try ConversationTranscriptExport.fetchAllMessages(
            timelineReader: reader,
            accountRef: "account-1",
            groupIdHex: hex("aa")
        )

        #expect(messages.map(\.messageIdHex) == history.map(\.messageIdHex))
        #expect(reader.queries.count == 5)
        #expect(reader.queries.allSatisfy { $0.groupIdHex == hex("aa") })
        let document = ConversationTranscriptExport.makeDocument(group: testExportGroup(name: "Long"), messages: messages)
        #expect(document.events.map(\.messageIdHex) == history.map(\.messageIdHex))
    }

    @Test func fetchAllMessagesStopsBeforeAppendingRepeatedPageWhenCursorStalls() throws {
        let newestId = String(repeating: "44", count: 32)
        let oldestId = String(repeating: "22", count: 32)
        let groupId = String(repeating: "aa", count: 32)
        let page = TimelinePageFfi(
            messages: [
                timelineRecord(
                    messageIdHex: oldestId,
                    sourceMessageIdHex: .absent,
                    sender: hex("99"),
                    timelineAt: 2
                ),
                timelineRecord(
                    messageIdHex: newestId,
                    sourceMessageIdHex: .absent,
                    sender: hex("99"),
                    timelineAt: 4
                ),
            ],
            hasMoreBefore: true,
            hasMoreAfter: false
        )
        let reader = RepeatingTranscriptTimelineReader(page: page, maximumReads: 2)

        let messages = try ConversationTranscriptExport.fetchAllMessages(
            timelineReader: reader,
            accountRef: "account-1",
            groupIdHex: groupId
        )

        // The stalled second page is dropped, not appended twice.
        #expect(messages.map(\.messageIdHex) == [oldestId, newestId])
        #expect(reader.queries.count == 2)
        #expect(reader.queries[0].before == nil)
        #expect(reader.queries[0].beforeMessageId == nil)
        #expect(reader.queries[1].before == 2)
        #expect(reader.queries[1].beforeMessageId == oldestId)
    }

    @Test func temporaryFileWriteUsesCompleteFileProtection() throws {
        let data = Data("private transcript".utf8)
        let url = try ConversationTranscriptExport.writeTemporaryFile(
            data: data,
            groupIdHex: String(repeating: "ab", count: 32),
            exportedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(try Data(contentsOf: url) == data)
    }

    @MainActor
    @Test func groupDetailsViewModelDeletesPendingTranscriptExportOnDeinit() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptDeinit-\(UUID().uuidString).json")
        try Data("private transcript".utf8).write(to: url, options: [.atomic, .completeFileProtection])

        var model: GroupDetailsViewModel? = GroupDetailsViewModel()
        model?.transcriptExportURL = url
        model = nil

        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}

private func testExportGroup(
    name: String,
    groupIdHex: String = String(repeating: "aa", count: 32)
) -> AppGroupRecordFfi {
    AppGroupRecordFfi(
        groupIdHex: groupIdHex,
        endpoint: "",
        name: name,
        description: "",
        admins: [],
        relays: [],
        nostrGroupIdHex: String(repeating: "bb", count: 32),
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

/// Pages through `history` by MDK's rules: a page holds the newest rows before
/// the cursor, oldest first.
private final class FakeTranscriptTimelineReader: ConversationTranscriptTimelineReading {
    private let history: [TimelineMessageRecordFfi]
    private(set) var queries: [TimelineMessageQueryFfi] = []

    init(history: [TimelineMessageRecordFfi]) {
        self.history = history
    }

    func timelineMessages(accountRef: String, query: TimelineMessageQueryFfi) throws -> TimelinePageFfi {
        queries.append(query)
        let end = history.firstIndex { $0.messageIdHex == query.beforeMessageId } ?? history.endIndex
        let start = max(0, end - Int(query.limit ?? 50))
        return TimelinePageFfi(messages: Array(history[start..<end]), hasMoreBefore: start > 0, hasMoreAfter: end < history.endIndex)
    }
}

private enum RepeatingTranscriptTimelineReaderError: Error {
    case exceededMaximumReads
}

private final class RepeatingTranscriptTimelineReader: ConversationTranscriptTimelineReading {
    private let page: TimelinePageFfi
    private let maximumReads: Int
    private(set) var queries: [TimelineMessageQueryFfi] = []

    init(page: TimelinePageFfi, maximumReads: Int) {
        self.page = page
        self.maximumReads = maximumReads
    }

    func timelineMessages(accountRef: String, query: TimelineMessageQueryFfi) throws -> TimelinePageFfi {
        queries.append(query)
        if queries.count > maximumReads {
            throw RepeatingTranscriptTimelineReaderError.exceededMaximumReads
        }
        return page
    }
}
