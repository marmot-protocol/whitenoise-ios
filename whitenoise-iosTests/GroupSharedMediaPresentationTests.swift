import Testing
@testable import whitenoise_ios
@testable import MarmotKit

struct GroupSharedMediaPresentationTests {
    @Test func splitsVisualMediaFromOtherFilesAndSortsNewestFirst() {
        let image = mediaRecord(
            messageID: "image-message",
            index: 0,
            mediaType: "image/jpeg",
            fileName: "photo.jpg",
            timestamp: 20
        )
        let video = mediaRecord(
            messageID: "video-message",
            index: 0,
            mediaType: "video/mp4",
            fileName: "clip.mp4",
            timestamp: 30
        )
        let document = mediaRecord(
            messageID: "document-message",
            index: 1,
            mediaType: "application/pdf",
            fileName: "notes.pdf",
            timestamp: 10
        )

        let items = GroupSharedMediaPresentation.items(from: [document, image, video])
        let visual = GroupSharedMediaPresentation.visualItems(from: items)
        let files = SharedMediaLibraryPresentation.fileItems(from: items)

        #expect(items.map(\.attachment.fileName) == ["clip.mp4", "photo.jpg", "notes.pdf"])
        #expect(visual.map(\.attachment.fileName) == ["clip.mp4", "photo.jpg"])
        #expect(files.map(\.attachment.fileName) == ["notes.pdf"])
    }

    @Test func attachmentIdentityIncludesOwningMessageAndIndex() {
        let first = mediaRecord(
            messageID: "message-a",
            index: 0,
            mediaType: "image/jpeg",
            fileName: "same.jpg",
            timestamp: 10
        )
        let second = mediaRecord(
            messageID: "message-b",
            index: 1,
            mediaType: "image/jpeg",
            fileName: "same.jpg",
            timestamp: 10
        )

        let items = GroupSharedMediaPresentation.items(from: [first, second])

        #expect(Set(items.map(\.id)).count == 2)
        #expect(Set(items.map(\.attachment.id)).count == 2)
    }

    @Test func duplicateRecordsWithoutMessageIDsRemainDistinctAndStable() {
        let record = mediaRecord(
            messageID: "",
            index: 0,
            mediaType: "image/jpeg",
            fileName: "same.jpg",
            timestamp: 10
        )

        let firstProjection = GroupSharedMediaPresentation.items(from: [record, record])
        let secondProjection = GroupSharedMediaPresentation.items(from: [record, record])

        #expect(Set(firstProjection.map(\.id)).count == 2)
        #expect(Set(firstProjection.map(\.attachment.id)).count == 2)
        #expect(firstProjection.map(\.id) == secondProjection.map(\.id))
    }
}

private func mediaRecord(
    messageID: String,
    index: UInt32,
    mediaType: String,
    fileName: String,
    timestamp: UInt64
) -> MediaRecordFfi {
    let hashSeed = String(messageID.utf8.reduce(0) { $0 &+ UInt64($1) }, radix: 16)
    let hash = String(repeating: "0", count: max(0, 64 - hashSeed.count)) + hashSeed
    return MediaRecordFfi(
        messageIdHex: messageID,
        attachmentIndex: index,
        direction: "received",
        groupIdHex: String(repeating: "ab", count: 32),
        sender: String(repeating: "cd", count: 32),
        reference: MediaAttachmentReferenceFfi(
            locators: [MediaLocatorFfi(kind: "blossom-v1", value: "https://example.com/media")],
            ciphertextSha256: String(repeating: "1", count: 64),
            plaintextSha256: hash,
            nonceHex: String(repeating: "2", count: 24),
            fileName: fileName,
            mediaType: mediaType,
            version: .v1,
            sourceEpoch: 1,
            dim: nil,
            thumbhash: nil
        ),
        caption: nil,
        recordedAt: timestamp,
        receivedAt: timestamp
    )
}

extension GroupSharedMediaPresentationTests {
    @Test func nativeHistoryKeepsCanonicalOrderAndOriginalSlots() {
        let reference = mediaRecord(messageID: "message", index: 2, mediaType: "image/jpeg",
                                    fileName: "photo.jpg", timestamp: 1).reference
        let pending = MessageMediaAttachment.displayItems(fromOutcomes: [.accepted(attachmentIndex: 2, reference: reference)],
            ownerId: "pending", messageId: "pending-local-id")
        #expect(pending.first?.localTarget == nil && pending.first?.sourceHint == nil)
        let reply = MessageMediaAttachment.displayItems(fromOutcomes: [.accepted(attachmentIndex: 2, reference: reference)],
            ownerId: "reply", messageId: "original-message", resolveMissingSource: true)
        #expect(reply.first?.sourceHint == AttachmentSourceHint(messageID: "original-message", slot: 2))
        let newest = AttachmentEntryFfi(messageIdHex: "newest", sourceMessageIdHex: "original-source",
            sender: "sender", timelineAt: 1, receivedAt: 90, sourceEpoch: nil, category: .image, role: .shared,
            attachment: .accepted(attachmentIndex: 2, reference: reference))
        let older = AttachmentEntryFfi(messageIdHex: "older", sourceMessageIdHex: "older-source",
            sender: "sender", timelineAt: 50, receivedAt: 2, sourceEpoch: 1, category: .image, role: .shared,
            attachment: .accepted(attachmentIndex: 7, reference: reference))
        let items = GroupSharedMediaPresentation.items(entries: [newest, older])
        #expect(items.map(\.id) == ["newest:2", "older:7"])
        #expect(items.map(\.timestamp) == [1, 50])
        #expect(items[0].attachment.localTarget == AttachmentLocalTargetFfi(
            messageIdHex: "newest", sourceMessageIdHex: "original-source", attachmentIndex: 2))
        var replacement = newest
        replacement.attachment = .accepted(attachmentIndex: 2,
            reference: mediaRecord(messageID: "different-content", index: 2, mediaType: "image/jpeg",
                                   fileName: "updated.jpg", timestamp: 99).reference)
        #expect(GroupSharedMediaPresentation.items(entries: [replacement]).first?.id == items[0].id)
    }

    @Test func customEmojiArtworkStaysOutOfTheGalleryWithoutStoppingPaging() {
        let reference = mediaRecord(messageID: "message", index: 0, mediaType: "image/png",
                                    fileName: "emoji.png", timestamp: 1).reference
        let emoji = AttachmentEntryFfi(messageIdHex: "emoji-message", sourceMessageIdHex: "emoji-message",
            sender: "sender", timelineAt: 1, receivedAt: 1, sourceEpoch: nil, category: .image, role: .inlineEmoji,
            attachment: .accepted(attachmentIndex: 0, reference: reference))
        var photo = emoji
        photo.messageIdHex = "photo-message"
        photo.role = .shared
        photo.attachment = .accepted(attachmentIndex: 3, reference: reference)

        #expect(GroupSharedMediaPresentation.galleryEntries([emoji, photo]).map(\.messageIdHex) == ["photo-message"])
        // The original slot survives filtering; slots are never renumbered.
        #expect(GroupSharedMediaPresentation.items(entries: [emoji, photo]).map(\.id) == ["photo-message:3"])
        #expect(GroupSharedMediaPresentation.items(entries: [emoji]).isEmpty)

        #expect(GroupSharedMediaPresentation.shouldReadPastFilteredPage(galleryEntryCount: 0, hasMore: true))
        #expect(!GroupSharedMediaPresentation.shouldReadPastFilteredPage(galleryEntryCount: 0, hasMore: false))
        #expect(!GroupSharedMediaPresentation.shouldReadPastFilteredPage(galleryEntryCount: 1, hasMore: true))
    }

    @Test func sectionContentCoversSingleTypeMixedVisualAndAuthoritativeEmptyMatrix() {
        let photo = GroupSharedMediaPresentation.items(from: [
            mediaRecord(messageID: "photo", index: 0, mediaType: "image/jpeg", fileName: "photo.jpg", timestamp: 40)
        ])
        let video = GroupSharedMediaPresentation.items(from: [
            mediaRecord(messageID: "video", index: 0, mediaType: "video/mp4", fileName: "clip.mp4", timestamp: 30)
        ])
        let voiceItems = GroupSharedMediaPresentation.items(from: [
            mediaRecord(messageID: "voice-1", index: 0, mediaType: "audio/ogg", fileName: "note1.ogg", timestamp: 20),
            mediaRecord(messageID: "voice-2", index: 0, mediaType: "audio/m4a", fileName: "note2.m4a", timestamp: 19),
            mediaRecord(messageID: "voice-3", index: 0, mediaType: "audio/mp4", fileName: "note3.m4a", timestamp: 18)
        ])
        let fileItems = GroupSharedMediaPresentation.items(from: [
            mediaRecord(messageID: "doc-1", index: 0, mediaType: "application/pdf", fileName: "spec.pdf", timestamp: 15),
            mediaRecord(messageID: "doc-2", index: 0, mediaType: "text/plain", fileName: "notes.txt", timestamp: 14)
        ])

        // Single non-visual type with complete history and zero links.
        #expect(GroupSharedMediaPresentation.sectionContent(
            items: voiceItems,
            hasMoreAttachments: false,
            authoritativeLinkCount: 0
        ) == .fallback(.voice(count: 3)))
        #expect(GroupSharedMediaPresentation.sectionContent(
            items: fileItems,
            hasMoreAttachments: false,
            authoritativeLinkCount: 0
        ) == .fallback(.files(count: 2)))
        #expect(GroupSharedMediaPresentation.sectionContent(
            items: [],
            hasMoreAttachments: false,
            authoritativeLinkCount: 5
        ) == .fallback(.links(count: 5)))

        // Visual media (photos or videos-only) keeps the preview strip + generic row.
        #expect(GroupSharedMediaPresentation.sectionContent(
            items: video,
            hasMoreAttachments: false,
            authoritativeLinkCount: 0
        ) == .previewStrip(video))
        #expect(GroupSharedMediaPresentation.sectionContent(
            items: photo + voiceItems,
            hasMoreAttachments: false,
            authoritativeLinkCount: 0
        ) == .previewStrip(photo))

        // Mixed non-visual types keep the generic row.
        #expect(GroupSharedMediaPresentation.sectionContent(
            items: voiceItems + fileItems,
            hasMoreAttachments: false,
            authoritativeLinkCount: 0
        ) == .fallback(.generic))
        #expect(GroupSharedMediaPresentation.sectionContent(
            items: voiceItems,
            hasMoreAttachments: false,
            authoritativeLinkCount: 2
        ) == .fallback(.generic))
        #expect(GroupSharedMediaPresentation.sectionContent(
            items: fileItems,
            hasMoreAttachments: false,
            authoritativeLinkCount: 1
        ) == .fallback(.generic))

        // Authoritatively empty hides the section.
        #expect(GroupSharedMediaPresentation.sectionContent(
            items: [],
            hasMoreAttachments: false,
            authoritativeLinkCount: 0
        ) == .hidden)

        // Partial attachment pages or truncated/failed link scans never miscount or hide.
        #expect(GroupSharedMediaPresentation.sectionContent(
            items: [],
            hasMoreAttachments: true,
            authoritativeLinkCount: 0
        ) == .fallback(.generic))
        #expect(GroupSharedMediaPresentation.sectionContent(
            items: voiceItems,
            hasMoreAttachments: true,
            authoritativeLinkCount: 0
        ) == .fallback(.generic))
        #expect(GroupSharedMediaPresentation.sectionContent(
            items: [],
            hasMoreAttachments: false,
            authoritativeLinkCount: nil
        ) == .fallback(.generic))
        #expect(GroupSharedMediaPresentation.sectionContent(
            items: voiceItems,
            hasMoreAttachments: false,
            authoritativeLinkCount: nil
        ) == .fallback(.generic))
    }

    @Test func needsLinkScanSkipsVisualPartialAndAlreadyMixedHistory() {
        let photo = GroupSharedMediaPresentation.items(from: [
            mediaRecord(messageID: "photo", index: 0, mediaType: "image/jpeg", fileName: "photo.jpg", timestamp: 20)
        ])
        let voice = GroupSharedMediaPresentation.items(from: [
            mediaRecord(messageID: "voice", index: 0, mediaType: "audio/m4a", fileName: "note.m4a", timestamp: 15)
        ])
        let file = GroupSharedMediaPresentation.items(from: [
            mediaRecord(messageID: "file", index: 0, mediaType: "application/pdf", fileName: "doc.pdf", timestamp: 10)
        ])

        #expect(GroupSharedMediaPresentation.needsLinkScan(items: [], hasMoreAttachments: false))
        #expect(GroupSharedMediaPresentation.needsLinkScan(items: voice, hasMoreAttachments: false))
        #expect(GroupSharedMediaPresentation.needsLinkScan(items: file, hasMoreAttachments: false))
        #expect(!GroupSharedMediaPresentation.needsLinkScan(items: [], hasMoreAttachments: true))
        #expect(!GroupSharedMediaPresentation.needsLinkScan(items: photo, hasMoreAttachments: false))
        #expect(!GroupSharedMediaPresentation.needsLinkScan(items: voice + file, hasMoreAttachments: false))
    }

    @Test @MainActor func fallbackRowTargetsMatchingCategoryAndLocalizedPlural() {
        let voice = GroupSharedMediaPresentation.FallbackRow.voice(count: 1)
        let voices = GroupSharedMediaPresentation.FallbackRow.voice(count: 3)
        let file = GroupSharedMediaPresentation.FallbackRow.files(count: 1)
        let files = GroupSharedMediaPresentation.FallbackRow.files(count: 4)
        let link = GroupSharedMediaPresentation.FallbackRow.links(count: 1)
        let links = GroupSharedMediaPresentation.FallbackRow.links(count: 5)
        let generic = GroupSharedMediaPresentation.FallbackRow.generic

        #expect(voice.category == .voice)
        #expect(file.category == .files)
        #expect(link.category == .links)
        #expect(generic.category == .media)

        #expect(!voice.title.isEmpty && voice.title != voices.title)
        #expect(!file.title.isEmpty && file.title != files.title)
        #expect(!link.title.isEmpty && link.title != links.title)
        #expect(!generic.title.isEmpty)
    }

    @Test func projectionUpdateInvalidatesLinkSummaryOnlyForRelevantAccountGroupAndContentChanges() {
        let accountID = String(repeating: "aa", count: 32)
        let otherAccountID = String(repeating: "bb", count: 32)
        let groupID = String(repeating: "ab", count: 32)
        let otherGroupID = String(repeating: "cd", count: 32)

        func makeUpdate(
            accountIdHex: String = accountID,
            groupIdHex: String = groupID,
            changes: [TimelineMessageChangeFfi]
        ) -> RuntimeProjectionUpdateFfi {
            RuntimeProjectionUpdateFfi(
                accountIdHex: accountIdHex,
                accountLabel: "account-1",
                update: TimelineProjectionUpdateFfi(
                    groupIdHex: groupIdHex,
                    messages: [],
                    changes: changes,
                    chatListRow: nil,
                    chatListTrigger: .newLastMessage
                )
            )
        }

        let linkMessage = timelineRecord(
            messageIdHex: "m-link", groupIdHex: groupID, plaintext: "See https://example.com", timelineAt: 100
        )
        let plainMessage = timelineRecord(
            messageIdHex: "m-plain", groupIdHex: groupID, plaintext: "No links here", timelineAt: 101
        )
        let deletedMessage = timelineRecord(
            messageIdHex: "m-del", groupIdHex: groupID, plaintext: "", timelineAt: 102, deleted: true
        )

        // New link message invalidates; plain non-link new message does not.
        #expect(GroupSharedMediaPresentation.invalidatesLinkSummary(
            makeUpdate(changes: [.upsert(trigger: .newMessage, message: linkMessage)]),
            accountIdHex: accountID,
            groupIdHex: groupID
        ))
        #expect(!GroupSharedMediaPresentation.invalidatesLinkSummary(
            makeUpdate(changes: [.upsert(trigger: .newMessage, message: plainMessage)]),
            accountIdHex: accountID,
            groupIdHex: groupID
        ))

        // Edits, deletions, and removals/prunes invalidate because they can remove existing links.
        #expect(GroupSharedMediaPresentation.invalidatesLinkSummary(
            makeUpdate(changes: [.upsert(trigger: .messageEditedOrReprojected, message: plainMessage)]),
            accountIdHex: accountID,
            groupIdHex: groupID
        ))
        #expect(GroupSharedMediaPresentation.invalidatesLinkSummary(
            makeUpdate(changes: [.upsert(trigger: .messageDeleted, message: deletedMessage)]),
            accountIdHex: accountID,
            groupIdHex: groupID
        ))
        #expect(GroupSharedMediaPresentation.invalidatesLinkSummary(
            makeUpdate(changes: [.remove(messageIdHex: "m-link", reason: .pruned)]),
            accountIdHex: accountID,
            groupIdHex: groupID
        ))

        // Reactions, delivery/receipts, other groups, and other accounts are ignored.
        #expect(!GroupSharedMediaPresentation.invalidatesLinkSummary(
            makeUpdate(changes: [.upsert(trigger: .reactionAdded, message: linkMessage)]),
            accountIdHex: accountID,
            groupIdHex: groupID
        ))
        #expect(!GroupSharedMediaPresentation.invalidatesLinkSummary(
            makeUpdate(changes: [.upsert(trigger: .receiptChanged, message: linkMessage)]),
            accountIdHex: accountID,
            groupIdHex: groupID
        ))
        #expect(!GroupSharedMediaPresentation.invalidatesLinkSummary(
            makeUpdate(groupIdHex: otherGroupID, changes: [.upsert(trigger: .newMessage, message: linkMessage)]),
            accountIdHex: accountID,
            groupIdHex: groupID
        ))
        #expect(!GroupSharedMediaPresentation.invalidatesLinkSummary(
            makeUpdate(accountIdHex: otherAccountID, changes: [.upsert(trigger: .newMessage, message: linkMessage)]),
            accountIdHex: accountID,
            groupIdHex: groupID
        ))

        // Bare www. links also invalidate Group Info's link summary.
        let wwwMessage = timelineRecord(messageIdHex: "m-www", plaintext: "See www.example.com/guide", timelineAt: 15)
        #expect(GroupSharedMediaPresentation.invalidatesLinkSummary(
            makeUpdate(changes: [.upsert(trigger: .newMessage, message: wwwMessage)]),
            accountIdHex: accountID,
            groupIdHex: groupID
        ))
    }
}
