import Foundation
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
