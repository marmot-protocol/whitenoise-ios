import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

struct PollPresentationTests {
    private static func poll(
        type: PollTypeFfi = .singleChoice,
        votes: [UInt64] = [0, 0, 0],
        participants: UInt64 = 0,
        localSelection: [String] = [],
        endsAt: UInt64? = nil,
        open: Bool = true
    ) -> PollProjectionFfi {
        PollProjectionFfi(
            question: "Lunch?",
            options: votes.enumerated().map {
                PollOptionResultFfi(id: String($0.offset), label: "Option \($0.offset)", votes: $0.element)
            },
            pollType: type,
            participants: participants,
            localSelection: localSelection,
            creator: String(repeating: "a", count: 64),
            endsAt: endsAt,
            open: open
        )
    }

    @Test func footerShowsParticipantCountAndTheAvailableVotingAction() {
        let single = Self.poll(votes: [1, 0, 0], participants: 1)
        let multiple = Self.poll(type: .multipleChoice, votes: [2, 1, 1], participants: 2)
        let singleFooter = PollPresentation.footerText(for: single, isOpen: true)
        let multipleFooter = PollPresentation.footerText(for: multiple, isOpen: true)
        let closedFooter = PollPresentation.footerText(for: multiple, isOpen: false)
        #expect(singleFooter.hasPrefix(L10n.plural("%lld votes", single.participants)))
        #expect(singleFooter.hasSuffix(L10n.string("Select one")))
        #expect(multipleFooter.hasPrefix(L10n.plural("%lld votes", multiple.participants)))
        #expect(multipleFooter.hasSuffix(L10n.string("Select one or more")))
        #expect(closedFooter.hasPrefix(L10n.plural("%lld votes", multiple.participants)))
        #expect(closedFooter.hasSuffix(L10n.string("Poll closed")))
    }

    // MARK: Selection

    @Test func singleChoiceTapReplacesTheVoteAndIgnoresTheCurrentChoice() {
        let order = ["0", "1", "2"]
        #expect(PollPresentation.toggledSelection(current: [], option: "1", pollType: .singleChoice, optionOrder: order) == ["1"])
        #expect(PollPresentation.toggledSelection(current: ["1"], option: "2", pollType: .singleChoice, optionOrder: order) == ["2"])
        #expect(PollPresentation.toggledSelection(current: ["1"], option: "1", pollType: .singleChoice, optionOrder: order) == nil)
    }

    @Test func multipleChoiceTogglesInOptionOrderButNeverWithdrawsTheLastVote() {
        let order = ["0", "1", "2"]
        #expect(PollPresentation.toggledSelection(current: ["2"], option: "0", pollType: .multipleChoice, optionOrder: order) == ["0", "2"])
        #expect(PollPresentation.toggledSelection(current: ["0", "2"], option: "2", pollType: .multipleChoice, optionOrder: order) == ["0"])
        #expect(PollPresentation.toggledSelection(current: ["0"], option: "0", pollType: .multipleChoice, optionOrder: order) == nil)
    }

    @Test func unknownOptionIsIgnored() {
        #expect(PollPresentation.toggledSelection(current: [], option: "9", pollType: .singleChoice, optionOrder: ["0", "1"]) == nil)
    }

    // MARK: Optimistic overlay

    @Test func firstLocalVoteAddsAParticipantAndAVote() {
        let result = PollPresentation.applyingLocalSelection(["1"], to: Self.poll(votes: [2, 0, 1], participants: 3))
        #expect(result.options.map(\.votes) == [2, 1, 1])
        #expect(result.participants == 4)
        #expect(result.localSelection == ["1"])
    }

    @Test func changedLocalVoteMovesTheVoteWithoutAddingAParticipant() {
        let base = Self.poll(votes: [2, 1, 1], participants: 4, localSelection: ["1"])
        let result = PollPresentation.applyingLocalSelection(["2"], to: base)
        #expect(result.options.map(\.votes) == [2, 0, 2])
        #expect(result.participants == 4)
    }

    @Test func overlayNeverUnderflowsAStaleZeroCount() {
        let base = Self.poll(votes: [0, 0, 0], participants: 1, localSelection: ["0"])
        #expect(PollPresentation.applyingLocalSelection(["1"], to: base).options.map(\.votes) == [0, 1, 0])
    }

    // MARK: Deadline and results

    @Test func pollClosesAtItsDeadlineEvenWhenProjectedOpen() {
        let base = Self.poll(endsAt: 1_000)
        #expect(PollPresentation.isOpen(base, now: Date(timeIntervalSince1970: 1_000)))
        #expect(!PollPresentation.isOpen(base, now: Date(timeIntervalSince1970: 1_001)))
        #expect(!PollPresentation.isOpen(Self.poll(open: false), now: Date(timeIntervalSince1970: 0)))
    }

    @Test func searchFollowsTheDisplayedPollFooterAcrossItsDeadline() {
        let poll = Self.poll(type: .multipleChoice, endsAt: 1_000)
        let entry = ConversationSearchEntry(itemId: "poll-row", messageIdHex: "poll", text: poll.question, poll: poll)
        let open = Date(timeIntervalSince1970: 999)
        let closed = Date(timeIntervalSince1970: 1_001)
        let instruction = L10n.string("Select one or more")
        let status = L10n.string("Poll closed")

        #expect(ConversationSearchEngine.matches(for: instruction, in: [entry], now: open).map(\.itemId) == ["poll-row"])
        #expect(ConversationSearchEngine.matches(for: status, in: [entry], now: open).isEmpty)
        #expect(ConversationSearchEngine.matches(for: instruction, in: [entry], now: closed).isEmpty)
        #expect(ConversationSearchEngine.matches(for: status, in: [entry], now: closed).map(\.itemId) == ["poll-row"])
    }

    @MainActor @Test func searchWatchesTheEarliestOpenPollUntilTheQueryIsCleared() {
        let deadline = UInt64(Date.now.timeIntervalSince1970) + 3_600
        let later = Self.poll(endsAt: deadline + 60)
        let earlier = Self.poll(endsAt: deadline)
        let closed = Self.poll(endsAt: deadline - 60, open: false)
        let search = ConversationSearchModel()
        search.entriesProvider = {
            [later, earlier, closed].enumerated().map { index, poll in
                ConversationSearchEntry(itemId: String(index), messageIdHex: String(index), text: poll.question, poll: poll)
            }
        }
        search.activate()
        search.query = L10n.string("Poll closed")
        #expect(search.matches.map(\.itemId) == ["2"])
        #expect(search.nextPollDeadline == Date(timeIntervalSince1970: TimeInterval(deadline) + 1))
        search.query = ""
        #expect(search.nextPollDeadline == nil)
    }

    @Test func resultFractionIsShareOfVoters() {
        #expect(PollPresentation.fraction(votes: 0, participants: 0) == 0)
        #expect(PollPresentation.fraction(votes: 1, participants: 4) == 0.25)
        #expect(PollPresentation.fraction(votes: 9, participants: 4) == 1)
    }

    // MARK: Draft validation

    @Test func draftSubmitsTrimmedSingleLineTextAndSkipsBlankRows() throws {
        var draft = PollDraft()
        draft.question = "  Where\nto eat?  "
        draft.options = [" Tacos ", "", "Ramen\u{202E}"]
        let submission = try draft.validated(now: Date(timeIntervalSince1970: 100)).get()
        #expect(submission.question == "Where to eat?")
        #expect(submission.options == ["Tacos", "Ramen"])
        #expect(submission.pollType == .singleChoice)
        #expect(submission.endsAt == nil)
    }

    @Test func draftDurationAndMultipleAnswersMapToMDKFields() throws {
        var draft = PollDraft()
        draft.question = "Days?"
        draft.options = ["Mon", "Tue"]
        draft.allowsMultipleAnswers = true
        draft.duration = .oneDay
        let submission = try draft.validated(now: Date(timeIntervalSince1970: 100)).get()
        #expect(submission.pollType == .multipleChoice)
        #expect(submission.endsAt == 100 + 86_400)
    }

    @Test func draftRejectsInputMDKWouldRefuse() {
        var draft = PollDraft()
        draft.options = ["A", "B"]
        #expect(draft.validated(now: .now) == .failure(.missingQuestion))

        draft.question = String(repeating: "q", count: PollDraft.maximumQuestionBytes + 1)
        #expect(draft.validated(now: .now) == .failure(.questionTooLong))

        draft.question = "Q"
        draft.options = ["A", "  "]
        #expect(draft.validated(now: .now) == .failure(.tooFewOptions))

        draft.options = ["A", String(repeating: "é", count: 129)]
        #expect(draft.validated(now: .now) == .failure(.optionTooLong))

        draft.options = ["Yes", "yes"]
        #expect(draft.validated(now: .now) == .failure(.duplicateOption))
    }

    @Test func draftKeepsBetweenTwoAndTenOptionRows() {
        var draft = PollDraft()
        #expect(!draft.canRemoveOption)
        draft.removeOptions(at: IndexSet(integer: 0))
        #expect(draft.options.count == 2)
        for _ in 0..<20 { draft.addOption() }
        #expect(draft.options.count == PollDraft.maximumOptions)
        #expect(!draft.canAddOption)
    }

    // MARK: Classification and previews

    @Test func kind1068ClassifiesAsAPollAndPreviewsAsOne() {
        #expect(MessageSemantics.classify(kind: MessageSemantics.kindPoll, tags: []) == .poll)
        let record = AppMessageRecordFfi(
            messageIdHex: String(repeating: "b", count: 64),
            direction: "received",
            groupIdHex: String(repeating: "c", count: 64),
            sender: String(repeating: "a", count: 64),
            plaintext: "Lunch?",
            kind: MessageSemantics.kindPoll,
            tags: [],
            recordedAt: 1,
            receivedAt: 1
        )
        #expect(MessagePreview.isPreviewable(record))
        #expect(MessagePreview.body(record) == MessagePreview.pollPreview(question: "Lunch?"))
        #expect(MessagePreview.pollPreview(question: "Lunch?").contains("Lunch?"))
    }

    @Test func pollAppearsInTheComposerMenuOnlyWhenAvailable() {
        #expect(!ComposerAttachmentOption.available(cameraAvailable: true, gifsAvailable: true).contains(.poll))
        #expect(ComposerAttachmentOption.available(cameraAvailable: true, gifsAvailable: true, pollsAvailable: true).last == .poll)
    }

    // MARK: Custom closing durations

    @Test func customDurationConvertsAllUnitsAndHonorsInclusiveBounds() throws {
        let now = Date(timeIntervalSince1970: 10_000)

        var draft = PollDraft()
        draft.question = "Ship?"
        draft.options = ["Yes", "No"]
        draft.duration = .custom

        // Minimum inclusive bound: 1 second.
        draft.customDurationAmount = "1"
        draft.customDurationUnit = .seconds
        #expect(try draft.validated(now: now).get().endsAt == 10_001)

        // Minutes, hours, days conversions.
        draft.customDurationAmount = "15"
        draft.customDurationUnit = .minutes
        #expect(try draft.validated(now: now).get().endsAt == 10_000 + 15 * 60)

        draft.customDurationAmount = "3"
        draft.customDurationUnit = .hours
        #expect(try draft.validated(now: now).get().endsAt == 10_000 + 3 * 3_600)

        draft.customDurationAmount = "2"
        draft.customDurationUnit = .days
        #expect(try draft.validated(now: now).get().endsAt == 10_000 + 2 * 86_400)

        // Maximum inclusive bound: 30 days in every unit.
        draft.customDurationAmount = "30"
        draft.customDurationUnit = .days
        #expect(try draft.validated(now: now).get().endsAt == 10_000 + 2_592_000)

        draft.customDurationAmount = "720"
        draft.customDurationUnit = .hours
        #expect(try draft.validated(now: now).get().endsAt == 10_000 + 2_592_000)

        draft.customDurationAmount = "43200"
        draft.customDurationUnit = .minutes
        #expect(try draft.validated(now: now).get().endsAt == 10_000 + 2_592_000)

        draft.customDurationAmount = "2592000"
        draft.customDurationUnit = .seconds
        #expect(try draft.validated(now: now).get().endsAt == 10_000 + 2_592_000)
    }

    @Test func customDurationAcceptsLocaleDecimalDigitsAndRejectsInvalidOrOverflowingValues() throws {
        let now = Date(timeIntervalSince1970: 5_000)

        var draft = PollDraft()
        draft.question = "When?"
        draft.options = ["Now", "Later"]
        draft.duration = .custom
        draft.customDurationUnit = .minutes

        // Arabic-Indic, Persian, and Devanagari decimal digits parse consistently.
        draft.customDurationAmount = " ١٥ "
        #expect(try draft.validated(now: now).get().endsAt == 5_000 + 15 * 60)
        #expect(!draft.hasInvalidTypedCustomDuration)

        draft.customDurationAmount = "۳۰"
        #expect(try draft.validated(now: now).get().endsAt == 5_000 + 30 * 60)

        draft.customDurationAmount = "१२"
        #expect(try draft.validated(now: now).get().endsAt == 5_000 + 12 * 60)

        // Blank, zero, negative, fractional, malformed, out-of-range, and overflowing values are rejected without clamping.
        let invalidInputs: [(String, PollDraft.CustomDurationUnit)] = [
            ("", .minutes),
            ("   ", .hours),
            ("0", .seconds),
            ("٠", .minutes),
            ("-5", .minutes),
            ("+5", .minutes),
            ("1.5", .hours),
            ("1,5", .hours),
            ("1,000", .seconds),
            ("10m", .minutes),
            ("abc", .days),
            ("²", .hours),
            ("31", .days),
            ("721", .hours),
            ("43201", .minutes),
            ("2592001", .seconds),
            ("18446744073709551615", .seconds),
            ("99999999999999999999999999999", .days)
        ]

        for (amount, unit) in invalidInputs {
            draft.customDurationAmount = amount
            draft.customDurationUnit = unit
            #expect(draft.validated(now: now) == .failure(.invalidCustomDuration))
            let expectedTypedInvalid = !amount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            #expect(draft.hasInvalidTypedCustomDuration == expectedTypedInvalid)
        }
    }

    @Test func switchingBetweenPresetsAndCustomPreservesCustomInputAndPollFields() throws {
        let now = Date(timeIntervalSince1970: 1_000)

        var draft = PollDraft()
        draft.question = "Coffee?"
        draft.options = ["Espresso", "Matcha"]
        draft.allowsMultipleAnswers = true
        draft.duration = .custom
        draft.customDurationAmount = "45"
        draft.customDurationUnit = .minutes

        // Switch to a preset: preset wins, custom fields and question/options remain intact.
        draft.duration = .oneHour
        let presetSubmission = try draft.validated(now: now).get()
        #expect(presetSubmission.question == "Coffee?")
        #expect(presetSubmission.options == ["Espresso", "Matcha"])
        #expect(presetSubmission.endsAt == 1_000 + 3_600)
        #expect(draft.customDurationAmount == "45")
        #expect(draft.customDurationUnit == .minutes)

        // Switch back to custom: previous custom input is restored verbatim.
        draft.duration = .custom
        let customSubmission = try draft.validated(now: now).get()
        #expect(customSubmission.endsAt == 1_000 + 45 * 60)
        #expect(customSubmission.pollType == .multipleChoice)
    }

    @MainActor @Test func composerComputesDeadlineAtSendTimeNotOpenTime() async throws {
        var clock = Date(timeIntervalSince1970: 2_000)
        let controller = PollComposerController(now: { clock })
        controller.draft.question = "Dinner?"
        controller.draft.options = ["Pizza", "Sushi"]
        controller.draft.duration = .custom
        controller.draft.customDurationAmount = "20"
        controller.draft.customDurationUnit = .seconds

        // User spends 90 seconds composing before tapping Send.
        clock = Date(timeIntervalSince1970: 2_090)

        let sent = TestLatch()
        var received: PollDraft.Submission?
        controller.submit { submission in
            received = submission
            sent.signal()
        }
        try await sent.wait()

        #expect(received?.endsAt == 2_090 + 20)
    }

    @MainActor @Test func composerRetainsInputOnFailureIgnoresDuplicateTapsAndHandlesCancellation() async throws {
        let controller = PollComposerController(now: { Date(timeIntervalSince1970: 10_000) })
        controller.draft.question = "Retain me?"
        controller.draft.options = ["One", "Two"]
        controller.draft.allowsMultipleAnswers = true
        controller.draft.duration = .custom
        controller.draft.customDurationAmount = "5"
        controller.draft.customDurationUnit = .hours

        // Failed send retains every field for retry and sets an inline error.
        enum SendFailure: Error { case offline }
        let failed = TestLatch()
        controller.submit { _ in
            defer { failed.signal() }
            throw SendFailure.offline
        }
        try await failed.wait()
        try await eventually { !controller.isSending }

        #expect(controller.sendError != nil)
        #expect(controller.draft.question == "Retain me?")
        #expect(controller.draft.options == ["One", "Two"])
        #expect(controller.draft.allowsMultipleAnswers)
        #expect(controller.draft.duration == .custom)
        #expect(controller.draft.customDurationAmount == "5")
        #expect(controller.draft.customDurationUnit == .hours)

        // Duplicate tap while a send is in flight is ignored; cancelling clears sending without surfacing a send error.
        let started = TestLatch()
        let cancelled = TestLatch()
        var callCount = 0
        controller.submit { _ in
            callCount += 1
            started.signal()
            do {
                try await parkUntilCancelled()
            } catch is CancellationError {
                cancelled.signal()
                throw CancellationError()
            }
        }
        try await started.wait()
        #expect(controller.isSending)

        // Second tap while in flight must not start a second request.
        controller.submit { _ in
            callCount += 1
        }
        #expect(callCount == 1)

        controller.cancel()
        try await cancelled.wait()
        #expect(!controller.isSending)
        #expect(controller.sendError == nil)
    }

    @MainActor @Test func cancellingImmediatelyAfterSubmitPreventsSendDispatch() async throws {
        let controller = PollComposerController(now: { Date(timeIntervalSince1970: 10_000) })
        controller.draft.question = "Cancel before dispatch?"
        controller.draft.options = ["Yes", "No"]
        controller.draft.duration = .custom
        controller.draft.customDurationAmount = "15"
        controller.draft.customDurationUnit = .minutes

        var cancelledCallCount = 0
        let cancelledTask = controller.submit { _ in
            cancelledCallCount += 1
        }
        controller.cancel()

        #expect(cancelledTask != nil)
        await cancelledTask?.value
        #expect(cancelledCallCount == 0)
        #expect(!controller.isSending)
        #expect(controller.sendError == nil)

        // A subsequent submit on the new generation still dispatches cleanly.
        let sent = TestLatch()
        var subsequentSubmission: PollDraft.Submission?
        controller.submit { submission in
            subsequentSubmission = submission
            sent.signal()
        }
        try await sent.wait()
        #expect(subsequentSubmission?.endsAt == 10_000 + 15 * 60)
    }

    @Test func composerSessionRejectsStaleAccountGroupOrNewerPresentation() {
        let original = PollComposerSession(accountRef: "account-a", groupIdHex: "group-1")
        let newer = PollComposerSession(accountRef: "account-a", groupIdHex: "group-1")

        #expect(original.isCurrent(
            activeAccountRef: "account-a",
            groupIdHex: "group-1",
            activeSessionID: original.id
        ))
        // Different account cannot match.
        #expect(!original.isCurrent(
            activeAccountRef: "account-b",
            groupIdHex: "group-1",
            activeSessionID: original.id
        ))
        // Different conversation cannot match.
        #expect(!original.isCurrent(
            activeAccountRef: "account-a",
            groupIdHex: "group-2",
            activeSessionID: original.id
        ))
        // A newly opened composer session cannot be dismissed or conflated with an older one.
        #expect(!original.isCurrent(
            activeAccountRef: "account-a",
            groupIdHex: "group-1",
            activeSessionID: newer.id
        ))
        #expect(!original.isCurrent(
            activeAccountRef: "account-a",
            groupIdHex: "group-1",
            activeSessionID: nil
        ))
    }
}
