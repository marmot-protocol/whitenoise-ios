import SwiftUI
import Testing
@testable import whitenoise_ios

@Suite("Chat split selection")
struct ChatSplitSelectionTests {
    @Test func regularWidthUsesTheSplitLayoutAndCompactUsesTheStack() {
        #expect(ChatSplitSelection.layout(for: .regular) == .split)
        #expect(ChatSplitSelection.layout(for: .compact) == .stack)
        #expect(ChatSplitSelection.layout(for: nil) == .stack)
    }

    @Test func accountSwitchClearsTheSelection() {
        let path = ["chat-a"]
        #expect(ChatSplitSelection.pathAfterAccountChange(path, from: "account-1", to: "account-2").isEmpty)
        #expect(ChatSplitSelection.pathAfterAccountChange(path, from: nil, to: "account-1").isEmpty)
    }

    @Test func unchangedAccountKeepsTheSelection() {
        // A width change does not touch the account, so the selection survives it.
        let path = ["chat-a"]
        #expect(ChatSplitSelection.pathAfterAccountChange(path, from: "account-1", to: "account-1") == path)
    }

    @Test func deletedOrLeftChatClearsOnlyThatSelection() {
        #expect(ChatSplitSelection.pathRemoving(["chat-a"], groupIdHex: "chat-a", groupId: { $0 }).isEmpty)
        #expect(ChatSplitSelection.pathRemoving(["chat-a"], groupIdHex: "chat-b", groupId: { $0 }) == ["chat-a"])
    }

    @Test func restoresOnlyForTheAccountItWasStoredUnder() {
        #expect(ChatSplitSelection.restoredGroupId(stored: "chat-a", storedAccount: "account-1", activeAccount: "account-1") == "chat-a")
        #expect(ChatSplitSelection.restoredGroupId(stored: "chat-a", storedAccount: "account-1", activeAccount: "account-2") == nil)
        #expect(ChatSplitSelection.restoredGroupId(stored: "chat-a", storedAccount: "account-1", activeAccount: nil) == nil)
        #expect(ChatSplitSelection.restoredGroupId(stored: "", storedAccount: "account-1", activeAccount: "account-1") == nil)
        #expect(ChatSplitSelection.restoredGroupId(stored: nil, storedAccount: nil, activeAccount: nil) == nil)
    }

    @Test func adjacentChatStopsAtTheEnds() {
        let ids = ["a", "b", "c"]
        #expect(ChatSplitSelection.adjacentGroupId(to: "a", in: ids, offset: 1) == "b")
        #expect(ChatSplitSelection.adjacentGroupId(to: "b", in: ids, offset: -1) == "a")
        #expect(ChatSplitSelection.adjacentGroupId(to: "c", in: ids, offset: 1) == nil)
        #expect(ChatSplitSelection.adjacentGroupId(to: "a", in: ids, offset: -1) == nil)
    }

    @Test func adjacentChatWithoutSelectionStartsAtAnEdge() {
        let ids = ["a", "b", "c"]
        #expect(ChatSplitSelection.adjacentGroupId(to: nil, in: ids, offset: 1) == "a")
        #expect(ChatSplitSelection.adjacentGroupId(to: nil, in: ids, offset: -1) == "c")
        #expect(ChatSplitSelection.adjacentGroupId(to: "a", in: [], offset: 1) == nil)
    }

    @Test func droppedLinksAreNotAttached() {
        let file = URL(fileURLWithPath: "/tmp/photo.jpg")
        let link = URL(string: "https://example.com/page")!
        #expect(ChatSplitSelection.droppedFileURLs([file, link]) == [file])
        #expect(ChatSplitSelection.droppedFileURLs([link]).isEmpty)
    }
}
