import MarmotKit
import Testing
@testable import whitenoise_ios

@MainActor
struct GroupChangeNoticeTests {
    private func quarantine(
        _ reason: AppGroupHydrationQuarantineReasonFfi,
        account: String = "account",
        group: String = "group"
    ) -> MarmotEventFfi {
        .groupEvent(accountIdHex: account, accountLabel: "private profile", groupIdHex: group,
                    event: .groupHydrationQuarantined(reason: reason))
    }

    /// Restarting is the only way out of a failed rewind restore. For the other
    /// reasons the chat itself offers Retry.
    @Test func aSetAsideChatSaysWhetherToRestartOrRetry() {
        let restart = GroupChangeNotice.toast(for: quarantine(.rewindRestoreFailed))
        #expect(restart?.style == .warning)
        #expect(restart?.message?.isEmpty == false)
        for reason in [AppGroupHydrationQuarantineReasonFfi.openMlsLoadFailed, .openMlsGroupMissing,
                       .memberValidationFailed, .groupRecordLoadFailed, .pendingCommitRecoveryFailed] {
            let retry = GroupChangeNotice.toast(for: quarantine(reason))
            #expect(retry?.style == .warning)
            #expect(retry?.message?.isEmpty == false)
            #expect(retry?.title != restart?.title)
        }
    }

    @Test func chatsAlreadySetAsideAtLaunchBecomeNotices() {
        let alice = accountSummary("Alice", byte: "aa")
        let events = GroupChangeNotice.setAsideEvents(account: alice, quarantined: [
            AppQuarantinedGroupFfi(groupIdHex: "stuck", reason: .rewindRestoreFailed),
            AppQuarantinedGroupFfi(groupIdHex: "other", reason: .openMlsLoadFailed),
        ])
        #expect(events == [("stuck", .rewindRestoreFailed), ("other", .openMlsLoadFailed)].map { groupIdHex, reason in
            .groupEvent(accountIdHex: alice.accountIdHex, accountLabel: alice.label, groupIdHex: groupIdHex,
                        event: .groupHydrationQuarantined(reason: reason))
        })
    }

    /// MDK keeps given-up changes until they're acknowledged; launch raises the
    /// newest the same way as the live event, and the rest wait their turn.
    @Test func theNewestRetainedUndeliveredChangeIsRaisedAtLaunch() {
        let alice = accountSummary("Alice", byte: "aa")
        func record(_ commit: String, at: UInt64) -> GroupChangeNotDeliveredFfi {
            GroupChangeNotDeliveredFfi(groupIdHex: "group", commitIdHex: commit, queuedIntentIdHex: nil,
                                       intentKind: "invite", reason: "not_delivered", at: at)
        }
        let event = GroupChangeNotice.retainedNotDeliveredEvent(
            account: alice, records: [record("old", at: 1), record("new", at: 5), record("mid", at: 3)]
        )
        #expect(event == .groupEvent(
            accountIdHex: alice.accountIdHex, accountLabel: alice.label, groupIdHex: "group",
            event: .groupChangeNotDelivered(commitIdHex: "new", intentKind: "invite", reason: "not_delivered")
        ))
        #expect(event.flatMap(GroupChangeNotice.toast(for:)) != nil)
        #expect(GroupChangeNotice.retainedNotDeliveredEvent(account: alice, records: []) == nil)
    }

    @Test(arguments: [AppGroupHydrationQuarantineReasonFfi.rewindRestoreFailed, .openMlsLoadFailed])
    func eachAccountsSetAsideChatIsAnnouncedOnce(reason: AppGroupHydrationQuarantineReasonFfi) {
        var announcements = RefusedIntentAnnouncements()
        let admitted = [
            announcements.admit(quarantine(reason, account: "alice", group: "a")),
            announcements.admit(quarantine(reason, account: "alice", group: "a")),
            announcements.admit(quarantine(reason, account: "alice", group: "b")),
            announcements.admit(quarantine(reason, account: "bob", group: "a")),
            announcements.admit(quarantine(reason, account: "bob", group: "a")),
        ]
        #expect(admitted == [true, false, true, true, false])
    }

    @Test func aSetAsideChatIsAnnouncedAgainOnlyWhenTheAdviceChanges() {
        var announcements = RefusedIntentAnnouncements()
        let admitted = [
            announcements.admit(quarantine(.openMlsLoadFailed)),
            announcements.admit(quarantine(.pendingCommitRecoveryFailed)),
            announcements.admit(quarantine(.rewindRestoreFailed)),
        ]
        #expect(admitted == [true, false, true])
    }

    private func event(kind: String = "group_profile", outcome: String) -> MarmotEventFfi {
        .groupChangeSuperseded(accountIdHex: "account", accountLabel: "private profile",
                               groupIdHex: "group", commitIdHex: "commit", kind: kind,
                               outcome: outcome, reason: "private backend detail")
    }

    @Test func automaticReissueNeedsNoNotice() {
        #expect(GroupChangeNotice.toast(for: event(outcome: "reissued")) == nil)
    }

    @Test(arguments: ["conflict", "already_satisfied", "reinvite_required", "abandoned", "not_member", "future_outcome"])
    func unresolvedChangesSurfaceWithoutBackendDetails(outcome: String) throws {
        let toast = try #require(GroupChangeNotice.toast(for: event(outcome: outcome)))
        #expect(toast.style == .warning)
        #expect(toast.message?.isEmpty == false)
        #expect(!toast.title.contains("private"))
        #expect(toast.message?.contains("private") == false)
        #expect(toast.diagnostic == nil)
    }

    @Test func recoveryInstructionsDistinguishInvitationsAndRemovals() {
        let invitation = GroupChangeNotice.toast(for: event(kind: "invite", outcome: "reinvite_required"))
        let removal = GroupChangeNotice.toast(for: event(kind: "remove_members", outcome: "conflict"))
        #expect(invitation?.message != removal?.message)
    }

    private func refusal(
        id: String = "intent",
        kind: String,
        reason: String,
        artifact: OversizedArtifactFfi? = nil,
        sizeClass: EventSizeClassFfi? = nil
    ) -> MarmotEventFfi {
        .groupEvent(accountIdHex: "account", accountLabel: "private profile", groupIdHex: "group",
                    event: .queuedIntentRefused(intentIdHex: id, intentKind: kind, reason: reason,
                                                artifact: artifact, sizeClass: sizeClass))
    }

    @Test func oversizedQueuedChangesSayWhichRelaysRefusedThem() {
        let generic = GroupChangeNotice.toast(for: refusal(kind: "invite", reason: "future_reason"))
        let commit = GroupChangeNotice.toast(
            for: refusal(kind: "remove_members", reason: "event_too_large", artifact: .commit, sizeClass: .over4Mib))
        let welcome = GroupChangeNotice.toast(
            for: refusal(kind: "invite", reason: "event_too_large", artifact: .welcome, sizeClass: .from2To4Mib))
        let unspecified = GroupChangeNotice.toast(for: refusal(kind: "invite", reason: "event_too_large"))
        #expect(commit?.message == UserFacingError.eventTooLargeMessage(.commit))
        #expect(welcome?.message == UserFacingError.eventTooLargeMessage(.welcome))
        #expect(unspecified?.message == commit?.message)
        #expect(Set([generic?.message, commit?.message, welcome?.message]).count == 3)
    }

    @Test(arguments: ["invite", "remove_members", "update_group_data", "leave", "disband", "app_message", "future_kind"])
    func droppedQueuedChangesAlwaysTellTheUser(kind: String) throws {
        let toast = try #require(GroupChangeNotice.toast(for: refusal(kind: kind, reason: "future_reason")))
        #expect(toast.style == .warning)
        #expect(toast.message?.isEmpty == false)
        #expect(!toast.title.contains("private"))
        #expect(toast.message?.contains("future_reason") == false)
        #expect(toast.diagnostic == nil)
    }

    @Test func droppedChangesNameWhatWasLostAndWhy() {
        let invite = GroupChangeNotice.toast(for: refusal(kind: "invite", reason: "not_group_admin"))
        let removal = GroupChangeNotice.toast(for: refusal(kind: "remove_members", reason: "not_group_admin"))
        let notMember = GroupChangeNotice.toast(for: refusal(kind: "invite", reason: "not_a_member"))
        #expect(invite?.title != removal?.title)
        #expect(invite?.message == removal?.message)
        #expect(invite?.message != notMember?.message)
    }

    /// Trying again can't help while the new member is in the chat.
    @Test func aSecretAnswerDroppedForANewMemberPointsToTheTerminal() {
        let toast = GroupChangeNotice.toast(for: refusal(kind: "app_message", reason: "app_message_new_members"))
        #expect(toast?.title == GroupChangeNotice.secretAnswerNotSent.title)
        #expect(toast?.message == GroupChangeNotice.secretAnswerNotSent.message)
    }

    private func notDelivered(commit: String = "commit", kind: String, reason: String) -> MarmotEventFfi {
        .groupEvent(accountIdHex: "account", accountLabel: "private profile", groupIdHex: "group",
                    event: .groupChangeNotDelivered(commitIdHex: commit, intentKind: kind, reason: reason))
    }

    /// A change MDK gave up after its call returned is reported like a dropped
    /// queued change, with each reason worded on its own.
    @Test func changesMDKGaveUpTellTheUserWhy() throws {
        let reasons = ["not_delivered", "event_too_large", "refused"]
        let messages = try reasons.map { reason in
            let toast = try #require(GroupChangeNotice.toast(for: notDelivered(kind: "update_group_data", reason: reason)))
            #expect(toast.style == .warning)
            #expect(toast.title == GroupChangeNotice.refusedIntentToast(intentKind: "update_group_data", reason: reason).title)
            return toast.message
        }
        #expect(Set(messages).count == reasons.count)
        #expect(messages[1] == UserFacingError.eventTooLargeMessage(.commit))
    }

    @Test func eachChangeMDKGaveUpIsAnnouncedOnce() {
        var announcements = RefusedIntentAnnouncements()
        let admitted = [
            announcements.admit(notDelivered(commit: "a", kind: "invite", reason: "refused")),
            announcements.admit(notDelivered(commit: "a", kind: "invite", reason: "refused")),
            announcements.admit(notDelivered(commit: "b", kind: "invite", reason: "refused")),
        ]
        #expect(admitted == [true, false, true])
    }

    @Test func eachDroppedChangeIsAnnouncedOnce() {
        var announcements = RefusedIntentAnnouncements()
        let admitted = [
            announcements.admit(refusal(id: "a", kind: "invite", reason: "not_group_admin")),
            announcements.admit(refusal(id: "a", kind: "invite", reason: "not_group_admin")),
            announcements.admit(refusal(id: "b", kind: "invite", reason: "not_group_admin")),
            announcements.admit(event(outcome: "conflict")),
            announcements.admit(event(outcome: "conflict")),
        ]
        #expect(admitted == [true, false, true, true, true])
    }

    @Test func announcementMemoryStaysBounded() {
        var announcements = RefusedIntentAnnouncements()
        var firstPass: [Bool] = []
        for index in 0..<200 {
            firstPass.append(announcements.admit(refusal(id: "intent-\(index)", kind: "invite", reason: "x")))
        }
        #expect(firstPass.allSatisfy { $0 })
        // The oldest ids age out rather than growing without limit.
        let oldest = announcements.admit(refusal(id: "intent-0", kind: "invite", reason: "x"))
        let newest = announcements.admit(refusal(id: "intent-199", kind: "invite", reason: "x"))
        #expect(oldest)
        #expect(!newest)
    }
}
