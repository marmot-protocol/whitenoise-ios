import CryptoKit
import Foundation
import Testing
import MarmotKit
import Synchronization
@testable import whitenoise_ios

@MainActor
struct ConversationCustomEmojiSenderTests {
    typealias F = CustomEmojiFixtures

    struct SentMessage: Equatable {
        let scope: CustomEmojiScope
        let caption: String
        let attachments: [MediaAttachmentReferenceFfi]
        let tags: [[String]]
    }

    struct SentReaction: Equatable {
        let scope: CustomEmojiScope
        let target: String
        let emoji: String
        let attachments: [MediaAttachmentReferenceFfi]
        let tags: [[String]]
    }

    @MainActor final class Harness {
        var scope: CustomEmojiScope? = CustomEmojiScope(accountRef: "alice", runtimeGeneration: 1, groupIdHex: "g1")
        var epoch: UInt64? = 7
        var payloads: [String: Data] = [:]
        var loadError: Error?
        var uploadError: Error?
        var sendError: Error?
        var uploads: [MediaUploadAttachmentRequestFfi] = []
        var messages: [SentMessage] = []
        var reactions: [SentReaction] = []
        var beforeUploadReturns: (@MainActor () async -> Void)?
        var uploadGate: CheckedContinuation<Void, Never>?
        var holdsUpload = false
        var installedBytes: [String: Data] = [:]
        var installedReads: [String] = []
        var uploadedPlaintextShaOverride: String?

        lazy var sender = ConversationCustomEmojiSender(
            scopeProvider: { [weak self] in self?.scope },
            currentEpoch: { [weak self] in self?.epoch },
            loadBytes: { [weak self] item in
                guard let self else { throw CancellationError() }
                if let loadError { throw loadError }
                return self.payloads[item.reference?.plaintextSha256 ?? ""] ?? Data()
            },
            readInstalled: { [weak self] accountRef, emoji in
                guard let self else { throw CancellationError() }
                self.installedReads.append("\(accountRef)|\(emoji.setCoordinate)|\(emoji.shortcode)")
                guard let bytes = self.installedBytes[emoji.shortcode] else { throw MarmotKitError.EmojiSetNotFound }
                return bytes
            },
            upload: { [weak self] _, request in
                guard let self else { throw CancellationError() }
                self.uploads.append(request)
                let serial = self.uploads.count
                let epochAtUpload = self.epoch ?? 0
                if self.holdsUpload {
                    await withCheckedContinuation { self.uploadGate = $0 }
                }
                await self.beforeUploadReturns?()
                if let uploadError { throw uploadError }
                var reference = Self.uploadedReference(for: request, epoch: epochAtUpload, serial: serial)
                if let uploadedPlaintextShaOverride {
                    reference.plaintextSha256 = uploadedPlaintextShaOverride
                }
                return reference
            },
            sendMessage: { [weak self] scope, caption, attachments, tags in
                guard let self else { throw CancellationError() }
                if let sendError { throw sendError }
                self.messages.append(SentMessage(scope: scope, caption: caption, attachments: attachments, tags: tags))
            },
            sendReaction: { [weak self] scope, target, emoji, attachments, tags in
                guard let self else { throw CancellationError() }
                if let sendError { throw sendError }
                self.reactions.append(SentReaction(scope: scope, target: target, emoji: emoji,
                                                   attachments: attachments, tags: tags))
            }
        )

        static func uploadedReference(for request: MediaUploadAttachmentRequestFfi, epoch: UInt64, serial: Int) -> MediaAttachmentReferenceFfi {
            var reference = F.reference(url: "https://mine.example/\(serial)", sha: sha256(request.plaintext))
            reference.sourceEpoch = epoch
            return reference
        }

        func sendable(_ name: String, bytes: String) -> CustomEmojiSendable {
            let data = Data(bytes.utf8)
            let sha = sha256(data)
            payloads[sha] = data
            let received = F.reference(url: "https://theirs.example/\(name)", sha: sha)
            let source = F.attachments([.accepted(attachmentIndex: 0, reference: received)])[0]
            return CustomEmojiSendable(shortcode: CustomEmojiShortcode(name)!, reference: received, source: source)
        }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Messages

    @Test func messageReEncryptsEachImageAndNamesTheUploadedLocator() async throws {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "party-png")
        let cat = harness.sendable("cat", bytes: "cat-png")
        try await harness.sender.sendMessage(text: ":cat: hi :party:", replyTargetId: "parent", emoji: [cat, party])

        #expect(harness.uploads.map(\.plaintext) == [Data("cat-png".utf8), Data("party-png".utf8)])
        #expect(harness.uploads.first?.fileName == cat.chatReference?.fileName)
        let sent = try #require(harness.messages.first)
        #expect(sent.caption == ":cat: hi :party:")
        #expect(sent.scope.groupIdHex == "g1")
        #expect(sent.attachments.map(\.locators.first?.value) == ["https://mine.example/1", "https://mine.example/2"])
        #expect(sent.attachments.allSatisfy { $0.sourceEpoch == 7 })
        // Tags name the uploaded copy, never the received URL.
        #expect(sent.tags == [
            ["emoji", "cat", "https://mine.example/1"],
            ["emoji", "party", "https://mine.example/2"],
            ["e", "parent"],
            ["q", "parent"],
        ])
    }

    @Test func installedEmojiUploadMdksStoredBytes() async throws {
        let harness = Harness()
        let bytes = Data("blob-png".utf8)
        let blob = try #require(CustomEmojiSendable(installed: installedEmoji("blob_wave", sha: Self.sha256(bytes))))
        harness.installedBytes["blob_wave"] = bytes
        try await harness.sender.sendMessage(text: "hi :blob_wave:", replyTargetId: nil, emoji: [blob])

        #expect(harness.installedReads == ["alice|\(installedEmoji("blob_wave").setCoordinate)|blob_wave"])
        #expect(harness.uploads.map(\.plaintext) == [bytes])
        #expect(harness.uploads.first?.fileName == "blob_wave.png")
        #expect(harness.messages.first?.tags == [["emoji", "blob_wave", "https://mine.example/1"]])
    }

    @Test func aMissingInstalledEmojiFailsBeforeUploading() async throws {
        let harness = Harness()
        let blob = try #require(CustomEmojiSendable(installed: installedEmoji("blob_wave")))
        await #expect(throws: CustomEmojiSendError.imageUnavailable) {
            try await harness.sender.sendMessage(text: ":blob_wave:", replyTargetId: nil, emoji: [blob])
        }
        #expect(harness.uploads.isEmpty)
        #expect(harness.messages.isEmpty)
    }

    @Test func retryAfterASendFailureNeverUploadsAgain() async throws {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "party-png")
        harness.sendError = MarmotKitError.Runtime(details: "relay down")
        await #expect(throws: CustomEmojiSendError.sendFailed) {
            try await harness.sender.sendMessage(text: ":party:", replyTargetId: nil, emoji: [party])
        }
        #expect(harness.uploads.count == 1)
        #expect(harness.messages.isEmpty)

        harness.sendError = nil
        try await harness.sender.sendMessage(text: ":party:", replyTargetId: nil, emoji: [party])
        #expect(harness.uploads.count == 1)
        #expect(harness.sender.uploads.uploadCount == 1)
        #expect(harness.messages.count == 1)

        // A later message reuses the same uploaded reference.
        try await harness.sender.sendMessage(text: "again :party:", replyTargetId: nil, emoji: [party])
        #expect(harness.uploads.count == 1)
        #expect(harness.messages[1].attachments == harness.messages[0].attachments)
    }

    @Test func failedUploadIsRetriedBecauseNoReferenceExistsYet() async throws {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "party-png")
        harness.uploadError = MarmotKitError.Runtime(details: "blossom down")
        await #expect(throws: CustomEmojiSendError.uploadFailed) {
            try await harness.sender.sendMessage(text: ":party:", replyTargetId: nil, emoji: [party])
        }
        harness.uploadError = nil
        try await harness.sender.sendMessage(text: ":party:", replyTargetId: nil, emoji: [party])
        #expect(harness.uploads.count == 2)
        #expect(harness.messages.count == 1)
    }

    @Test func concurrentSendsShareOneUpload() async throws {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "party-png")
        harness.holdsUpload = true
        let first = Task { try await harness.sender.sendMessage(text: "a :party:", replyTargetId: nil, emoji: [party]) }
        let second = Task { try await harness.sender.sendMessage(text: "b :party:", replyTargetId: nil, emoji: [party]) }
        try await eventually { harness.uploadGate != nil }
        for _ in 0..<5 { await Task.yield() }
        harness.uploadGate?.resume()
        _ = try await first.value
        _ = try await second.value
        #expect(harness.uploads.count == 1)
        #expect(harness.messages.count == 2)
    }

    @Test func aScopeChangeDuringUploadNeverSendsIntoAnotherConversation() async throws {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "party-png")
        harness.beforeUploadReturns = {
            harness.scope = CustomEmojiScope(accountRef: "alice", runtimeGeneration: 1, groupIdHex: "g2")
        }
        await #expect(throws: CancellationError.self) {
            try await harness.sender.sendMessage(text: ":party:", replyTargetId: nil, emoji: [party])
        }
        #expect(harness.messages.isEmpty)

        // The late reference was not kept for the new chat either.
        harness.beforeUploadReturns = nil
        try await harness.sender.sendMessage(text: ":party:", replyTargetId: nil, emoji: [party])
        #expect(harness.uploads.count == 2)
        #expect(harness.messages.first?.scope.groupIdHex == "g2")
    }

    @Test func accountSwitchDuringUploadDropsTheMessage() async throws {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "party-png")
        harness.beforeUploadReturns = { harness.scope = nil }
        await #expect(throws: CancellationError.self) {
            try await harness.sender.sendMessage(text: ":party:", replyTargetId: nil, emoji: [party])
        }
        #expect(harness.messages.isEmpty)
    }

    @Test func anAdvancedEpochReEncryptsOnceForTheNewEpoch() async throws {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "party-png")
        try await harness.sender.sendMessage(text: ":party:", replyTargetId: nil, emoji: [party])
        harness.epoch = 8
        try await harness.sender.sendMessage(text: ":party:", replyTargetId: nil, emoji: [party])
        try await harness.sender.sendMessage(text: ":party:", replyTargetId: nil, emoji: [party])
        #expect(harness.uploads.count == 2)
        #expect(harness.messages.map { $0.attachments.first?.sourceEpoch } == [7, 8, 8])
    }

    @Test func mdkStaleReferenceRefusalForcesOneFreshUpload() async throws {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "party-png")
        harness.sendError = MarmotKitError.InvalidMediaReference(details: "media reference epoch 7 is stale")
        await #expect(throws: CustomEmojiSendError.staleEpoch) {
            try await harness.sender.sendMessage(text: ":party:", replyTargetId: nil, emoji: [party])
        }
        harness.sendError = nil
        try await harness.sender.sendMessage(text: ":party:", replyTargetId: nil, emoji: [party])
        #expect(harness.uploads.count == 2)
    }

    @Test func builtinUploadsItsBundledBytesWithoutReadingTheChat() async throws {
        let harness = Harness()
        harness.loadError = MarmotKitError.Runtime(details: "no chat read expected")
        let marmot = CustomEmojiSendable(builtin: F.builtin("marmot", bytes: "marmot-png"))
        try await harness.sender.sendMessage(text: "hi :marmot:", replyTargetId: nil, emoji: [marmot])
        try await harness.sender.sendReaction(marmot, to: "target")

        #expect(harness.uploads.count == 1)
        let upload = try #require(harness.uploads.first)
        #expect(upload.plaintext == Data("marmot-png".utf8))
        #expect(upload.fileName == "marmot.png")
        #expect(upload.mediaType == "image/png")
        let sent = try #require(harness.messages.first)
        #expect(sent.tags == [["emoji", "marmot", "https://mine.example/1"]])
        #expect(harness.reactions.first?.emoji == ":marmot:")
    }

    @Test func rewrittenBuiltinDigestSucceedsReusesReferenceAndSkipsPlaintextCache() async throws {
        let harness = Harness()
        let strippedSha = String(repeating: "c", count: 64)
        harness.uploadedPlaintextShaOverride = strippedSha
        let wn = CustomEmojiSendable(builtin: F.builtin("wn", bytes: "wn-png-with-metadata"))

        let first = try await harness.sender.sendMessage(text: "hi :wn:", replyTargetId: nil, emoji: [wn])
        let second = try await harness.sender.sendMessage(text: "again :wn:", replyTargetId: nil, emoji: [wn])

        #expect(harness.uploads.count == 1)
        #expect(first.first?.reference.plaintextSha256 == strippedSha)
        #expect(first.first?.plaintext == nil)
        #expect(second.first?.reference == first.first?.reference)
        #expect(harness.messages.count == 2)
        #expect(harness.messages[0].attachments.first?.plaintextSha256 == strippedSha)

        let emptyShaHarness = Harness()
        emptyShaHarness.uploadedPlaintextShaOverride = ""
        await #expect(throws: CustomEmojiSendError.uploadFailed) {
            try await emptyShaHarness.sender.sendMessage(text: ":wn:", replyTargetId: nil, emoji: [wn])
        }
    }

    @Test func unreadableOrMismatchedBytesFailWithoutUploading() async throws {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "party-png")
        harness.payloads[party.plaintextSha256] = Data("tampered".utf8)
        await #expect(throws: CustomEmojiSendError.imageUnavailable) {
            try await harness.sender.sendMessage(text: ":party:", replyTargetId: nil, emoji: [party])
        }
        harness.loadError = MarmotKitError.Runtime(details: "blocked by policy")
        await #expect(throws: CustomEmojiSendError.imageUnavailable) {
            try await harness.sender.sendMessage(text: ":party:", replyTargetId: nil, emoji: [party])
        }
        #expect(harness.uploads.isEmpty)
    }

    @Test func overLimitMessagesFailBeforeAnyUpload() async throws {
        let harness = Harness()
        let emoji = (0..<63).map { harness.sendable("e\($0)", bytes: "png-\($0)") }
        await #expect(throws: CustomEmojiSendError.tooManyTags(count: 65)) {
            try await harness.sender.sendMessage(text: "lots", replyTargetId: "parent", emoji: emoji)
        }
        await #expect(throws: CustomEmojiSendError.emptyEventTarget) {
            try await harness.sender.sendMessage(text: ":e1:", replyTargetId: " ", emoji: [emoji[1]])
        }
        #expect(harness.uploads.isEmpty)
        #expect(harness.messages.isEmpty)
    }

    @Test func shortcodeAliasesOfOneImageSendOneAttachment() async throws {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "same-png")
        let celebrate = harness.sendable("celebrate", bytes: "same-png")
        try await harness.sender.sendMessage(text: ":party: :celebrate:", replyTargetId: nil, emoji: [party, celebrate])
        #expect(harness.uploads.count == 1)
        let sent = try #require(harness.messages.first)
        #expect(sent.attachments.count == 1)
        #expect(sent.tags == [
            ["emoji", "party", "https://mine.example/1"],
            ["emoji", "celebrate", "https://mine.example/1"],
        ])
    }

    // MARK: Reactions

    @Test func onlyAnUntaggedBuiltInCanRepeatWithoutResolvedArtwork() throws {
        let state = AppState.test()
        state.activeAccountRef = "alice"
        let model = ConversationViewModel(appState: state, group: Self.group())
        model.show()
        let bundled = try #require(CustomEmojiShortcode("marmot"))
        let unknown = try #require(CustomEmojiShortcode("party"))
        #expect(model.canRepeatReaction(bundled, reactionID: nil))
        #expect(!model.canRepeatReaction(unknown, reactionID: nil))
        #expect(!model.canRepeatReaction(bundled, reactionID: F.messageID))
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func tappingTheSelectedChipDuringItsCustomEmojiUploadPreservesTheReaction() async throws {
        try await withTestClient { client in
            let state = AppState.test(client: client)
            state.accountStore.accounts = [
                AccountSummaryFfi(label: "alice", accountIdHex: hex("aa"), localSigning: true, signedOut: false, running: true)
            ]
            state.activeAccountRef = "alice"
            let group = Self.group()
            let model = ConversationViewModel(appState: state, group: group)
            let row = timelineRecord(messageIdHex: F.messageID, groupIdHex: group.groupIdHex, timelineAt: 1)
            model.show(.init(messages: [row], hasMoreBefore: false, hasMoreAfter: false))
            let message = try #require(model.record(for: F.messageID))
            let harness = Harness()
            harness.scope = model.customEmojiSendScope
            model.customEmojiSender = harness.sender
            let emoji = ":marmot:"
            let otherEmoji = ":wn:"
            let redrawn = Mutex(false)
            withObservationTracking { _ = model.reactions(for: F.messageID) } onChange: { redrawn.withLock { $0 = true } }
            harness.beforeUploadReturns = { [weak harness] in
                harness?.beforeUploadReturns = nil
                #expect(redrawn.withLock { $0 }, "The bubble shows the reaction before MDK has it")
                let selected = model.reactions(for: F.messageID)
                guard selected.count == 1, selected.first?.mine == true else {
                    Issue.record("The uploading reaction should already be selected")
                    return
                }
                await model.toggleReaction(emoji, on: message)
                #expect(model.reactions(for: F.messageID) == selected)
                #expect(state.activeToast == nil)
                await model.toggleReaction(otherEmoji, on: message)
            }

            await model.toggleReaction(emoji, on: message)
            #expect(harness.reactions.map(\.target) == [F.messageID, F.messageID])
            #expect(harness.reactions.map(\.emoji) == [otherEmoji, emoji])
        }
    }

    @Test func reactionSendsTheShortcodeWithItsOwnUploadAndEmojiTag() async throws {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "party-bytes")
        try await harness.sender.sendReaction(party, to: F.messageID)

        #expect(harness.uploads.count == 1)
        let sent = try #require(harness.reactions.first)
        #expect(sent.emoji == ":party:")
        #expect(sent.target == F.messageID)
        #expect(sent.attachments.count == 1)
        let reference = try #require(sent.attachments.first)
        #expect(reference.locators.first?.value.hasPrefix("https://mine.example/") == true)
        #expect(reference != party.chatReference)
        #expect(sent.tags.count == 1)
        #expect(sent.tags.first?.first == "emoji")
        #expect(sent.tags.first?.dropFirst().first == "party")
        #expect(harness.messages.isEmpty)
    }

    @Test func reactionRetryReusesTheUploadAfterASendFailure() async throws {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "party-bytes")
        harness.sendError = MarmotKitError.Runtime(details: "relay down")
        await #expect(throws: CustomEmojiSendError.sendFailed) {
            try await harness.sender.sendReaction(party, to: F.messageID)
        }
        harness.sendError = nil
        try await harness.sender.sendReaction(party, to: F.messageID)
        #expect(harness.uploads.count == 1)
        #expect(harness.reactions.count == 1)
    }

    @Test func staleEpochReactionRefusalForcesOneFreshUpload() async throws {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "party-bytes")
        harness.sendError = MarmotKitError.MediaReferenceStaleEpoch(sourceEpoch: 7, currentEpoch: 8)
        await #expect(throws: CustomEmojiSendError.staleEpoch) {
            try await harness.sender.sendReaction(party, to: F.messageID)
        }
        harness.sendError = nil
        try await harness.sender.sendReaction(party, to: F.messageID)
        #expect(harness.uploads.count == 2)
    }

    @Test func unsettledEpochKeepsTheUploadForTheRetry() async throws {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "party-bytes")
        harness.sendError = MarmotKitError.MediaReferenceEpochUnsettled(sourceEpoch: 7)
        await #expect(throws: CustomEmojiSendError.epochUnsettled) {
            try await harness.sender.sendReaction(party, to: F.messageID)
        }
        harness.sendError = nil
        try await harness.sender.sendReaction(party, to: F.messageID)
        #expect(harness.uploads.count == 1)
        #expect(harness.reactions.count == 1)
    }

    @Test func reactionWithoutATargetNeverUploads() async {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "party-bytes")
        await #expect(throws: CustomEmojiSendError.emptyEventTarget) {
            try await harness.sender.sendReaction(party, to: "")
        }
        #expect(harness.uploads.isEmpty)
    }

    @Test func scopeChangeDuringReactionUploadDropsTheReaction() async {
        let harness = Harness()
        let party = harness.sendable("party", bytes: "party-bytes")
        harness.beforeUploadReturns = {
            harness.scope = CustomEmojiScope(accountRef: "alice", runtimeGeneration: 1, groupIdHex: "g2")
        }
        await #expect(throws: CancellationError.self) {
            try await harness.sender.sendReaction(party, to: F.messageID)
        }
        #expect(harness.reactions.isEmpty)
    }

    // MARK: Composer hand-off

    @MainActor final class SubmitterHarness {
        var sends = 0
        var events: [String] = []
        var sendError: Error?
        var claimed: UUID?
        var finishGate: CheckedContinuation<Void, Never>?
        var holdsFinish = false

        lazy var submitter = CustomEmojiComposerSubmitter(
            send: { [weak self] _, _, _ in
                guard let self else { throw CancellationError() }
                self.sends += 1
                if let sendError { throw sendError }
                return []
            },
            claim: { [weak self] _ in
                guard let self, self.claimed == nil else { return nil }
                let id = UUID()
                self.claimed = id
                return id
            },
            finish: { [weak self] claim, _, accepted in
                guard let self else { return }
                if self.holdsFinish {
                    await withCheckedContinuation { self.finishGate = $0 }
                }
                self.events.append(accepted ? "accepted" : "rejected")
                if self.claimed == claim { self.claimed = nil }
            },
            storeSentBytes: { [weak self] _, _ in self?.events.append("cache") },
            cacheGeneration: { 0 }
        )

        let submission = CustomEmojiSubmittedDraft(
            accountRef: "alice", groupIdHex: "g1", text: "yay :party:", replyTargetId: nil,
            draft: ConversationDraftSnapshot(canonicalText: "yay :party:", replyToMessageIdHex: nil, mediaAttachments: []))
    }

    @Test func claimIsHeldUntilDraftCleanupFinishesAndCacheWritesBeforeAccepted() async throws {
        let harness = SubmitterHarness()
        harness.holdsFinish = true
        let first = Task { await harness.submitter.submit(harness.submission, emoji: []) }
        try await eventually { harness.finishGate != nil }

        // Accepted by MDK, cleanup pending: the claim still refuses a second send.
        #expect(harness.claimed != nil)
        #expect(!(await harness.submitter.submit(harness.submission, emoji: [])))
        #expect(harness.sends == 1)

        harness.finishGate?.resume()
        #expect(await first.value)
        #expect(harness.events == ["cache", "accepted"])
        #expect(harness.claimed == nil)
    }

    @Test func failedSendReleasesTheClaimKeepsTheErrorAndAllowsARetry() async {
        let harness = SubmitterHarness()
        harness.sendError = CustomEmojiSendError.uploadFailed
        #expect(!(await harness.submitter.submit(harness.submission, emoji: [])))
        #expect(harness.submitter.errorMessage == CustomEmojiSendError.uploadFailed.message)
        #expect(harness.events == ["rejected"])
        #expect(harness.claimed == nil)

        harness.sendError = nil
        #expect(await harness.submitter.submit(harness.submission, emoji: []))
        #expect(harness.submitter.errorMessage == nil)
        #expect(harness.events == ["rejected", "cache", "accepted"])
    }

    // MARK: Reconciling the composer on screen

    @Test func onlyAnUnchangedComposerClearsAfterAcceptance() {
        let parent = String(repeating: "ab", count: 32)
        let submitted = ConversationDraftSnapshot(canonicalText: "yay :party:", replyToMessageIdHex: parent, mediaAttachments: [])
        func clears(text: String = "yay :party: ", reply: String? = parent, media: Bool = false, editing: Bool = false) -> Bool {
            CustomEmojiComposerReconciliation.clears(submitted: submitted, canonicalText: text, replyTargetId: reply,
                                                     hasMediaDrafts: media, isEditing: editing)
        }
        #expect(clears())
        #expect(clears(reply: parent.uppercased()))
        #expect(!clears(text: "yay :party: more"))
        // A reply-only change during the upload keeps the composer.
        #expect(!clears(reply: nil))
        #expect(!clears(reply: String(repeating: "cd", count: 32)))
        #expect(!clears(media: true))
        #expect(!clears(editing: true))
    }

    @Test func everyConversationScreenForTheChatSeesTheInFlightSend() throws {
        let appState = AppState.test()
        appState.activeAccountRef = "account-1"
        let group = Self.group()
        let first = ConversationViewModel(appState: appState, group: group)
        let reopened = ConversationViewModel(appState: appState, group: group)
        #expect(!reopened.isSendingCustomEmojiMessage)
        let claim = appState.conversationDraftStore.beginUnrevisionedSend(
            ConversationDraftSnapshot(canonicalText: "yay :party:", replyToMessageIdHex: nil, mediaAttachments: []),
            accountRef: "account-1", groupIdHex: group.groupIdHex)
        #expect(claim != nil)
        // The screen opened after the send started also disables Send and
        // refuses attachments.
        #expect(first.isSendingCustomEmojiMessage)
        #expect(reopened.isSendingCustomEmojiMessage)
        #expect(!reopened.composerAdmitsNewAttachments)
        // Another account's screen for the same chat id is unaffected.
        appState.activeAccountRef = "account-2"
        #expect(!reopened.isSendingCustomEmojiMessage)
    }

    static func group() -> AppGroupRecordFfi {
        AppGroupRecordFfi(
            groupIdHex: String(repeating: "bb", count: 32), endpoint: "", name: "Emoji", description: "",
            admins: [], relays: [], nostrGroupIdHex: "", avatarUrl: nil, avatarDim: nil, avatarThumbhash: nil,
            encryptedMedia: AppGroupEncryptedMediaComponentFfi(
                componentId: 0x8008, component: "marmot.group.encrypted-media.v1", required: true,
                mediaFormat: EncryptedMediaVersionFfi.v1.wireValue, allowedLocatorKinds: ["blossom-v1"],
                defaultBlobEndpoints: [AppBlobEndpointFfi(locatorKind: "blossom-v1", baseUrl: "https://blossom.primal.net")]),
            archived: false, pendingConfirmation: false, welcomerAccountIdHex: nil, viaWelcomeMessageIdHex: nil)
    }
}
