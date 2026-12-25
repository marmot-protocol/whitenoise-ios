import MarmotKit
import Testing
@testable import whitenoise_ios

@MainActor
struct ConversationForwardingTests {
    @Test func destinationsReadForAnotherProfileAreDropped() async throws {
        let appState = AppState.test()
        appState.activeAccountRef = "first"
        let forwarding = ConversationForwarding(appState: appState, groupIdHex: { "source" })
        func destinations(switchingTo account: String?) async throws -> [String] {
            try await forwarding.destinations(chats: { appState, accountRef in
                if let account { appState.activeAccountRef = account }
                return [presentedRow(chatListRow(groupIdHex: "of-\(accountRef)", title: "Chat"))]
            }).map(\.id)
        }

        #expect(try await destinations(switchingTo: nil) == ["of-first"])
        await #expect(throws: CancellationError.self) { _ = try await destinations(switchingTo: "second") }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func everyReachableChatGetsTheTexts() async throws {
        try await withTestClient { client in
            let watchdog = MarmotFixtureWatchdog.start("Forwarding did not complete", breaking: client)
            defer { watchdog.cancel() }
            let appState = AppState.test(client: client)
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"], bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            appState.accountStore.accounts = [account]
            appState.activeAccountRef = account.label
            func chat(_ name: String) async throws -> String {
                try await client.createGroupWithOptionsDetailed(
                    accountRef: account.label, name: name, memberRefs: [],
                    options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
                ).requireCreated().groupIdHex
            }
            func texts(in group: String) async throws -> [String] {
                try await client.timelineMessages(accountRef: account.label, query: TimelineMessageQueryFfi(
                    groupIdHex: group, search: nil, sender: nil, since: nil, until: nil, cursorGroupId: nil,
                    before: nil, beforeMessageId: nil, after: nil, afterMessageId: nil, limit: 50
                )).messages.filter { $0.kind == MessageSemantics.kindChat }.map(\.plaintext)
            }
            let source = try await chat("Source")
            let targets: Set = [try await chat("One"), try await chat("Two")]
            let unknown: Set = [hex("e1"), hex("e2")]

            let result = await ConversationForwarding(appState: appState, groupIdHex: { source }).forward(
                [message(id: hex("01"), plaintext: "first"), message(id: hex("02"), plaintext: ""),
                 message(id: hex("03"), plaintext: "second")],
                to: targets.union(unknown).union([source])
            )

            #expect(result.successfulGroupIds == targets)
            #expect(result.failedGroupIds == unknown)
            for target in targets {
                // MDK orders messages of the same second by their random ids.
                #expect(try await texts(in: target).sorted() == ["first", "second"])
            }
            #expect(try await texts(in: source).isEmpty)
        }
    }
}
