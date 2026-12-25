import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

@Suite("Peer PQ Key Alerts & ReInit")
struct PeerPqKeyAlertTests {
    @Test func filtersAlertsByPeerAndGroupIncludingKeyPackageAlertsForMembers() {
        let alice = hex("aa")
        let bob = hex("bb")
        let groupA = hex("11")
        let groupB = hex("22")

        let kpAlert = PeerPqKeyAlertFfi(
            accountIdHex: alice,
            observedPqKeyHashHex: hex("33"),
            pinnedPqKeyHashHex: hex("44"),
            groupIdHex: nil,
            leafIndex: nil,
            source: .keyPackage,
            firstSeenAt: 1_700_000_000
        )
        let welcomeAlert = PeerPqKeyAlertFfi(
            accountIdHex: bob,
            observedPqKeyHashHex: nil,
            pinnedPqKeyHashHex: hex("55"),
            groupIdHex: groupA,
            leafIndex: 1,
            source: .welcome,
            firstSeenAt: 1_700_000_010
        )
        let commitAlert = PeerPqKeyAlertFfi(
            accountIdHex: alice,
            observedPqKeyHashHex: hex("66"),
            pinnedPqKeyHashHex: hex("44"),
            groupIdHex: groupB,
            leafIndex: 2,
            source: .commit,
            firstSeenAt: 1_700_000_020
        )
        let all = [kpAlert, welcomeAlert, commitAlert]

        #expect(PeerPqKeyAlertPresentation.alerts(in: all, forPeerAccountIdHex: alice.uppercased()).count == 2)
        #expect(PeerPqKeyAlertPresentation.alerts(in: all, forPeerAccountIdHex: bob).count == 1)

        // Group A sees Bob's Welcome alert plus Alice's KeyPackage alert when Alice is a member.
        let groupAAlerts = PeerPqKeyAlertPresentation.alerts(
            in: all,
            forGroupIdHex: groupA,
            memberAccountIds: [alice]
        )
        #expect(groupAAlerts.count == 2)

        #expect(PeerPqKeyAlertPresentation.message(for: welcomeAlert, peerName: "Bob")
            .localizedCaseInsensitiveContains("invitation"))
        #expect(PeerPqKeyAlertPresentation.confirmActionTitle(for: welcomeAlert)
            != PeerPqKeyAlertPresentation.confirmActionTitle(for: kpAlert))
        #expect(PeerPqKeyAlertPresentation.shortKeyFingerprint(kpAlert.observedPqKeyHashHex) != nil)
        #expect(PeerPqKeyAlertPresentation.shortKeyFingerprint(nil) == nil)
    }

    @Test func groupReinitializedSystemEventRendersUpgradeNotice() {
        let event = GroupSystemEventFfi(
            provenance: .authenticatedGroupState,
            actorDisplayName: nil,
            subjectDisplayName: nil,
            systemType: "group_reinitialized",
            text: "",
            actorAccountIdHex: nil,
            subjectAccountIdHex: nil,
            name: nil,
            oldName: nil,
            oldRetentionSeconds: nil,
            newRetentionSeconds: nil
        )
        let rendered = GroupSystemEventPresentation.displayText(
            projected: event,
            sender: "",
            currentAccountIdHex: hex("11"),
            displayName: { $0 }
        )
        #expect(rendered == "This chat was upgraded to quantum-safe encryption")
    }

    @Test func chatMuteStoreMigratesPreferencesAcrossReInitSuccessor() throws {
        let suiteName = "PeerPqKeyAlertTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let account = hex("11")
        let oldGroup = hex("aa")
        let newGroup = hex("bb")
        ChatMuteStore.setNotifyMode(.mentionsOnly, accountIdHex: account, groupIdHex: oldGroup, defaults: defaults)

        ChatMuteStore.migrateGroup(accountIdHex: account, from: oldGroup, to: newGroup, defaults: defaults)

        let snapshot = ChatMuteStore.notifyModeSnapshot(defaults: defaults)
        #expect(ChatMuteStore.notifyMode(accountIdHex: account, groupIdHex: newGroup, in: snapshot) == .mentionsOnly)
        #expect(ChatMuteStore.notifyMode(accountIdHex: account, groupIdHex: oldGroup, in: snapshot) == .all)
    }

    @Test func aGroupIsReadOnlyIfItsNotificationSettingsHaveToMove() async throws {
        let suiteName = "PeerPqKeyAlertTests.follow.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let account = hex("11")
        /// Of the row, and of the group.
        var reads = [0, 0]
        /// MDK answers with the old group until its replacement has joined.
        func change(_ row: ChatListRowFfi?, _ record: AppGroupRecordFfi) async {
            await ChatMuteStore.followReplacement(
                accountIdHex: account, groupIdHex: hex("aa"), defaults: defaults,
                listRow: { reads[0] += 1; return row },
                group: { reads[1] += 1; return record })
        }
        func mode(_ group: String) -> ChatNotifyMode {
            ChatMuteStore.notifyMode(
                accountIdHex: account, groupIdHex: hex(group), in: ChatMuteStore.notifyModeSnapshot(defaults: defaults))
        }
        func row(_ group: String, _ state: GroupLifecycleStateFfi) -> ChatListRowFfi {
            var row = chatListRow(groupIdHex: hex(group), title: "Chat")
            row.lifecycleState = state
            return row
        }
        let current = group(name: "Old", id: hex("aa"))
        let replaced = group(name: "Old", id: hex("aa"), reinitialized: true, successorGroupIdHex: hex("bb"))
        let replacement = group(name: "New", id: hex("bb"))

        await change(row("aa", .reinitialized), replaced)
        #expect(reads == [0, 0])

        let settings: [(ChatNotifyMode, () -> Void)] = [
            (.nothing, {
                ChatMuteStore.setNotifyMode(.nothing, accountIdHex: account, groupIdHex: hex("aa"), defaults: defaults)
            }),
            (.mentionsOnly, {
                ChatMuteStore.setNotifyMode(.mentionsOnly, accountIdHex: account, groupIdHex: hex("aa"), defaults: defaults)
            }),
            // A timed mute.
            (.nothing, {
                ChatMuteStore.setTimedMute(
                    until: .now + 3_600, accountIdHex: account, groupIdHex: hex("aa"), defaults: defaults)
            }),
        ]
        for (expected, set) in settings {
            ChatMuteStore.clearAll(accountIdHex: account, defaults: defaults)
            set()
            reads = [0, 0]
            await change(row("aa", .stable), current)
            await change(row("aa", .stable), current)
            #expect(reads == [2, 0])
            #expect(mode("bb") == .all)

            await change(row("aa", .reinitialized), replaced)
            #expect(reads == [3, 1])
            #expect(mode("aa") == expected && mode("bb") == expected)

            await change(row("bb", .stable), replacement)
            #expect(mode("aa") == .all && mode("bb") == expected)
        }

        // Without a row, the group itself has to answer.
        ChatMuteStore.setNotifyMode(.nothing, accountIdHex: account, groupIdHex: hex("aa"), defaults: defaults)
        reads = [0, 0]
        await change(nil, current)
        #expect(reads == [1, 1])
    }

    @Test func newMarmotKitErrorsHaveActionableUserFacingMessages() {
        let disbanding = UserFacingError.message(for: MarmotKitError.GroupDisbanding(groupIdHex: hex("11")))
        #expect(disbanding.localizedCaseInsensitiveContains("try"))

        let unconfirmed = UserFacingError.message(for: MarmotKitError.PeerPqKeyUnconfirmed)
        #expect(unconfirmed.localizedCaseInsensitiveContains("confirm"))

        let unanswered = UserFacingError.message(for: MarmotKitError.ExternalSignerUnanswered(account: hex("11")))
        #expect(unanswered.localizedCaseInsensitiveContains("signer"))
    }

    @Test func alertMutationRequiresMatchingAccountRuntimeAndPresentAlert() {
        let alert = PeerPqKeyAlertFfi(
            accountIdHex: hex("aa"),
            observedPqKeyHashHex: hex("33"),
            pinnedPqKeyHashHex: hex("44"),
            groupIdHex: nil,
            leafIndex: nil,
            source: .keyPackage,
            firstSeenAt: 1_700_000_000
        )
        #expect(PeerPqKeyAlertStore.canMutate(
            alert: alert,
            in: [alert],
            capturedAccountRef: "acct-1",
            capturedRuntimeGeneration: 2,
            activeAccountRef: "acct-1",
            currentRuntimeGeneration: 2,
            canUseLiveRuntime: true
        ))
        // Rejects after account switch.
        #expect(!PeerPqKeyAlertStore.canMutate(
            alert: alert,
            in: [alert],
            capturedAccountRef: "acct-1",
            capturedRuntimeGeneration: 2,
            activeAccountRef: "acct-2",
            currentRuntimeGeneration: 2,
            canUseLiveRuntime: true
        ))
        // Rejects stale alert not in current list.
        #expect(!PeerPqKeyAlertStore.canMutate(
            alert: alert,
            in: [],
            capturedAccountRef: "acct-1",
            capturedRuntimeGeneration: 2,
            activeAccountRef: "acct-1",
            currentRuntimeGeneration: 2,
            canUseLiveRuntime: true
        ))
    }

    @Test @MainActor func navigationStateEndsViewingAfterReInitSuccessorFollow() throws {
        let nav = NavigationState()
        let oldGroup = hex("aa")
        let newGroup = hex("bb")
        let token = try #require(nav.beginViewingChat(groupIdHex: oldGroup, activeAccountRef: "acct-1"))
        nav.followReinitializedChat(from: oldGroup, to: newGroup)
        #expect(nav.visibleChat?.groupIdHex == newGroup)

        // Ending with the original route token clears the followed successor too.
        nav.endViewingChat(token)
        #expect(nav.visibleChat == nil)
    }

    @Test func chatMuteStoreEarlyCopyPreservesOldKeyAndExistingSuccessorPreference() throws {
        let suiteName = "PeerPqKeyAlertTests.copy.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let account = hex("11")
        let oldGroup = hex("aa")
        let newGroup = hex("bb")
        ChatMuteStore.setNotifyMode(.nothing, accountIdHex: account, groupIdHex: oldGroup, defaults: defaults)

        ChatMuteStore.copyGroup(accountIdHex: account, from: oldGroup, to: newGroup, defaults: defaults)

        let snapshot = ChatMuteStore.notifyModeSnapshot(defaults: defaults)
        #expect(ChatMuteStore.notifyMode(accountIdHex: account, groupIdHex: oldGroup, in: snapshot) == .nothing)
        #expect(ChatMuteStore.notifyMode(accountIdHex: account, groupIdHex: newGroup, in: snapshot) == .nothing)
    }
}
