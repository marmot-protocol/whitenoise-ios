import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

@Suite("Peer PQ Key Alerts & ReInit")
struct PeerPqKeyAlertTests {
    @Test func filtersAlertsByPeerAndKeepsKeyPackageAlertsOutOfConversations() {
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
        let malformedKpAlertWithGroup = PeerPqKeyAlertFfi(
            accountIdHex: alice,
            observedPqKeyHashHex: nil,
            pinnedPqKeyHashHex: hex("44"),
            groupIdHex: groupA,
            leafIndex: nil,
            source: .keyPackage,
            firstSeenAt: 1_700_000_005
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
        let malformedCommitWithBlankGroup = PeerPqKeyAlertFfi(
            accountIdHex: bob,
            observedPqKeyHashHex: hex("77"),
            pinnedPqKeyHashHex: hex("55"),
            groupIdHex: "   ",
            leafIndex: 3,
            source: .commit,
            firstSeenAt: 1_700_000_030
        )
        let all = [kpAlert, malformedKpAlertWithGroup, welcomeAlert, commitAlert, malformedCommitWithBlankGroup]

        // Contact profiles still show every alert for that peer, including invite-only .keyPackage alerts.
        let aliceProfileAlerts = PeerPqKeyAlertPresentation.alerts(in: all, forPeerAccountIdHex: alice.uppercased())
        #expect(aliceProfileAlerts == [kpAlert, malformedKpAlertWithGroup, commitAlert])
        let bobProfileAlerts = PeerPqKeyAlertPresentation.alerts(in: all, forPeerAccountIdHex: bob)
        #expect(bobProfileAlerts == [welcomeAlert, malformedCommitWithBlankGroup])
        #expect(PeerPqKeyAlertPresentation.alerts(in: all, forPeerAccountIdHex: "  ").isEmpty)

        // Group A sees only Bob's Welcome alert — never Alice's .keyPackage alerts or Group B's Commit alert.
        let groupAAlerts = PeerPqKeyAlertPresentation.alerts(
            in: all,
            forGroupIdHex: " \(groupA.uppercased()) "
        )
        #expect(groupAAlerts == [welcomeAlert])

        // Group B sees only Alice's Commit alert for Group B.
        let groupBAlerts = PeerPqKeyAlertPresentation.alerts(
            in: all,
            forGroupIdHex: groupB
        )
        #expect(groupBAlerts == [commitAlert])

        // An unrelated direct chat or group sees no alerts at all, even when a contact has a .keyPackage alert.
        #expect(PeerPqKeyAlertPresentation.alerts(in: all, forGroupIdHex: hex("99")).isEmpty)
        // Blank/whitespace group IDs never match malformed blank-group alerts.
        #expect(PeerPqKeyAlertPresentation.alerts(in: all, forGroupIdHex: "").isEmpty)
        #expect(PeerPqKeyAlertPresentation.alerts(in: all, forGroupIdHex: "   ").isEmpty)

        #expect(PeerPqKeyAlertPresentation.message(for: welcomeAlert, peerName: "Bob")
            .localizedCaseInsensitiveContains("invitation"))
        #expect(PeerPqKeyAlertPresentation.confirmActionTitle(for: welcomeAlert)
            != PeerPqKeyAlertPresentation.confirmActionTitle(for: kpAlert))
        #expect(PeerPqKeyAlertPresentation.shortKeyFingerprint(kpAlert.observedPqKeyHashHex) != nil)
        #expect(PeerPqKeyAlertPresentation.shortKeyFingerprint(nil) == nil)
    }

    @Test func securityAlertStringsTranslateInNonEnglishLocales() {
        let nonEnglishLocales = ["de", "es", "fi", "fr", "it", "pt", "ru", "tr", "zh-Hans", "zh-Hant"]
        let plainKeys = [
            "Confirm New Key",
            "Confirm Without Key",
            "This invitation is paused until you confirm.",
            "Inviting this contact is paused until you confirm.",
            "Couldn’t update key alert",
            "Security Alert",
            "Security key needs confirmation",
            "Confirm this contact’s security key change before accepting this invitation.",
        ]
        let formattedKeys = [
            "%@’s security key changed",
            "Only confirm if you verified with %@ that their security key changed.",
            "Observed key: %@",
        ]

        for localeID in nonEnglishLocales {
            let locale = Locale(identifier: localeID)
            for key in plainKeys {
                let localized = L10n.formatted(
                    String.LocalizationValue(key),
                    arguments: [],
                    locale: locale
                )
                #expect(!localized.isEmpty, "Expected non-empty \(localeID) translation for \(key)")
                #expect(localized != key, "Expected \(localeID) translation to differ from English for \(key)")
            }
            for key in formattedKeys {
                let english = L10n.formatted(
                    String.LocalizationValue(key),
                    arguments: ["Alice"],
                    locale: Locale(identifier: "en")
                )
                let localized = L10n.formatted(
                    String.LocalizationValue(key),
                    arguments: ["Alice"],
                    locale: locale
                )
                #expect(localized.contains("Alice"), "Expected placeholder in \(localeID) translation for \(key)")
                #expect(localized != english, "Expected \(localeID) translation to differ from English for \(key)")
            }
        }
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
