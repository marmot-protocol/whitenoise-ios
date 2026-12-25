import Foundation
import Observation
import Synchronization
import Testing
import MarmotKit
@testable import whitenoise_ios

@MainActor
struct PreparedConversationLiveUpdateTests {
    @Test func preparedInstallationKeepsSendIdentityOrderAndUnchangedRowsInert() async throws {
        let accountIdHex = String(repeating: "1e", count: 32)
        let groupRecord = group(name: "Prepared window")
        var snapshot = conversationWindowSnapshot(groupIdHex: groupRecord.groupIdHex, title: "Prepared window")
        let state = AppState.test()
        let counter = ProjectionBuildCounter()
        let stages = TimelineStageRecorder()
        let model = ConversationViewModel(appState: state, group: groupRecord, projectionBuilders: counter.builders,
                                          timelineTimings: stages.timings)
        func record(_ id: String, _ time: UInt64, text: String = "OK") -> TimelineMessageRecordFfi {
            TimelineMessageRecordFfi(messageIdHex: id, sourceMessageIdHex: id, direction: "sent",
                groupIdHex: groupRecord.groupIdHex, sender: accountIdHex, plaintext: text,
                contentTokens: .emptyDocument, kind: MessageSemantics.kindChat, tags: [], timelineAt: time,
                receivedAt: time, replyToMessageIdHex: nil, replyPreview: nil, mediaJson: nil, media: [],
                groupSystem: nil,
                reactions: TimelineReactionSummaryFfi(byEmoji: [], userReactions: []), edit: nil, deleted: false,
                deletedByMessageIdHex: nil, invalidationStatus: nil)
        }
        func install(_ records: [TimelineMessageRecordFfi], reactions: [String: ConversationReactionsFfi] = [:]) {
            snapshot.revision.sequence += 1
            snapshot.messages = records.map {
                ConversationMessageFfi(timeline: $0, references: ConversationMessageReferencesFfi(
                    messageIdHex: $0.messageIdHex, sender: $0.sender, replyAuthor: nil, mentions: [],
                    mentionsTruncated: false, mentionsViewer: false, replyMentions: [], replyMentionsTruncated: false, system: nil,
                    reactions: reactions[$0.messageIdHex] ?? ConversationReactionsFfi(totalCount: 0, totalKinds: 0, items: [], omittedKinds: 0)))
            }
            model.installConversationWindow(snapshot)
        }
        var edited = record("edited", 90, text: "accepted body")
        edited.edit = TimelineEditSummaryFfi(editCount: 1, latestEditMessageIdHex: "edit-one", editedAt: 91)
        install([edited])
        #expect(model.isEdited("edited"))
        #expect(model.hasEditHistory("edited"))
        if case .message(let body, _) = model.timeline.first?.kind {
            #expect(body.plaintext == "accepted body")
        } else {
            Issue.record("Expected accepted edit to retain its message row")
        }
        edited.edit = nil
        edited.plaintext = "original body"
        install([edited])
        #expect(!model.isEdited("edited"))
        #expect(!model.hasEditHistory("edited"))
        let old = record("old", 100)
        let new = record("new", 1) // Protocol order intentionally disagrees with timestamps.
        let pending = ConversationViewModel.appMessageRecord(from: record("", 101))
        install([old])
        model.applyPendingOutgoingMessage(tempId: "one", record: pending)
        model.applyPendingOutgoingMessage(tempId: "two", record: pending)
        install([old])
        install([old])
        // Staged sends are rendered immediately, after retained history.
        #expect(model.timeline.map(\.id) == ["msg:old", "msg:one", "msg:two"])
        // Neither staged send reached MDK, so an own row arriving now belongs
        // to something else and renders under its own id.
        var nativePending = new
        nativePending.sourceMessageIdHex = nil
        install([old, nativePending])
        #expect(model.timeline.map(\.id) == ["msg:old", "msg:new", "msg:one", "msg:two"])
        if case .message(_, let status) = model.timeline[1].kind { #expect(status == .sending) }
        install([old, new])
        if case .message(_, let status) = model.timeline[1].kind { #expect(status == .sent) }
        // The send response is authoritative: the durable row adopts the
        // bubble's display id so the row keeps its SwiftUI identity.
        model.confirmSent(tempId: "one", record: pending, messageId: "new")
        #expect(model.timeline.map(\.id) == ["msg:old", "msg:one", "msg:two"])
        #expect(model.protocolID(forDisplayID: "msg:one") == "new")
        // Callback first: the local echo holds the row until MDK mirrors it.
        model.confirmSent(tempId: "two", record: pending, messageId: "second")
        install([old, new])
        #expect(model.timeline.map(\.id) == ["msg:old", "msg:one", "msg:two"])
        let second = record("second", 0)
        install([old, new, second])
        #expect(model.timeline.map(\.id) == ["msg:old", "msg:one", "msg:two"])
        let generation = model.timelineStore.timelineProjectionGeneration
        let rebuilds = stages.count(.timelineRebuild)
        #expect(rebuilds > 0)
        snapshot.header.selected.title = .literal(text: "Header changed")
        snapshot.readState.lastReadMessageIdHex = "new"
        // Pointerless fake revision: never pass it to MDK or includesChatListVersion.
        snapshot.draft = SelectedMessageDraftFfi(revision: MessageDraftRevisionFfi(noPointer: .init()),
            draft: SelectedMessageDraftContentFfi(groupIdHex: groupRecord.groupIdHex, content: "unsent draft",
                replyToMessageIdHex: nil, mediaAttachments: [], createdAtMs: 1, updatedAtMs: 1))
        install([old, new, second])
        #expect(model.timelineStore.timelineProjectionGeneration == generation)
        #expect(stages.count(.timelineRebuild) == rebuilds)
        let tallies = ConversationReactionsFfi(totalCount: 1, totalKinds: 1,
            items: [.init(emoji: "👍", count: 1, reactors: ["peer"], viewerReacted: false, reactionMessageIdHex: nil)],
            omittedKinds: 0)
        install([old, new, second], reactions: ["new": tallies])
        #expect(model.reactions(for: "new").first?.count == 1)
        #expect(model.reactions(for: "old").isEmpty)
        #expect(stages.count(.timelineRebuild) == rebuilds)
        snapshot.identities = [.init(accountIdHex: accountIdHex, displayName: "New name",
            avatar: snapshot.header.selected.avatar, hasCachedProfile: true, avatarAsset: nil)]
        install([old, new, second])
        #expect(model.windowDisplayName(for: accountIdHex) == "New name")
        let beforeAvatar = counter.markdownBuilds
        snapshot.identities[0].avatarAsset = AvatarAssetFfi(target: "native-target", reference: "native-reference",
            availability: .ready, acquisition: nil, contentRevision: 1, byteCount: 40)
        install([old, new, second])
        #expect(model.windowIdentities[accountIdHex]?.avatarAsset?.contentRevision == 1)
        #expect(counter.markdownBuilds == beforeAvatar)
        let markdownBuilds = counter.markdownBuilds
        snapshot.identities.append(.init(accountIdHex: "unreferenced", displayName: "Unused",
            avatar: snapshot.header.selected.avatar, hasCachedProfile: true, avatarAsset: nil))
        install([old, new, second])
        #expect(counter.markdownBuilds == markdownBuilds)
        // Once observed, a durable row follows bounded-window membership.
        install([old, second])
        #expect(model.timeline.map(\.id) == ["msg:old", "msg:two"])
        model.applyPendingOutgoingMessage(tempId: "accepted", record: pending)
        model.timelineStore.confirmSent(tempId: "accepted", record: pending, messageId: "accepted-id", published: false)
        #expect(model.timelineStore.undeliveredDurableMessageId(rowId: "msg:accepted") == "accepted-id")
        install([old, second])
        #expect(model.timeline.contains { $0.id == "msg:accepted" })
        var accepted = record("accepted-id", 3)
        accepted.sourceMessageIdHex = nil
        install([old, second, accepted])
        #expect(model.timeline.last?.id == "msg:accepted")
        if case .message(_, let status) = model.timeline.last?.kind { #expect(status == .sending) }
        accepted.sourceMessageIdHex = "source"
        install([old, second, accepted])
        if case .message(_, let status) = model.timeline.last?.kind { #expect(status == .sent) }
        accepted.invalidationStatus = "invalidated"
        install([old, second, accepted])
        if case .message(_, let status) = model.timeline.last?.kind { #expect(status == .failed) }
        // A late successful callback must not overwrite canonical invalidation.
        model.confirmSent(tempId: "accepted", record: pending, messageId: "accepted-id")
        if case .message(_, let status) = model.timeline.last?.kind { #expect(status == .failed) }
        model.applyPendingOutgoingMessage(tempId: "unknown", record: pending)
        model.timelineStore.acceptSend(tempId: "unknown", record: pending, summary: SendSummaryFfi(
            published: 0, messageIds: [], acceptDisposition: .completionUnknown, maintenanceDisposition: .ready))
        install([old, second, accepted])
        #expect(model.timelineStore.localSendPhase(rowID: "msg:unknown") == .completionUnknown)
        #expect(model.timelineStore.failedTransientRecord(rowId: "msg:unknown") == nil)
        model.applyPendingOutgoingMessage(tempId: "failure", record: pending)
        model.timelineStore.markFailed(tempId: "failure")
        #expect(model.timelineStore.failedTransientRecord(rowId: "msg:failure") != nil)
        #expect(model.timeline.contains { $0.id == "msg:failure" })
        model.applyPendingOutgoingMessage(tempId: "failure", record: pending)
        #expect(model.timeline.contains { $0.id == "msg:failure" })
        install([old, second, accepted])
        // Unresolved local sends keep their bubbles across window updates.
        #expect(model.timeline.contains { $0.id == "msg:unknown" })
        #expect(model.timeline.contains { $0.id == "msg:failure" })
        model.timelineStore.discardTransientRow(rowId: "msg:failure")
        let media = MessageMediaAttachment(id: "local", reference: nil, fileName: "local.jpg",
            mediaType: "image/jpeg", dim: nil, localData: Data([1, 2, 3]))
        model.timelineStore.mediaProjections.setPending([media], forRowId: "msg:photo")
        model.applyPendingOutgoingMessage(tempId: "photo", record: pending)
        model.confirmSent(tempId: "photo", record: pending, messageId: "photo-id")
        install([old, second, accepted])
        // Locally picked bytes stay on the row until MDK mirrors the record.
        #expect(model.timelineStore.mediaProjections.pending(forRowId: "msg:photo")?.count == 1)
        var photo = record("photo-id", 4, text: "")
        let reference = MediaAttachmentReferenceFfi(locators: [], ciphertextSha256: String(repeating: "a", count: 64),
            plaintextSha256: String(repeating: "b", count: 64), nonceHex: String(repeating: "c", count: 24),
            fileName: "canonical.jpg", mediaType: "image/jpeg", version: .v1, sourceEpoch: 1, dim: nil, thumbhash: nil)
        photo.media = [.accepted(attachmentIndex: 0, reference: reference)]
        install([old, second, accepted, photo])
        #expect(model.timelineStore.mediaProjections.pending(forRowId: "msg:photo") == nil)
        let photoRow = try #require(model.timeline.first { $0.id == "msg:photo" })
        #expect(model.mediaItems(for: photoRow).first?.fileName == "canonical.jpg")
        #expect(photo.tags.isEmpty)
        snapshot.hasMoreAfter = true
        install([old, second, accepted])
        model.reportConversationViewport(atTail: true, visibleRowID: "msg:two")
        #expect(model.viewportIntent == .history("second"))
        await model.returnConversationToLatest()
        #expect(model.viewportIntent == .followingLatest)
        model.reportConversationViewport(atTail: false, visibleRowID: "msg:old")
        #expect(model.viewportIntent == .history("old"))
        snapshot.hasMoreAfter = false
        install([old, second, accepted])
        await model.returnConversationToLatest()
        model.reportConversationViewport(atTail: true, visibleRowID: "msg:two")
        #expect(model.viewportIntent == .followingLatest)
        model.timelineStore.resetOptimisticState()
        let fullWindow = (0..<200).map { record("retained-\($0)", UInt64($0)) }
        install(fullWindow)
        await model.returnConversationToLatest()
        model.reportConversationViewport(atTail: true, visibleRowID: "msg:retained-199")
        #expect(model.viewportIntent == .followingLatest)
        install(Array(fullWindow.dropFirst()) + [record("incoming", 200)])
        #expect(model.timeline.count == 200)
        #expect(model.timeline.last?.id == "msg:incoming")
        model.applyPendingOutgoingMessage(tempId: "tail-send", record: pending)
        model.confirmSent(tempId: "tail-send", record: pending, messageId: "tail-durable")
        install(Array(fullWindow.dropFirst(2)) + [record("incoming", 200), record("tail-durable", 201)])
        #expect(model.timeline.count == 200)
        #expect(model.timeline.last?.id == "msg:tail-send")
        model.timelineStore.resetOptimisticState()
        model.confirmSent(tempId: "unknown", record: pending, messageId: "late")
        #expect(!model.timeline.contains { $0.id == "msg:unknown" })
        for index in 0..<TimelineStore.maximumLocalEchoes {
            model.applyPendingOutgoingMessage(tempId: "bounded-\(index)", record: pending)
        }
        #expect(!model.timelineStore.canStageOutgoingMessage)
        model.timelineStore.discardTransientRow(rowId: "msg:bounded-0")
        #expect(model.timelineStore.canStageOutgoingMessage)
    }

    @Test func clearingConfirmedLocalEchoesRestoresObservedSendCapacity() {
        let state = AppState.test()
        let model = ConversationViewModel(appState: state, group: group(name: "Team"))
        let store = model.timelineStore
        let pending = ConversationViewModel.appMessageRecord(from: timelineRecord(
            messageIdHex: "", plaintext: "Queued", timelineAt: 100
        ))
        for index in 0..<TimelineStore.maximumLocalEchoes {
            let id = "pending-\(index)"
            model.applyPendingOutgoingMessage(tempId: id, record: pending)
            store.confirmSent(tempId: id, record: pending, messageId: "confirmed-\(index)", published: false)
        }
        let invalidated = Mutex(false)
        let canStage = withObservationTracking {
            store.canStageOutgoingMessage
        } onChange: {
            invalidated.withLock { $0 = true }
        }
        #expect(!canStage)
        store.resetOptimisticState()
        #expect(invalidated.withLock { $0 })
        #expect(store.canStageOutgoingMessage)
        #expect(model.timeline.isEmpty)
    }

    @Test func arrivalUpdatesClusterAndVisibleRecordsWithoutLosingConcurrentChanges() throws {
        let state = AppState.test()
        let model = ConversationViewModel(appState: state, group: group(name: "Team"))
        let store = model.timelineStore
        let first = timelineRecord(messageIdHex: hex("aa"), plaintext: "Before", timelineAt: 100)
        let second = timelineRecord(messageIdHex: hex("bb"), plaintext: "Next", timelineAt: 110)
        let third = timelineRecord(messageIdHex: hex("cc"), plaintext: "Later", timelineAt: 120)
        func install(_ records: [TimelineMessageRecordFfi], title: String = "Team") {
            model.installConversationWindow(conversationWindowSnapshot(
                title: title, messages: records.map { conversationMessage($0) }
            ))
        }

        install([first])
        let original = try #require(model.timeline.first)
        #expect(model.messageClusterPresentation(for: original).endsCluster)
        install([first, second])
        let tail = try #require(model.timeline.last)
        #expect(!model.messageClusterPresentation(for: original).endsCluster)
        #expect(!model.messageClusterPresentation(for: tail).startsCluster)
        #expect(store.records(forRowFrameKeys: [tail.rowFrameKey]).first?.plaintext == "Next")
        #expect(store.timelineIndex(forMessageIdHex: second.messageIdHex) == 1)
        #expect(store.visibleIndexRange(forRowFrameKeys: [tail.rowFrameKey]) == 1...1)
        #expect(store.visibleIndexRange(forRowFrameKeys: []) == nil)
        #expect(store.visibleIndexRange(forRowFrameKeys: ["unknown"]) == nil)

        var edited = first
        edited.plaintext = "After"
        install([edited, second, third], title: "Renamed")
        #expect(model.displayTitle == "Renamed")
        #expect(store.records(forRowFrameKeys: [original.rowFrameKey]).first?.plaintext == "After")
        let last = try #require(model.timeline.last)
        #expect(last.id == model.displayID(for: third.messageIdHex))
        #expect(store.visibleIndexRange(forRowFrameKeys: [last.rowFrameKey, original.rowFrameKey]) == 0...2)
    }

    @Test func optimisticReactionUpdatesExistingTallyBeforeWindowConfirmation() throws {
        let cache = ConversationReactionProjectionCache()
        let target = String(repeating: "ab", count: 32)
        let snapshot = ConversationReactionsFfi(totalCount: 1, totalKinds: 1, items: [
            ConversationReactionFfi(emoji: "👍", count: 1, reactors: ["peer"], viewerReacted: false, reactionMessageIdHex: nil)
        ], omittedKinds: 0)
        let initial = try #require(cache.preparedDetails(snapshot, target: target, me: "me").groups.first)
        #expect(!initial.mine && initial.count == 1)

        let reaction = AppMessageRecordFfi(
            messageIdHex: "local", direction: "sent", groupIdHex: "group", sender: "me", plaintext: "👍",
            kind: MessageSemantics.kindReaction, tags: [MessageTagFfi(values: [MessageSemantics.eventRefTag, target])],
            recordedAt: 1, receivedAt: 1
        )
        cache.setRecord(reaction, forKey: reaction.messageIdHex)
        let added = try #require(cache.preparedDetails(snapshot, target: target, me: "me").groups.first)
        #expect(added.mine && added.count == 2)

        // The same unconfirmed snapshot must also reflect a local rollback.
        cache.removeRecord(forKey: reaction.messageIdHex)
        let restored = try #require(cache.preparedDetails(snapshot, target: target, me: "me").groups.first)
        #expect(!restored.mine && restored.count == 1)
    }

    @Test func preparedReactionOverlayUsesViewerFlagEvenOutsideReactorPreview() {
        let cache = ConversationReactionProjectionCache()
        let value = ConversationReactionsFfi(totalCount: 35, totalKinds: 2, items: [ConversationReactionFfi(
            emoji: "👍", count: 30, reactors: ["someone"], viewerReacted: true, reactionMessageIdHex: nil)],
            omittedKinds: 1)
        cache.insertRemoval(ReactionRemoval(targetMessageIdHex: "target", emoji: "👍", sender: "me"))
        let effective = cache.preparedDetails(value, target: "target", me: "me")
        #expect(effective.groups.first?.count == 29)
        #expect(effective.groups.first?.mine == false)
        #expect(effective.totalReactionCount == 34)
        var updated = value
        updated.items[0].viewerReacted = false
        updated.items[0].count = 29
        updated.totalCount = 34
        cache.installPrepared(updated, target: "target", me: "me")
        #expect(!cache.hasOptimistic)
        #expect(cache.preparedDetails(updated, target: "target", me: "me").totalReactionCount == 34)
    }

    /// A local react or un-react lasts until the window agrees with it.
    @Test func aWindowEndsOnlyTheLocalReactionsItConfirms() {
        let cache = ConversationReactionProjectionCache()
        func react(_ emoji: String, to target: String) {
            cache.setRecord(AppMessageRecordFfi(
                messageIdHex: target + emoji, direction: "sent", groupIdHex: "group", sender: "me", plaintext: emoji,
                kind: MessageSemantics.kindReaction, tags: [MessageTagFfi(values: [MessageSemantics.eventRefTag, target])],
                recordedAt: 1, receivedAt: 1
            ), forKey: target + emoji)
        }
        func unreact(_ emoji: String, to target: String) {
            cache.insertRemoval(ReactionRemoval(targetMessageIdHex: target, emoji: emoji, sender: "me"))
        }
        func window(_ mine: String...) -> ConversationReactionsFfi {
            ConversationReactionsFfi(totalCount: UInt64(mine.count), totalKinds: UInt64(mine.count), items: mine.map {
                ConversationReactionFfi(emoji: $0, count: 1, reactors: ["me"], viewerReacted: true, reactionMessageIdHex: nil)
            }, omittedKinds: 0)
        }
        func shown(_ value: ConversationReactionsFfi, on target: String) -> [String: Int] {
            let groups = cache.preparedDetails(value, target: target, me: "me").groups
            return Dictionary(uniqueKeysWithValues: groups.map { ($0.emoji, $0.count) })
        }
        react("👍", to: "message"); react("🔥", to: "message"); react("👍", to: "other")
        unreact("❤️", to: "message"); unreact("👀", to: "message"); unreact("❤️", to: "other")

        // MDK has my 👍 and took my ❤️ back. It still lists my 👀, and has no 🔥 yet.
        cache.installPrepared(window("👍", "👀"), target: "message", me: "me")

        #expect(shown(window("👍", "👀"), on: "message") == ["👍": 1, "🔥": 1])
        // I react with ❤️ again on another device, and take 👍 back there.
        #expect(shown(window("❤️", "👀"), on: "message") == ["❤️": 1, "🔥": 1])
        #expect(shown(window("❤️"), on: "other") == ["👍": 1])
    }

    @Test func canonicalOrderCanRevisitCalendarDayWithoutDuplicateSectionIDs() {
        let cache = ConversationDaySectionProjectionCache()
        let rows = [TimelineItem.systemEvent(id: "one", event: .groupCreated, timestamp: 1),
                    TimelineItem.systemEvent(id: "two", event: .groupCreated, timestamp: 200_000),
                    TimelineItem.systemEvent(id: "three", event: .groupCreated, timestamp: 2)]
        let projection = cache.headingsProjection(for: rows, generation: 1)
        #expect(projection.orderedHeaderIDs == rows.map(\.id))
        #expect(Set(projection.orderedHeaderIDs).count == 3)
        #expect(projection.headerIDByItemID.count == 3)
    }

    @Test func dayHeadingsProjectionCachePrecomputesHeadingsAndItemHeaderLookup() {
        let cache = ConversationDaySectionProjectionCache()
        let rows = [
            TimelineItem.systemEvent(id: "day1-a", event: .groupCreated, timestamp: 100),
            TimelineItem.systemEvent(id: "day1-b", event: .groupCreated, timestamp: 200),
            TimelineItem.systemEvent(id: "day2-a", event: .groupCreated, timestamp: 200_000),
            TimelineItem.systemEvent(id: "day2-b", event: .groupCreated, timestamp: 200_100),
        ]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let now = Date(timeIntervalSince1970: 500_000)

        let first = cache.headingsProjection(for: rows, generation: 1, calendar: calendar, now: now)
        let second = cache.headingsProjection(for: rows, generation: 1, calendar: calendar, now: now)

        #expect(first == second)
        #expect(first.orderedHeaderIDs == [rows[0].id, rows[2].id])
        #expect(first.headersByID.keys.sorted() == [rows[0].id, rows[2].id].sorted())
        #expect(first.headerIDByItemID[rows[0].id] == rows[0].id)
        #expect(first.headerIDByItemID[rows[1].id] == rows[0].id)
        #expect(first.headerIDByItemID[rows[2].id] == rows[2].id)
        #expect(first.headerIDByItemID[rows[3].id] == rows[2].id)
        #expect(first.indexByHeaderID == [rows[0].id: 0, rows[2].id: 1])
        #expect(first.headings.map(\.label) == [
            ConversationDateHeader.label(timestamp: UInt64(first.headings[0].day.timeIntervalSince1970), now: now, calendar: calendar),
            ConversationDateHeader.label(timestamp: UInt64(first.headings[1].day.timeIntervalSince1970), now: now, calendar: calendar),
        ])

        let french = cache.headingsProjection(for: rows, generation: 1, calendar: calendar, locale: Locale(identifier: "fr_FR"), now: now)
        let english = cache.headingsProjection(for: rows, generation: 1, calendar: calendar, locale: Locale(identifier: "en_US"), now: now)
        #expect(french.headings.map(\.label) != english.headings.map(\.label))
        #expect(french.indexByHeaderID == [rows[0].id: 0, rows[2].id: 1])
        #expect(TimelineDatePinning.presentation(
            orderedHeaderIDs: french.orderedHeaderIDs,
            positions: [:],
            topRowHeaderID: rows[2].id,
            indexByHeaderID: french.indexByHeaderID
        ) == .init(headerID: rows[2].id, offset: 0))
    }

    @Test func customEmojiCachesEmptyResolutionWithoutCallingDisplayBodyForMarkdownRows() throws {
        let store = TimelineStore(appState: AppState.test(), groupIdHex: hex("aa"))
        var mentionLookups = 0
        let entity = MarkdownNostrEntityFfi(hrp: .npub, bech32: "npub1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq")
        store.mentionResolver = { _ in
            mentionLookups += 1
            return "Alice"
        }
        let plainMarkdown = timelineRecord(
            messageIdHex: hex("01"),
            plaintext: "hi @alice",
            contentTokens: MarkdownDocumentFfi(blocks: [
                .paragraph(inlines: [.text(content: "hi "), .nostrMention(entity: entity)]),
            ], truncated: false),
            timelineAt: 10
        )
        let builtinEmojiMarkdown = timelineRecord(
            messageIdHex: hex("02"),
            plaintext: "hi :marmot:",
            contentTokens: MarkdownDocumentFfi(blocks: [
                .paragraph(inlines: [.text(content: "hi :marmot:")]),
            ], truncated: false),
            timelineAt: 20
        )
        let fallbackGroupSystem = timelineRecord(
            messageIdHex: hex("03"),
            plaintext: #"{"v":1,"system_type":"member_added","text":"Member added","data":{"actor":"\#(hex("11"))","subject":"\#(hex("22"))"}}"#,
            kind: MessageSemantics.kindGroupSystem,
            tags: [MessageTagFfi(values: ["system", "member_added"])],
            timelineAt: 30,
            groupSystem: GroupSystemEventFfi(
                provenance: .authenticatedGroupState,
                actorDisplayName: nil,
                subjectDisplayName: nil,
                systemType: "member_added",
                text: "Member added",
                actorAccountIdHex: hex("11"),
                subjectAccountIdHex: hex("22"),
                name: nil,
                oldName: nil,
                oldRetentionSeconds: nil,
                newRetentionSeconds: nil
            )
        )
        var identityLookups = 0
        store.identityNameResolver = { _ in
            identityLookups += 1
            return "Bob"
        }
        store.applyConversationWindowPage(TimelinePageFfi(messages: [plainMarkdown, builtinEmojiMarkdown, fallbackGroupSystem], hasMoreBefore: false, hasMoreAfter: false))
        let plainRow = try #require(store.timeline.first { $0.id == "msg:\(plainMarkdown.messageIdHex)" })
        let builtinRow = try #require(store.timeline.first { $0.id == "msg:\(builtinEmojiMarkdown.messageIdHex)" })
        let fallbackRow = try #require(store.timeline.first { $0.id == "msg:\(fallbackGroupSystem.messageIdHex)" })

        // Reset counters after initial markdown projection build.
        mentionLookups = 0
        identityLookups = 0

        // Markdown row without a colon resolves to .empty from its blocks without running displayBody.
        #expect(store.customEmoji(for: plainRow) == .empty)
        #expect(store.customEmoji(for: plainRow) == .empty)
        #expect(store.mediaItems(for: plainRow).isEmpty)
        #expect(mentionLookups == 0)

        // Built-in shortcode in markdown blocks still resolves.
        let marmot = try #require(CustomEmojiShortcode("marmot"))
        #expect(store.customEmoji(for: builtinRow).builtin.contains(marmot))

        // Row without markdown blocks runs displayBody once, caches .empty, and reuses it.
        #expect(store.customEmoji(for: fallbackRow) == .empty)
        let lookupsAfterFirstRead = identityLookups
        #expect(lookupsAfterFirstRead > 0)
        #expect(store.customEmoji(for: fallbackRow) == .empty)
        #expect(identityLookups == lookupsAfterFirstRead)
    }

    @Test func preparedReactionDetailsCacheReusesResultsUntilInputsOrOptimisticStateChange() {
        var buildCount = 0
        let cache = ConversationReactionProjectionCache { value, target, me, records, removals in
            buildCount += 1
            return ConversationReactionProjectionCache.buildPreparedDetails(
                value, target: target, me: me, optimisticRecords: records, optimisticRemovals: removals
            )
        }
        let empty = ConversationReactionsFfi(totalCount: 0, totalKinds: 0, items: [], omittedKinds: 0)
        #expect(cache.preparedDetails(empty, target: "msg-empty", me: "me").groups.isEmpty)
        #expect(cache.preparedTallies(empty, target: "msg-empty", me: "me").isEmpty)
        #expect(buildCount == 0)

        let thumbsUp = ConversationReactionsFfi(
            totalCount: 2,
            totalKinds: 1,
            items: [.init(emoji: "👍", count: 2, reactors: ["peer", "me"], viewerReacted: true, reactionMessageIdHex: nil)],
            omittedKinds: 0
        )
        let heart = ConversationReactionsFfi(
            totalCount: 1,
            totalKinds: 1,
            items: [.init(emoji: "❤️", count: 1, reactors: ["peer"], viewerReacted: false, reactionMessageIdHex: nil)],
            omittedKinds: 0
        )

        // Repeated reads of details and tallies reuse the cached entry.
        let detailsA = cache.preparedDetails(thumbsUp, target: "msg-a", me: "me")
        let talliesA = cache.preparedTallies(thumbsUp, target: "msg-a", me: "me")
        let detailsA2 = cache.preparedDetails(thumbsUp, target: "msg-a", me: "me")
        #expect(detailsA == detailsA2)
        #expect(talliesA == detailsA.tallies)
        #expect(buildCount == 1)

        _ = cache.preparedDetails(heart, target: "msg-b", me: "me")
        #expect(buildCount == 2)

        // Mutating optimistic state for msg-a invalidates msg-a only, keeping msg-b cached.
        cache.insertRemoval(ReactionRemoval(targetMessageIdHex: "msg-a", emoji: "👍", sender: "me"))
        _ = cache.preparedDetails(heart, target: "msg-b", me: "me")
        #expect(buildCount == 2)

        let updatedA = cache.preparedDetails(thumbsUp, target: "msg-a", me: "me")
        #expect(updatedA.groups.first?.count == 1)
        #expect(updatedA.groups.first?.mine == false)
        #expect(buildCount == 3)

        // Subsequent reads after rebuild hit the cache again.
        _ = cache.preparedTallies(thumbsUp, target: "msg-a", me: "me")
        #expect(buildCount == 3)

        // Pruning evicted targets drops msg-a while keeping msg-b cached.
        cache.prunePrepared(keeping: ["msg-b"])
        _ = cache.preparedDetails(heart, target: "msg-b", me: "me")
        #expect(buildCount == 3)
        _ = cache.preparedDetails(thumbsUp, target: "msg-a", me: "me")
        #expect(buildCount == 4)
    }

    @Test func composerStateKeepsImperativeAndVoiceRecorderStateOutOfParentObservation() {
        let composer = ConversationComposerState()
        var outerInvalidations = 0

        withObservationTracking {
            // Holding the composer reference and reading imperative fields registers no tracked dependency.
            _ = composer.voiceRecorder
            _ = composer.isInputFocused
            _ = composer.focusSuspendedForActions
            _ = composer.voiceBaseline
        } onChange: {
            outerInvalidations += 1
        }

        composer.draft = "typing a message"
        composer.textOverage = 12
        composer.isInputFocused = true
        composer.focusSuspendedForActions = true
        composer.focusRequest &+= 1
        composer.dismissRequest &+= 1
        #expect(outerInvalidations == 0)

        var draftInvalidations = 0
        withObservationTracking {
            _ = composer.draft
        } onChange: {
            draftInvalidations += 1
        }
        composer.draft = "typing another keystroke"
        #expect(draftInvalidations == 1)
    }
}
