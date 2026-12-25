import Testing
import Foundation
import SwiftUI
import UIKit
import AVFoundation
import Combine
import Synchronization
@testable import whitenoise_ios
@testable import MarmotKit

@MainActor
struct RelaySettingsTests {

    @Test func editableRelayListComesFromMarmotAccountRelayLists() {
        let lists = AccountRelayListsFfi(
            complete: true,
            missing: [],
            defaultRelays: ["wss://nip65.example"],
            bootstrapRelays: ["wss://source.example"],
            nip65: RelayListFfi(kind: 10002, relays: ["wss://nip65.example"]),
            inbox: RelayListFfi(kind: 39000, relays: ["wss://inbox.example"])
        )

        #expect(RelaySettings.editableRelays(from: lists) == ["wss://nip65.example"])
        #expect(RelaySettings.bootstrapRelays(from: lists) == ["wss://source.example"])
    }

    @Test func relayInputRequiresPublicSecureWebsocketDestinations() {
        #expect(RelaySettings.normalizedRelayURL("  ws://relay.example  ") == nil)
        #expect(RelaySettings.normalizedRelayURL("wss://relay.example") == "wss://relay.example")
        #expect(RelaySettings.normalizedRelayURL("wss://localhost") == nil)
        #expect(RelaySettings.normalizedRelayURL("wss://127.0.0.1") == nil)
        #expect(RelaySettings.normalizedRelayURL("wss://10.0.0.1") == nil)
        #expect(RelaySettings.normalizedRelayURL("wss://[::1]") == nil)
        #expect(RelaySettings.normalizedRelayURL("https://relay.example") == nil)
        #expect(RelaySettings.normalizedRelayURL("relay.example") == nil)
        #expect(RelaySettings.normalizedRelayURL("wss://") == nil)
        #expect(RelaySettings.normalizedRelayURL("wss:// ") == nil)
        #expect(RelaySettings.normalizedRelayURL("ws://\n") == nil)
    }

    @Test func relayNormalizationDeduplicatesSchemeAndHostCase() {
        #expect(
            RelaySettings.normalizedRelayURL("WSS://Relay.DAMUS.IO/Nostr?Token=ABC")
                == "wss://relay.damus.io/Nostr?Token=ABC"
        )
        #expect(RelaySettings.normalizedRelayURLs([
            "WSS://Relay.DAMUS.IO",
            "wss://relay.damus.io"
        ]) == ["wss://relay.damus.io"])
    }

    @Test func relayNormalizationRejectsUserinfoAndBoundsInput() {
        #expect(RelaySettings.normalizedRelayURL("wss://user:pass@relay.example") == nil)
        #expect(RelaySettings.normalizedRelayURL("wss://relay.example/path?q=token#frag") == "wss://relay.example/path?q=token")
        #expect(RelaySettings.normalizedRelayURL("wss://relay.example:443/path") == "wss://relay.example:443/path")
        #expect(RelaySettings.normalizedRelayURL("wss://relay.example/" + String(repeating: "a", count: 4096)) == nil)
    }

    @Test func savingRelaysPublishesOnlyTheEditedList() async throws {
        let lists = relayLists(
            bootstrapRelays: ["wss://source.example"],
            nip65: ["wss://wn.example", "wss://general.example"],
            inbox: ["wss://wn.example"]
        )
        let manager = FakeAccountRelayListManager(lists: lists, failNip65: false)
        _ = try await RelaySettings.saveAccountRelays(
            accountRef: "account-a",
            relays: ["wss://wn.example", "wss://general.example", "wss://added.example"],
            target: .nip65,
            currentLists: lists,
            manager: manager
        )
        _ = try await RelaySettings.saveAccountRelays(
            accountRef: "account-a",
            relays: ["wss://wn.example", "wss://inbox.example"],
            target: .inbox,
            currentLists: lists,
            manager: manager
        )
        #expect(manager.calls == [
            .nip65(
                relays: ["wss://wn.example", "wss://general.example", "wss://added.example"],
                bootstrapRelays: ["wss://source.example"]
            ),
            .inbox(
                relays: ["wss://wn.example", "wss://inbox.example"],
                bootstrapRelays: ["wss://source.example"]
            )
        ])
    }

    @Test func savingRelaysReloadsAuthoritativeListsWhenFinalPublishFails() async throws {
        let oldLists = relayLists(
            bootstrapRelays: ["wss://source.example"],
            nip65: ["wss://old.example"],
            inbox: ["wss://old.example"]
        )
        let manager = FakeAccountRelayListManager(lists: oldLists, failNip65: true)

        do {
            _ = try await RelaySettings.saveAccountRelays(
                accountRef: "account-a",
                relays: ["  wss://new.example  "],
                target: .nip65,
                currentLists: oldLists,
                manager: manager
            )
            Issue.record("Expected relay save to fail")
        } catch let failure as RelaySettingsSaveFailure {
            #expect(failure.reloadedLists == oldLists)
            #expect(manager.calls == [
                .nip65(relays: ["wss://new.example"], bootstrapRelays: ["wss://source.example"]),
                .reload(accountRef: "account-a")
            ])
        } catch {
            Issue.record("Expected RelaySettingsSaveFailure, got \(error)")
        }
    }

    // MARK: - Relay Health, NIP-11 Presentation & Banner Gating

    @Test func allRelayWarningKindsProduceDistinctWordingAndUseObservedMetrics() {
        let kinds: [(RelayWarningKindFfi, RelayWarningSeverityFfi, UInt64?, UInt64?)] = [
            (.inboxListEmpty, .critical, nil, nil),
            (.noAllowedInboxRelay, .critical, nil, nil),
            (.allInboxRelaysUnreachable, .critical, 86_400, 43_200),
            (.inboxRelaysNotAllowed, .warning, nil, nil),
            (.inboxRelayFailing, .warning, nil, nil),
            (.inboxRelayUnreachable, .warning, 43_200, 43_200),
            (.inboxRelayRestrictsSenders, .warning, nil, nil),
            (.nip65RelaysNotAllowed, .warning, nil, nil),
            (.nip65RelayUnreachable, .warning, 172_800, 43_200),
            (.tooManyInboxRelays, .warning, 12, 4),
            (.tooManyRelays, .notice, 10, 8),
            (.relayEventLimitTooSmall, .warning, 65_536, 131_072),
            (.relayRequiresHighPow, .warning, 24, 22),
            (.singleInboxRelay, .notice, nil, nil),
        ]

        var titles: [String] = []
        for (kind, severity, observed, recommended) in kinds {
            let warning = makeWarning(
                kind: kind,
                severity: severity,
                relays: ["wss://relay.example.com"],
                observedValue: observed,
                recommendedValue: recommended
            )
            let item = RelayHealthPresentation.warningItem(for: warning)
            #expect(!item.title.isEmpty)
            #expect(!item.message.isEmpty)
            #expect(item.affectedRelays == ["relay.example.com"])
            #expect(item.isDismissible == (severity != .critical))
            titles.append(item.title)
        }

        #expect(Set(titles).count == kinds.count)

        let tooManyInbox = RelayHealthPresentation.warningItem(
            for: makeWarning(kind: .tooManyInboxRelays, severity: .warning, observedValue: 12, recommendedValue: 4)
        )
        #expect(tooManyInbox.message.contains("12"))
        #expect(tooManyInbox.message.contains("4"))

        let smallEvent = RelayHealthPresentation.warningItem(
            for: makeWarning(kind: .relayEventLimitTooSmall, severity: .warning, observedValue: 65_536, recommendedValue: 131_072)
        )
        #expect(smallEvent.message.contains("64"))
        #expect(smallEvent.message.contains("128"))

        let highPow = RelayHealthPresentation.warningItem(
            for: makeWarning(kind: .relayRequiresHighPow, severity: .warning, observedValue: 24, recommendedValue: 22)
        )
        #expect(highPow.message.contains("24"))
        #expect(highPow.message.contains("22"))

        let unreachable = RelayHealthPresentation.warningItem(
            for: makeWarning(kind: .allInboxRelaysUnreachable, severity: .critical, observedValue: 43_200, recommendedValue: 43_200)
        )
        #expect(unreachable.message.contains("12"))
    }

    @Test func warningsSortByDescendingSeverityPreservingOrderWithinTier() {
        let notice = makeWarning(kind: .singleInboxRelay, severity: .notice, fingerprint: "fp-notice")
        let warningA = makeWarning(kind: .inboxRelayFailing, severity: .warning, fingerprint: "fp-warn-a")
        let critical = makeWarning(kind: .noAllowedInboxRelay, severity: .critical, fingerprint: "fp-crit")
        let warningB = makeWarning(kind: .tooManyInboxRelays, severity: .warning, fingerprint: "fp-warn-b")
        let dismissedWarning = makeWarning(
            kind: .nip65RelayUnreachable,
            severity: .warning,
            dismissed: true,
            fingerprint: "fp-dismissed"
        )

        let health = makeHealth(
            warnings: [notice, warningA, critical, warningB, dismissedWarning],
            highestSeverity: .critical,
            activeHighestSeverity: .critical
        )

        let active = RelayHealthPresentation.activeWarnings(from: health)
        #expect(active.map(\.kind) == [
            .noAllowedInboxRelay,
            .inboxRelayFailing,
            .tooManyInboxRelays,
            .singleInboxRelay,
        ])
        #expect(RelayHealthPresentation.dismissedWarningCount(from: health) == 1)
    }

    @Test func perRelayHealthAndNip11CapabilitiesPresentationHandlesAllStatesAndSanitizesMetadata() {
        let suspectedRow = makeRow(
            url: "wss://slow.example.com",
            roles: [.inbox, .write],
            state: .suspected,
            fault: .timedOut,
            capabilities: RelayCapabilitiesSummaryFfi(
                nip11Status: .available,
                effectiveMaxEventBytes: 65_536,
                maxContentLength: 65_536,
                minPowDifficulty: 20,
                authRequired: true,
                paymentRequired: true,
                restrictedWrites: true,
                supportsNegentropy: false,
                name: "Relay\u{202E}Spoof",
                software: nil,
                version: nil
            )
        )
        let presented = RelayHealthPresentation.rowPresentation(for: suspectedRow)
        #expect(presented.statusLabel == L10n.string("Couldn’t verify"))
        #expect(presented.statusTone == .warning)
        #expect(presented.faultDetail == L10n.string("Timed out"))
        #expect(presented.nip11StatusLabel == L10n.string("NIP-11 available"))
        #expect(presented.roleLabels == [L10n.string("Inbox"), L10n.string("Write")])
        #expect(presented.operatorName?.contains("\u{202E}") == false)
        #expect(presented.capabilityBadges.map(\.id) == [
            "maxEventBytes",
            "minPow",
            "authRequired",
            "paymentRequired",
            "restrictedWrites",
        ])
        #expect(presented.capabilityBadges.allSatisfy { $0.isWarning })

        let checkingRow = makeRow(
            url: "wss://checking.example.com",
            roles: [.read],
            state: .failing,
            checking: true,
            capabilities: RelayCapabilitiesSummaryFfi(
                nip11Status: .unavailable,
                effectiveMaxEventBytes: nil,
                maxContentLength: nil,
                minPowDifficulty: nil,
                authRequired: false,
                paymentRequired: false,
                restrictedWrites: false,
                supportsNegentropy: false,
                name: nil,
                software: nil,
                version: nil
            )
        )
        let checkingPresented = RelayHealthPresentation.rowPresentation(for: checkingRow)
        #expect(checkingPresented.isChecking)
        #expect(checkingPresented.statusLabel == L10n.string("Checking…"))
        #expect(checkingPresented.nip11StatusLabel == L10n.string("NIP-11 unavailable"))

        let malformedRow = makeRow(
            url: "wss://bad-nip11.example.com",
            roles: [.inbox],
            state: .healthy,
            capabilities: RelayCapabilitiesSummaryFfi(
                nip11Status: .malformed,
                effectiveMaxEventBytes: nil,
                maxContentLength: nil,
                minPowDifficulty: nil,
                authRequired: false,
                paymentRequired: false,
                restrictedWrites: false,
                supportsNegentropy: true,
                name: nil,
                software: nil,
                version: nil
            )
        )
        let malformedPresented = RelayHealthPresentation.rowPresentation(for: malformedRow)
        #expect(malformedPresented.statusTone == .healthy)
        #expect(malformedPresented.nip11StatusLabel == L10n.string("Invalid NIP-11 info"))

        let unknownNip11Row = makeRow(
            url: "wss://unknown-nip11.example.com",
            roles: [.inbox],
            state: .healthy
        )
        let unknownPresented = RelayHealthPresentation.rowPresentation(for: unknownNip11Row)
        #expect(unknownPresented.nip11StatusLabel == L10n.string("NIP-11 not fetched"))
        #expect(unknownPresented.nip11StatusLabel != presented.nip11StatusLabel)
    }

    @Test func criticalBannerShowsOnlyWhenActiveHighestSeverityIsCritical() {
        #expect(RelayHealthPresentation.criticalBanner(for: nil) == nil)

        let healthy = makeHealth(warnings: [], highestSeverity: nil, activeHighestSeverity: nil)
        #expect(RelayHealthPresentation.criticalBanner(for: healthy) == nil)

        let noticeOnly = makeHealth(
            warnings: [makeWarning(kind: .singleInboxRelay, severity: .notice)],
            highestSeverity: .notice,
            activeHighestSeverity: .notice
        )
        #expect(RelayHealthPresentation.criticalBanner(for: noticeOnly) == nil)

        let warningOnly = makeHealth(
            warnings: [makeWarning(kind: .inboxRelayFailing, severity: .warning)],
            highestSeverity: .warning,
            activeHighestSeverity: .warning
        )
        #expect(RelayHealthPresentation.criticalBanner(for: warningOnly) == nil)

        let criticalNoAllowed = makeHealth(
            warnings: [makeWarning(kind: .noAllowedInboxRelay, severity: .critical)],
            highestSeverity: .critical,
            activeHighestSeverity: .critical
        )
        let bannerNoAllowed = RelayHealthPresentation.criticalBanner(for: criticalNoAllowed)
        #expect(bannerNoAllowed != nil)
        #expect(bannerNoAllowed?.title == RelayHealthPresentation.warningTitle(for: .noAllowedInboxRelay))
        #expect(bannerNoAllowed?.actionTitle == L10n.string("Fix Relays"))

        let criticalUnreachable = makeHealth(
            warnings: [makeWarning(kind: .allInboxRelaysUnreachable, severity: .critical, observedValue: 43_200, recommendedValue: 43_200)],
            highestSeverity: .critical,
            activeHighestSeverity: .critical
        )
        let bannerUnreachable = RelayHealthPresentation.criticalBanner(for: criticalUnreachable)
        #expect(bannerUnreachable != nil)
        #expect(bannerUnreachable?.title == RelayHealthPresentation.warningTitle(for: .allInboxRelaysUnreachable))
    }

    // MARK: - RelayHealthStore Ordering Invariant

    @Test func relayHealthStoreDiscardsStaleSuspendedReadAfterNewerMutationCommit() async throws {
        let store = RelayHealthStore()
        let staleHealth = makeHealth(
            warnings: [makeWarning(kind: .inboxRelayFailing, severity: .warning, fingerprint: "fp-warn")],
            highestSeverity: .warning,
            activeHighestSeverity: .warning
        )
        let dismissedHealth = makeHealth(
            warnings: [makeWarning(kind: .inboxRelayFailing, severity: .warning, dismissed: true, fingerprint: "fp-warn")],
            highestSeverity: .warning,
            activeHighestSeverity: nil
        )

        var fetchContinuation: CheckedContinuation<AccountRelayHealthFfi, Error>?
        let fetchStarted = TestLatch()
        let refreshTask = Task { @MainActor in
            await store.refresh(accountRef: "acct-1", runtimeGeneration: 1) {
                fetchStarted.signal()
                return try await withCheckedThrowingContinuation { continuation in
                    fetchContinuation = continuation
                }
            }
        }
        try await fetchStarted.wait()

        // Newer authoritative dismissal commits while the older read is suspended.
        store.apply(dismissedHealth, forAccountRef: "acct-1", runtimeGeneration: 1)
        #expect(store.health == dismissedHealth)
        #expect(store.activeHighestSeverity == nil)

        // Older suspended read resolves later and MUST NOT overwrite the newer dismissal.
        fetchContinuation?.resume(returning: staleHealth)
        await refreshTask.value

        #expect(store.health == dismissedHealth)
        #expect(store.activeHighestSeverity == nil)
    }

    // MARK: - Warning Dismissal & Restore

    @Test func nonCriticalWarningDismissesAndRestoresWhileCriticalIsNeverDismissible() async throws {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        let critical = makeWarning(kind: .noAllowedInboxRelay, severity: .critical, fingerprint: "fp-crit")
        let warning = makeWarning(kind: .inboxRelayFailing, severity: .warning, fingerprint: "fp-warn")
        let initialHealth = makeHealth(
            warnings: [critical, warning],
            highestSeverity: .critical,
            activeHighestSeverity: .critical
        )
        let afterDismissHealth = makeHealth(
            warnings: [
                critical,
                makeWarning(kind: .inboxRelayFailing, severity: .warning, dismissed: true, fingerprint: "fp-warn"),
            ],
            highestSeverity: .critical,
            activeHighestSeverity: .critical
        )
        stub.healthToLoad = initialHealth
        stub.dismissHandler = { _, _, _ in afterDismissHealth }
        stub.clearDismissedHandler = { _ in initialHealth }

        await model.reload(using: stub)
        let activeBefore = RelayHealthPresentation.activeWarnings(from: try #require(stub.relayHealthSnapshot))
        #expect(activeBefore.count == 2)

        // Critical warnings must never invoke dismissRelayWarning.
        let criticalItem = try #require(activeBefore.first { $0.severity == .critical })
        #expect(!criticalItem.isDismissible)
        let criticalResult = await model.dismissWarning(criticalItem, using: stub)
        #expect(!criticalResult)
        #expect(stub.dismissCalls.isEmpty)

        // Non-critical warnings invoke dismissRelayWarning with exact kind and fingerprint.
        let warningItem = try #require(activeBefore.first { $0.severity == .warning })
        #expect(warningItem.isDismissible)
        let warningResult = await model.dismissWarning(warningItem, using: stub)
        #expect(warningResult)
        #expect(stub.dismissCalls.count == 1)
        #expect(stub.dismissCalls[0].kind == .inboxRelayFailing)
        #expect(stub.dismissCalls[0].fingerprint == "fp-warn")
        let afterDismiss = try #require(stub.relayHealthSnapshot)
        #expect(RelayHealthPresentation.activeWarnings(from: afterDismiss).count == 1)
        #expect(RelayHealthPresentation.dismissedWarningCount(from: afterDismiss) == 1)

        // Restore dismissed warnings clears snoozes.
        let restored = await model.clearDismissedWarnings(using: stub)
        #expect(restored)
        #expect(stub.clearDismissedCallCount == 1)
        let afterRestore = try #require(stub.relayHealthSnapshot)
        #expect(RelayHealthPresentation.activeWarnings(from: afterRestore).count == 2)
        #expect(RelayHealthPresentation.dismissedWarningCount(from: afterRestore) == 0)
    }

    // MARK: - Explicit Check Relays & RelayCheckRunning

    @Test func checkRelaysHandlesRelayCheckRunningAndClearsMessageWhenCheckCompletes() async throws {
        let model = RelaysViewModel(checkObservePollInterval: .milliseconds(5), checkObserveMaxPolls: 5)
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        let checkingHealth = makeHealth(
            rows: [makeRow(url: "wss://a.example", roles: [.inbox], state: .unchecked, checking: true)],
            warnings: [],
            highestSeverity: nil,
            activeHighestSeverity: nil
        )
        let finishedHealth = makeHealth(
            rows: [makeRow(url: "wss://a.example", roles: [.inbox], state: .healthy, checking: false)],
            warnings: [],
            highestSeverity: nil,
            activeHighestSeverity: nil
        )
        var refreshCount = 0
        stub.refreshHealthHandler = { _ in
            refreshCount += 1
            return refreshCount == 1 ? checkingHealth : finishedHealth
        }
        stub.checkHandler = { _ in throw MarmotKitError.RelayCheckRunning }

        await model.checkRelays(using: stub)

        #expect(!model.isCheckingRelays)
        #expect(stub.presentedToasts.isEmpty)
        #expect(model.checkStatusMessage == UserFacingError.message(for: MarmotKitError.RelayCheckRunning))

        // Bounded observation clears the stale notice once MDK finishes checking.
        try await eventually {
            model.checkStatusMessage == nil && stub.relayHealthSnapshot == finishedHealth
        }
    }

    // MARK: - Lossless Tag Diff & Repair Flows

    @Test func repairDiffPreservesAllRawFieldsDistinguishesLongPrefixesAndRefusesEmptyPerListDiff() {
        let allReasons: [RelayRepairReasonFfi] = [
            .retired,
            .invalid,
            .unsafe,
            .failing,
            .persistentlyUnreachable,
            .eventLimitTooSmall,
            .restrictsSenders,
            .requiresHighPow,
            .excessCount,
            .restoresMinimumRedundancy,
        ]
        let descriptions = allReasons.map(RelayRepairProposalPresentation.reasonDescription(for:))
        #expect(descriptions.allSatisfy { !$0.isEmpty })
        #expect(Set(descriptions).count == allReasons.count)

        let proposal = makeProposal(
            mode: .applicable,
            proposalId: "prop-diff",
            inboxChanges: [
                RelayRepairTagChangeFfi(
                    disposition: .removed,
                    url: "wss://retired.example",
                    rawFields: ["relay", "wss://retired.example"],
                    roles: [.inbox],
                    reason: .retired
                ),
                RelayRepairTagChangeFfi(
                    disposition: .added,
                    url: "wss://default.example",
                    rawFields: ["r", "wss://default.example", "write", "extra-marker"],
                    roles: [.write],
                    reason: .restoresMinimumRedundancy
                ),
                RelayRepairTagChangeFfi(
                    disposition: .retained,
                    url: "wss://canon.example",
                    rawFields: ["r", "WSS://Canon.Example/"],
                    roles: [.read, .write],
                    reason: nil
                ),
                RelayRepairTagChangeFfi(
                    disposition: .retained,
                    url: nil,
                    rawFields: ["client", "a, b"],
                    roles: [],
                    reason: nil
                ),
                RelayRepairTagChangeFfi(
                    disposition: .retained,
                    url: nil,
                    rawFields: ["client", "a", "b"],
                    roles: [],
                    reason: nil
                ),
                RelayRepairTagChangeFfi(
                    disposition: .retained,
                    url: nil,
                    rawFields: ["note", "a  b"],
                    roles: [],
                    reason: nil
                ),
                RelayRepairTagChangeFfi(
                    disposition: .retained,
                    url: nil,
                    rawFields: ["note", "a b"],
                    roles: [],
                    reason: nil
                ),
                RelayRepairTagChangeFfi(
                    disposition: .retained,
                    url: nil,
                    rawFields: ["note", "foo\u{202E}bar"],
                    roles: [],
                    reason: nil
                ),
                RelayRepairTagChangeFfi(
                    disposition: .retained,
                    url: nil,
                    rawFields: ["note", "foobar"],
                    roles: [],
                    reason: nil
                ),
                RelayRepairTagChangeFfi(
                    disposition: .retained,
                    url: nil,
                    rawFields: ["note", "\u{3164}\u{2800}\u{034F}"],
                    roles: [],
                    reason: nil
                ),
                RelayRepairTagChangeFfi(
                    disposition: .retained,
                    url: nil,
                    rawFields: ["client", "a", "b", "c", "tail-one"],
                    roles: [],
                    reason: nil
                ),
                RelayRepairTagChangeFfi(
                    disposition: .retained,
                    url: nil,
                    rawFields: ["client", "a", "b", "c", "tail-two"],
                    roles: [],
                    reason: nil
                ),
            ],
            nip65Changes: []
        )
        let presentation = RelayRepairProposalPresentation(proposal: proposal)
        #expect(presentation.canApply)
        #expect(!presentation.hasTruncatedRawFields)
        #expect(presentation.inboxRows.count == 12)
        // Standard 2-field relay tag matching canonical URL needs no extra raw preview.
        #expect(presentation.inboxRows[0].rawTagDetail == nil)
        // Recognized relay tag with extra raw fields keeps them unambiguously quoted.
        #expect(presentation.inboxRows[1].rawTagDetail == "[\"r\", \"wss://default.example\", \"write\", \"extra-marker\"]")
        // Recognized relay tag whose raw URL differs from canonical URL shows raw fields.
        #expect(presentation.inboxRows[2].rawTagDetail == "[\"r\", \"WSS://Canon.Example/\"]")
        // Delimiter collisions stay unambiguous.
        #expect(presentation.inboxRows[3].rawTagDetail == "[\"client\", \"a, b\"]")
        #expect(presentation.inboxRows[4].rawTagDetail == "[\"client\", \"a\", \"b\"]")
        #expect(presentation.inboxRows[3].rawTagDetail != presentation.inboxRows[4].rawTagDetail)
        // Whitespace, bidi, invisible blank (U+3164, U+2800), and default-ignorable (U+034F)
        // scalars stay visibly distinct and safely escaped.
        #expect(presentation.inboxRows[5].rawTagDetail == "[\"note\", \"a  b\"]")
        #expect(presentation.inboxRows[6].rawTagDetail == "[\"note\", \"a b\"]")
        #expect(presentation.inboxRows[5].rawTagDetail != presentation.inboxRows[6].rawTagDetail)
        #expect(presentation.inboxRows[7].rawTagDetail == "[\"note\", \"foo\\u{202E}bar\"]")
        #expect(presentation.inboxRows[7].rawTagDetail?.contains("\u{202E}") == false)
        #expect(presentation.inboxRows[7].rawTagDetail != presentation.inboxRows[8].rawTagDetail)
        #expect(presentation.inboxRows[9].rawTagDetail == "[\"note\", \"\\u{3164}\\u{2800}\\u{034F}\"]")
        // Distinct >4-field unknown tags sharing the same 4-field prefix stay distinguishable.
        #expect(presentation.inboxRows[10].rawTagDetail != presentation.inboxRows[11].rawTagDetail)
        #expect(presentation.inboxRows[10].rawTagDetail?.contains("tail-one") == true)
        #expect(presentation.inboxRows[11].rawTagDetail?.contains("tail-two") == true)

        // Standard relay URLs up to 2,048 chars stay fully inspectable and approvable,
        // while URLs over 2,048 chars flag truncation and block automatic Apply.
        let longValidURL = "wss://relay.example/" + String(repeating: "a", count: 700)
        let longValidProposal = makeProposal(
            mode: .applicable,
            proposalId: "prop-long-valid-url",
            inboxChanges: [
                RelayRepairTagChangeFfi(
                    disposition: .added,
                    url: longValidURL,
                    rawFields: ["relay", longValidURL],
                    roles: [.inbox],
                    reason: .restoresMinimumRedundancy
                ),
            ]
        )
        let longValidPresentation = RelayRepairProposalPresentation(proposal: longValidProposal)
        #expect(!longValidPresentation.hasTruncatedRawFields)
        #expect(longValidPresentation.canApply)
        #expect(longValidPresentation.inboxRows[0].detail == longValidURL)

        let oversizedURL = "wss://relay.example/" + String(repeating: "b", count: 2_100)
        let oversizedURLProposal = makeProposal(
            mode: .applicable,
            proposalId: "prop-oversized-url",
            inboxChanges: [
                RelayRepairTagChangeFfi(
                    disposition: .added,
                    url: oversizedURL,
                    rawFields: ["relay", oversizedURL],
                    roles: [.inbox],
                    reason: .restoresMinimumRedundancy
                ),
            ]
        )
        let oversizedURLPresentation = RelayRepairProposalPresentation(proposal: oversizedURLProposal)
        #expect(oversizedURLPresentation.hasTruncatedRawFields)
        #expect(!oversizedURLPresentation.canApply)

        // >16 fields or oversized field flags truncation and blocks automatic Apply.
        let manyFieldsProposal = makeProposal(
            mode: .applicable,
            proposalId: "prop-many-fields",
            inboxChanges: [
                RelayRepairTagChangeFfi(
                    disposition: .retained,
                    url: nil,
                    rawFields: (0..<20).map { "f\($0)" },
                    roles: [],
                    reason: nil
                ),
            ]
        )
        let manyFieldsPresentation = RelayRepairProposalPresentation(proposal: manyFieldsProposal)
        #expect(manyFieldsPresentation.hasTruncatedRawFields)
        #expect(!manyFieldsPresentation.canApply)
        #expect(manyFieldsPresentation.inboxRows[0].rawTagDetail?.contains("+4") == true)

        let oversizedFieldProposal = makeProposal(
            mode: .applicable,
            proposalId: "prop-long-field",
            inboxChanges: [
                RelayRepairTagChangeFfi(
                    disposition: .retained,
                    url: nil,
                    rawFields: ["note", String(repeating: "x", count: 2_100)],
                    roles: [],
                    reason: nil
                ),
            ]
        )
        let oversizedPresentation = RelayRepairProposalPresentation(proposal: oversizedFieldProposal)
        #expect(oversizedPresentation.hasTruncatedRawFields)
        #expect(!oversizedPresentation.canApply)

        // An `.applicable` proposal with empty per-list diffs must NOT be approvable.
        let incompleteProposal = makeProposal(
            mode: .applicable,
            proposalId: "prop-empty-diff",
            inboxChanges: [],
            nip65Changes: []
        )
        #expect(!RelayRepairProposalPresentation(proposal: incompleteProposal).canApply)
    }

    @Test func applicableRepairRequiresExplicitConfirmationAndHandlesPartialPublishOutcome() async {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        let proposal = makeApplicableProposal(proposalId: "prop-1")
        stub.proposeHandler = { _, _ in proposal }

        // Proposing NEVER applies automatically.
        await model.proposeRepair(scope: .all, using: stub)
        #expect(model.repairProposal?.proposal.proposalId == "prop-1")
        #expect(model.repairProposal?.canApply == true)
        #expect(stub.applyCalls.isEmpty)

        // Applying returns a partial publish failure (inbox succeeded, NIP-65 failed).
        let updatedHealth = makeHealth(warnings: [], highestSeverity: nil, activeHighestSeverity: nil)
        let updatedLists = relayLists(["wss://healthy.example"])
        stub.lists = updatedLists
        stub.applyHandler = { _, _ in
            RelayRepairApplyOutcomeFfi(
                inboxPublished: true,
                nip65Published: false,
                inboxEventId: "evt-inbox",
                nip65EventId: nil,
                inboxError: nil,
                nip65Error: "relay timeout",
                health: updatedHealth
            )
        }

        let succeeded = await model.applyConfirmedRepair(using: stub)
        #expect(!succeeded)
        #expect(stub.applyCalls.count == 1)
        #expect(stub.applyCalls[0].proposalId == "prop-1")
        #expect(model.repairProposal == nil)
        #expect(stub.relayHealthSnapshot == updatedHealth)
        #expect(model.lists == updatedLists)
        #expect(model.repairOutcome?.kind == .partialFailure)
        #expect(model.repairOutcome?.message == L10n.string("Your inbox relay list was updated, but publishing your account relay list failed."))
        #expect(model.repairOutcome?.message.contains("relay timeout") == false)
    }

    @Test func manualReviewProposalNeverCallsApplyRelayRepair() async {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        stub.proposeHandler = { _, _ in
            makeProposal(mode: .manualReview, proposalId: "prop-manual")
        }

        await model.proposeRepair(scope: .all, using: stub)
        #expect(model.repairProposal?.mode == .manualReview)
        #expect(model.repairProposal?.canApply == false)

        let applied = await model.applyConfirmedRepair(using: stub)
        #expect(!applied)
        #expect(stub.applyCalls.isEmpty)
    }

    @Test func noChangesProposalSurfacesNoticeWithoutConfirmationSheetOrApply() async {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        stub.proposeHandler = { _, _ in
            makeProposal(mode: .noChanges, proposalId: "prop-noop")
        }

        await model.proposeRepair(scope: .all, using: stub)
        #expect(model.repairProposal == nil)
        #expect(model.repairNotice == L10n.string("Your relay lists don’t need automatic changes right now."))
        #expect(stub.applyCalls.isEmpty)
    }

    @Test func staleProposalRefreshesProposalAndRequiresFreshConfirmationInsteadOfRetrying() async {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        let firstProposal = makeApplicableProposal(proposalId: "prop-v1")
        let refreshedProposal = makeApplicableProposal(proposalId: "prop-v2")
        var proposeCount = 0
        stub.proposeHandler = { _, _ in
            proposeCount += 1
            return proposeCount == 1 ? firstProposal : refreshedProposal
        }
        stub.applyHandler = { _, proposal in
            if proposal.proposalId == "prop-v1" {
                throw MarmotKitError.StaleRelayRepairProposal
            }
            return RelayRepairApplyOutcomeFfi(
                inboxPublished: true,
                nip65Published: true,
                inboxEventId: "evt-1",
                nip65EventId: "evt-2",
                inboxError: nil,
                nip65Error: nil,
                health: makeHealth(warnings: [], highestSeverity: nil, activeHighestSeverity: nil)
            )
        }

        await model.proposeRepair(scope: .all, using: stub)
        #expect(model.repairProposal?.proposal.proposalId == "prop-v1")

        let firstAttempt = await model.applyConfirmedRepair(using: stub)
        #expect(!firstAttempt)
        #expect(stub.applyCalls.map(\.proposalId) == ["prop-v1"])
        #expect(proposeCount == 2)
        #expect(model.repairProposal?.proposal.proposalId == "prop-v2")
        #expect(model.staleProposalNotice == UserFacingError.message(for: MarmotKitError.StaleRelayRepairProposal))

        let secondAttempt = await model.applyConfirmedRepair(using: stub)
        #expect(secondAttempt)
        #expect(stub.applyCalls.map(\.proposalId) == ["prop-v1", "prop-v2"])
        #expect(model.repairProposal == nil)
        #expect(model.staleProposalNotice == nil)
        #expect(model.repairOutcome == nil)
    }

    // MARK: - Reload / Save / Post-Repair Races & Account-Switch Isolation

    @Test func externalListChangeRefreshesEditableListsBeforeSubsequentManualEdit() async {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        stub.lists = relayLists(["wss://old.example"])
        await model.reload(using: stub)
        #expect(model.currentRelays == ["wss://old.example"])

        // Remote device updates relay list and MDK emits relayHealthChanged.
        stub.lists = relayLists(["wss://remote-a.example", "wss://remote-b.example"])
        await model.handleExternalListChange(using: stub)
        #expect(!model.listsStale)
        #expect(model.currentRelays == ["wss://remote-a.example", "wss://remote-b.example"])

        // Subsequent manual edit builds on the refreshed remote list, not the stale one.
        model.pendingUrl = "wss://added-locally.example"
        let saved = await model.save(model.currentRelays + ["wss://added-locally.example"], using: stub)
        #expect(saved)
        #expect(stub.lastSavedRelays == ["wss://remote-a.example", "wss://remote-b.example", "wss://added-locally.example"])
    }

    @Test func suspendedExternalListRefreshBlocksManualEditAndPreservesStalenessAcrossSupersedingReload() async throws {
        struct SupersedingFailure: LocalizedError {
            var errorDescription: String? { "read failed" }
        }

        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        stub.lists = relayLists(["wss://a.example"])
        await model.reload(using: stub)
        #expect(model.currentRelays == ["wss://a.example"])

        var externalContinuation: CheckedContinuation<AccountRelayListsFfi, Error>?
        let externalStarted = TestLatch()
        var callCount = 0
        stub.loadListsHandler = { _ in
            callCount += 1
            if callCount == 1 {
                externalStarted.signal()
                return try await withCheckedThrowingContinuation { continuation in
                    externalContinuation = continuation
                }
            }
            if callCount == 2 {
                throw SupersedingFailure()
            }
            return relayLists(["wss://a.example", "wss://b.example"])
        }

        // External change starts refreshing lists while suspended.
        let externalTask = Task { @MainActor in
            await model.handleExternalListChange(using: stub)
        }
        try await externalStarted.wait()

        // While suspended, lists are stale and manual edits must be refused.
        #expect(model.listsStale)
        model.pendingUrl = "wss://c.example"
        #expect(!model.canAdd(to: .nip65))
        let blockedSave = await model.save(["wss://a.example", "wss://c.example"], using: stub)
        #expect(!blockedSave)
        #expect(stub.lastSavedRelays == nil)

        // A superseding ordinary reload that fails preserves sticky staleness and clears lists.
        await model.reloadLists(using: stub)
        #expect(model.listsStale)
        #expect(model.lists == nil)
        #expect(model.loadError == "Read failed")

        externalContinuation?.resume(returning: relayLists(["wss://stale-discarded.example"]))
        await externalTask.value
        #expect(model.listsStale)
        #expect(model.lists == nil)

        // A subsequent successful authoritative read clears staleness and re-enables editing.
        await model.reloadLists(using: stub)
        #expect(!model.listsStale)
        #expect(model.currentRelays == ["wss://a.example", "wss://b.example"])
        #expect(model.canAdd(to: .nip65))
    }

    @Test func saveSuspendedDuringClassificationAbortsWhenExternalListChangeArrives() async throws {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        stub.lists = relayLists(["wss://a.example"])
        await model.reload(using: stub)

        var classifyContinuation: CheckedContinuation<[RelayEndpointClassificationFfi], Error>?
        let classifyStarted = TestLatch()
        stub.classifyHandler = { _ in
            classifyStarted.signal()
            return try await withCheckedThrowingContinuation { continuation in
                classifyContinuation = continuation
            }
        }

        let saveTask = Task { @MainActor in
            await model.save(["wss://a.example", "wss://c.example"], using: stub)
        }
        try await classifyStarted.wait()

        // Remote device changes lists while classification is suspended.
        stub.lists = relayLists(["wss://a.example", "wss://b.example"])
        await model.handleExternalListChange(using: stub)
        #expect(model.listsStale)

        // Classification completes; save MUST abort without publishing stale lists,
        // and drain the deferred reload to pick up the remote change.
        classifyContinuation?.resume(returning: [
            RelayEndpointClassificationFfi(endpoint: "wss://a.example", normalizedEndpoint: "wss://a.example", policy: .allowed),
            RelayEndpointClassificationFfi(endpoint: "wss://c.example", normalizedEndpoint: "wss://c.example", policy: .allowed),
        ])
        let saved = await saveTask.value
        #expect(!saved)
        #expect(stub.lastSavedRelays == nil)
        #expect(!model.listsStale)
        #expect(model.currentRelays == ["wss://a.example", "wss://b.example"])
    }

    @Test func staleRepairRejectionMarksListsStaleAndClearsOldListsOnReloadOrReproposeFailure() async {
        struct StaleReloadFailure: LocalizedError {
            var errorDescription: String? { "reload failed" }
        }
        struct ReproposeFailure: LocalizedError {
            var errorDescription: String? { "propose failed" }
        }

        // Case 1: StaleRelayRepairProposal -> re-propose succeeds, authoritative list reload fails.
        let model1 = RelaysViewModel()
        let stub1 = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        stub1.lists = relayLists(["wss://old.example"])
        await model1.reload(using: stub1)
        stub1.proposeHandler = { _, _ in makeApplicableProposal(proposalId: "prop-1") }
        await model1.proposeRepair(scope: .all, using: stub1)
        stub1.applyHandler = { _, _ in throw MarmotKitError.StaleRelayRepairProposal }
        stub1.loadListsHandler = { _ in throw StaleReloadFailure() }

        let applied1 = await model1.applyConfirmedRepair(using: stub1)
        #expect(!applied1)
        #expect(model1.listsStale)
        #expect(model1.lists == nil)
        #expect(model1.loadError == "Reload failed")
        #expect(!model1.canAdd(to: .nip65))

        // Case 2: StaleRelayRepairProposal -> re-propose fails, authoritative reload still runs
        // and clears stale lists when it also fails.
        let model2 = RelaysViewModel()
        let stub2 = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        stub2.lists = relayLists(["wss://old.example"])
        await model2.reload(using: stub2)
        var proposeCalls = 0
        stub2.proposeHandler = { _, _ in
            proposeCalls += 1
            if proposeCalls == 1 { return makeApplicableProposal(proposalId: "prop-2") }
            throw ReproposeFailure()
        }
        await model2.proposeRepair(scope: .all, using: stub2)
        stub2.applyHandler = { _, _ in throw MarmotKitError.StaleRelayRepairProposal }
        stub2.loadListsHandler = { _ in throw StaleReloadFailure() }

        let applied2 = await model2.applyConfirmedRepair(using: stub2)
        #expect(!applied2)
        #expect(model2.listsStale)
        #expect(model2.lists == nil)
        #expect(model2.loadError == "Reload failed")
        #expect(model2.repairProposal == nil)
    }

    @Test func externalChangeDuringPostRepairReloadPreservesStalenessAcrossFailedDeferredReload() async throws {
        struct DeferredReloadFailure: LocalizedError {
            var errorDescription: String? { "deferred reload failed" }
        }

        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        stub.lists = relayLists(["wss://pre-repair.example"])
        await model.reload(using: stub)
        stub.proposeHandler = { _, _ in makeApplicableProposal(proposalId: "prop-external-mid-reload") }
        await model.proposeRepair(scope: .all, using: stub)

        var firstReloadContinuation: CheckedContinuation<AccountRelayListsFfi, Error>?
        let firstReloadStarted = TestLatch()
        var reloadCalls = 0
        stub.loadListsHandler = { _ in
            reloadCalls += 1
            if reloadCalls == 1 {
                firstReloadStarted.signal()
                return try await withCheckedThrowingContinuation { continuation in
                    firstReloadContinuation = continuation
                }
            }
            throw DeferredReloadFailure()
        }
        stub.applyHandler = { _, _ in
            RelayRepairApplyOutcomeFfi(
                inboxPublished: true,
                nip65Published: true,
                inboxEventId: "evt-1",
                nip65EventId: "evt-2",
                inboxError: nil,
                nip65Error: nil,
                health: makeHealth(warnings: [], highestSeverity: nil, activeHighestSeverity: nil)
            )
        }

        let applyTask = Task { @MainActor in
            await model.applyConfirmedRepair(using: stub)
        }
        try await firstReloadStarted.wait()

        // Remote device changes lists while post-repair reload is suspended.
        await model.handleExternalListChange(using: stub)
        #expect(model.listsStale)

        // First repair read returns pre-external lists; deferred reload then fails.
        firstReloadContinuation?.resume(returning: relayLists(["wss://pre-external.example"]))
        let applied = await applyTask.value
        #expect(applied)
        #expect(reloadCalls == 2)
        // Staleness must have been preserved across the first read so the failed
        // deferred reload clears lists and keeps manual editing disabled.
        #expect(model.listsStale)
        #expect(model.lists == nil)
        #expect(model.loadError == "Deferred reload failed")
        #expect(!model.canAdd(to: .nip65))
    }

    @Test func olderSuspendedListReloadDoesNotOverwriteNewerExternalReload() async throws {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")

        var firstContinuation: CheckedContinuation<AccountRelayListsFfi, Error>?
        let firstStarted = TestLatch()
        var callCount = 0
        stub.loadListsHandler = { _ in
            callCount += 1
            if callCount == 1 {
                firstStarted.signal()
                return try await withCheckedThrowingContinuation { continuation in
                    firstContinuation = continuation
                }
            }
            return relayLists(["wss://newer-remote.example"])
        }

        let initialReload = Task { @MainActor in
            await model.reloadLists(using: stub)
        }
        try await firstStarted.wait()

        // Newer event-driven reload starts and completes before the older reload resolves.
        await model.handleExternalListChange(using: stub)
        #expect(!model.listsStale)
        #expect(model.currentRelays == ["wss://newer-remote.example"])

        // Older suspended reload resolves late and MUST NOT regress the newer list.
        firstContinuation?.resume(returning: relayLists(["wss://stale-initial.example"]))
        await initialReload.value

        #expect(model.currentRelays == ["wss://newer-remote.example"])
    }

    @Test func failedExternalListReloadClearsStaleEditableLists() async {
        struct ExternalReloadFailure: LocalizedError {
            var errorDescription: String? { "read failed" }
        }

        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        stub.lists = relayLists(["wss://stale-local.example"])
        await model.reload(using: stub)
        #expect(model.currentRelays == ["wss://stale-local.example"])

        stub.loadListsHandler = { _ in throw ExternalReloadFailure() }
        await model.handleExternalListChange(using: stub)

        #expect(model.listsStale)
        #expect(model.lists == nil)
        #expect(model.loadError == "Read failed")
        #expect(!model.canAdd(to: .nip65))
    }

    @Test func initialReloadDuringRunningCheckObservesUntilCheckCompletes() async throws {
        let model = RelaysViewModel(checkObservePollInterval: .milliseconds(5), checkObserveMaxPolls: 5)
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        let checkingHealth = makeHealth(
            rows: [makeRow(url: "wss://a.example", roles: [.inbox], state: .unchecked, checking: true)],
            warnings: [],
            highestSeverity: nil,
            activeHighestSeverity: nil
        )
        let finishedHealth = makeHealth(
            rows: [makeRow(url: "wss://a.example", roles: [.inbox], state: .healthy, checking: false)],
            warnings: [],
            highestSeverity: nil,
            activeHighestSeverity: nil
        )
        var refreshCount = 0
        stub.refreshHealthHandler = { _ in
            refreshCount += 1
            return refreshCount == 1 ? checkingHealth : finishedHealth
        }

        // Open screen while an MDK check is already running (without submitting Check Relays).
        await model.reload(using: stub)
        #expect(stub.relayHealthSnapshot == checkingHealth)

        try await eventually {
            stub.relayHealthSnapshot == finishedHealth
        }
    }

    @Test func failedPostRepairListReloadClearsStaleEditableListsInsteadOfLeavingThemEditable() async {
        struct ReloadFailure: LocalizedError {
            var errorDescription: String? { "storage busy" }
        }

        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        stub.lists = relayLists(["wss://pre-repair.example"])
        await model.reload(using: stub)
        #expect(model.currentRelays == ["wss://pre-repair.example"])

        stub.proposeHandler = { _, _ in makeApplicableProposal(proposalId: "prop-reload-fail") }
        await model.proposeRepair(scope: .all, using: stub)

        stub.loadListsHandler = { _ in throw ReloadFailure() }
        stub.applyHandler = { _, _ in
            RelayRepairApplyOutcomeFfi(
                inboxPublished: true,
                nip65Published: true,
                inboxEventId: "evt-1",
                nip65EventId: "evt-2",
                inboxError: nil,
                nip65Error: nil,
                health: makeHealth(warnings: [], highestSeverity: nil, activeHighestSeverity: nil)
            )
        }

        let succeeded = await model.applyConfirmedRepair(using: stub)
        #expect(succeeded)
        // Stale pre-repair lists must not remain editable after publication.
        #expect(model.lists == nil)
        #expect(model.loadError == "Storage busy")
        #expect(!model.canAdd(to: .nip65))
    }

    @Test func accountSwitchDuringPostRepairListReloadSuppressesOldOutcomeAndToast() async throws {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-a")
        stub.proposeHandler = { _, _ in makeApplicableProposal(proposalId: "prop-switch-reload") }
        await model.proposeRepair(scope: .all, using: stub)

        var reloadContinuation: CheckedContinuation<AccountRelayListsFfi, Error>?
        let reloadStarted = TestLatch()
        stub.loadListsHandler = { _ in
            reloadStarted.signal()
            return try await withCheckedThrowingContinuation { continuation in
                reloadContinuation = continuation
            }
        }
        stub.applyHandler = { _, _ in
            RelayRepairApplyOutcomeFfi(
                inboxPublished: true,
                nip65Published: false,
                inboxEventId: "evt-1",
                nip65EventId: nil,
                inboxError: nil,
                nip65Error: "old account nip65 error",
                health: makeHealth(warnings: [], highestSeverity: nil, activeHighestSeverity: nil)
            )
        }

        let applyTask = Task { @MainActor in
            await model.applyConfirmedRepair(using: stub)
        }
        try await reloadStarted.wait()

        // User switches to acct-b while acct-a's post-repair list read is suspended.
        stub.activeAccountRef = "acct-b"
        model.resetForAccountChangeIfNeeded(to: "acct-b")

        reloadContinuation?.resume(returning: relayLists(["wss://acct-a-only.example"]))
        let result = await applyTask.value

        #expect(!result)
        #expect(model.lists == nil)
        #expect(model.repairOutcome == nil)
        #expect(stub.presentedToasts.isEmpty)
    }

    @Test func accountSwitchBeforeScheduledHealthTriggersStartDoesNotMutateNewAccount() async throws {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-a")
        await model.reload(using: stub)

        var checkAccounts: [String] = []
        var dismissAccounts: [String] = []
        var clearAccounts: [String] = []
        var proposeAccounts: [String] = []
        stub.checkHandler = { ref in
            checkAccounts.append(ref)
            return makeHealth(warnings: [], highestSeverity: nil, activeHighestSeverity: nil)
        }
        stub.dismissHandler = { ref, _, _ in
            dismissAccounts.append(ref)
            return makeHealth(warnings: [], highestSeverity: nil, activeHighestSeverity: nil)
        }
        stub.clearDismissedHandler = { ref in
            clearAccounts.append(ref)
            return makeHealth(warnings: [], highestSeverity: nil, activeHighestSeverity: nil)
        }
        stub.proposeHandler = { ref, _ in
            proposeAccounts.append(ref)
            return makeApplicableProposal(proposalId: "prop-unexpected")
        }

        let warning = try #require(
            RelayHealthPresentation.activeWarnings(
                from: makeHealth(
                    warnings: [makeWarning(kind: .tooManyRelays, severity: .warning, fingerprint: "fp-a")],
                    highestSeverity: .warning,
                    activeHighestSeverity: .warning
                )
            ).first
        )

        // Schedule health actions on acct-a, then switch to acct-b synchronously
        // before any of the queued MainActor tasks begin executing.
        model.triggerCheckRelays(using: stub)
        model.triggerDismissWarning(warning, using: stub)
        model.triggerClearDismissedWarnings(using: stub)
        model.triggerProposeRepair(scope: .all, using: stub)

        stub.activeAccountRef = "acct-b"
        model.resetForAccountChangeIfNeeded(to: "acct-b")

        for _ in 0..<10 {
            await Task.yield()
        }

        #expect(checkAccounts.isEmpty)
        #expect(dismissAccounts.isEmpty)
        #expect(clearAccounts.isEmpty)
        #expect(proposeAccounts.isEmpty)

        // Also verify raw activeAccountRef change before task start (prior to reset).
        model.triggerClearDismissedWarnings(using: stub)
        stub.activeAccountRef = "acct-c"

        for _ in 0..<10 {
            await Task.yield()
        }

        #expect(clearAccounts.isEmpty)
    }

    @Test func accountSwitchDiscardsInFlightChecksAndStaleProposals() async throws {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-a")

        let acctAHealth = makeHealth(
            warnings: [makeWarning(kind: .noAllowedInboxRelay, severity: .critical)],
            highestSeverity: .critical,
            activeHighestSeverity: .critical
        )
        let acctBHealth = makeHealth(
            warnings: [],
            highestSeverity: nil,
            activeHighestSeverity: nil
        )

        var checkContinuation: CheckedContinuation<AccountRelayHealthFfi, Error>?
        let checkStarted = TestLatch()
        stub.checkHandler = { _ in
            checkStarted.signal()
            return try await withCheckedThrowingContinuation { continuation in
                checkContinuation = continuation
            }
        }
        stub.proposeHandler = { _, _ in makeApplicableProposal(proposalId: "prop-acct-a") }

        await model.proposeRepair(scope: .all, using: stub)
        #expect(model.repairProposal?.proposal.proposalId == "prop-acct-a")

        let checkTask = Task { @MainActor in
            await model.checkRelays(using: stub)
        }
        try await checkStarted.wait()

        stub.activeAccountRef = "acct-b"
        stub.relayHealthSnapshot = nil
        stub.healthToLoad = acctBHealth
        model.resetForAccountChangeIfNeeded(to: "acct-b")

        #expect(model.repairProposal == nil)
        #expect(!model.isCheckingRelays)

        checkContinuation?.resume(returning: acctAHealth)
        await checkTask.value

        #expect(stub.committedHealthHistory.isEmpty)
        await stub.refreshRelayHealth(accountRef: "acct-b")
        #expect(stub.relayHealthSnapshot == acctBHealth)
    }

    @Test func applyConfirmedRepairRefusesStaleProposalAfterAccountSwitchEvenBeforeReset() async {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-a")
        stub.proposeHandler = { _, _ in makeApplicableProposal(proposalId: "prop-acct-a") }

        await model.proposeRepair(scope: .all, using: stub)
        #expect(model.repairProposal?.proposal.proposalId == "prop-acct-a")

        stub.activeAccountRef = "acct-b"
        let applied = await model.applyConfirmedRepair(using: stub)
        #expect(!applied)
        #expect(stub.applyCalls.isEmpty)
    }

    @Test func applyOutcomePresentationDistinguishesSuccessPartialAndFailure() {
        let healthy = makeHealth(warnings: [], highestSeverity: nil, activeHighestSeverity: nil)

        let fullSuccess = RelayRepairApplyOutcomePresentation(
            outcome: RelayRepairApplyOutcomeFfi(
                inboxPublished: true,
                nip65Published: true,
                inboxEventId: "i",
                nip65EventId: "n",
                inboxError: nil,
                nip65Error: nil,
                health: healthy
            )
        )
        #expect(fullSuccess.kind == .succeeded)

        let secretToken = "nsec1secretvalue"
        let hexIdentifier = String(repeating: "a", count: 64)

        let partial = RelayRepairApplyOutcomePresentation(
            outcome: RelayRepairApplyOutcomeFfi(
                inboxPublished: false,
                nip65Published: true,
                inboxEventId: nil,
                nip65EventId: "n",
                inboxError: "inbox publish refused \(secretToken) \(hexIdentifier)",
                nip65Error: nil,
                health: healthy
            )
        )
        #expect(partial.kind == .partialFailure)
        #expect(partial.message == L10n.string("Your account relay list was updated, but publishing your inbox relay list failed."))
        #expect(!partial.title.contains(secretToken))
        #expect(!partial.message.contains(secretToken))
        #expect(!partial.message.contains(hexIdentifier))

        let totalFailure = RelayRepairApplyOutcomePresentation(
            outcome: RelayRepairApplyOutcomeFfi(
                inboxPublished: false,
                nip65Published: false,
                inboxEventId: nil,
                nip65EventId: nil,
                inboxError: "inbox timeout \(hexIdentifier)",
                nip65Error: "nip65 timeout \(secretToken)",
                health: healthy
            )
        )
        #expect(totalFailure.kind == .failed)
        #expect(totalFailure.message == L10n.string("Couldn’t publish your updated inbox or account relay lists."))
        #expect(!totalFailure.message.contains(secretToken))
        #expect(!totalFailure.message.contains(hexIdentifier))
    }
}

// MARK: - Test Doubles & Fixtures

private enum RelayManagerCall: Equatable {
    case reload(accountRef: String)
    case inbox(relays: [String], bootstrapRelays: [String])
    case nip65(relays: [String], bootstrapRelays: [String])
}

private enum RelayManagerError: LocalizedError {
    case nip65Rejected

    var errorDescription: String? {
        "NIP-65 relay update rejected"
    }
}

private final class FakeAccountRelayListManager: AccountRelayListManaging {
    var calls: [RelayManagerCall] = []

    private var lists: AccountRelayListsFfi
    private let failNip65: Bool

    init(lists: AccountRelayListsFfi, failNip65: Bool) {
        self.lists = lists
        self.failNip65 = failNip65
    }

    func accountRelayLists(accountRef: String) throws -> AccountRelayListsFfi {
        calls.append(.reload(accountRef: accountRef))
        return lists
    }

    func setAccountInboxRelays(
        accountRef: String,
        relays: [String],
        bootstrapRelays: [String]
    ) async throws -> AccountRelayListsFfi {
        calls.append(.inbox(relays: relays, bootstrapRelays: bootstrapRelays))
        lists.inbox = RelayListFfi(kind: 39000, relays: relays)
        return lists
    }

    func setAccountNip65Relays(
        accountRef: String,
        relays: [String],
        bootstrapRelays: [String]
    ) async throws -> AccountRelayListsFfi {
        calls.append(.nip65(relays: relays, bootstrapRelays: bootstrapRelays))
        if failNip65 {
            throw RelayManagerError.nip65Rejected
        }
        lists.nip65 = RelayListFfi(kind: 10002, relays: relays)
        return lists
    }
}

private func makeWarning(
    kind: RelayWarningKindFfi,
    severity: RelayWarningSeverityFfi,
    relays: [String] = ["wss://relay.example.com"],
    actions: [RelayRepairActionFfi] = [],
    observedValue: UInt64? = nil,
    recommendedValue: UInt64? = nil,
    dismissed: Bool = false,
    fingerprint: String = "fp-default",
    dismissedUntilUnix: UInt64? = nil
) -> AccountRelayWarningFfi {
    AccountRelayWarningFfi(
        kind: kind,
        severity: severity,
        relays: relays,
        actions: actions,
        observedValue: observedValue,
        recommendedValue: recommendedValue,
        dismissed: dismissed,
        affectedRelaysFingerprint: fingerprint,
        dismissedUntilUnix: dismissedUntilUnix
    )
}

private func makeRow(
    url: String,
    roles: [RelayRoleFfi],
    state: RelayHealthStateFfi,
    fault: RelayHealthFaultFfi? = nil,
    checking: Bool = false,
    capabilities: RelayCapabilitiesSummaryFfi = RelayCapabilitiesSummaryFfi(
        nip11Status: .unknown,
        effectiveMaxEventBytes: nil,
        maxContentLength: nil,
        minPowDifficulty: nil,
        authRequired: false,
        paymentRequired: false,
        restrictedWrites: false,
        supportsNegentropy: false,
        name: nil,
        software: nil,
        version: nil
    )
) -> RelayHealthRowFfi {
    RelayHealthRowFfi(
        url: url,
        roles: roles,
        state: state,
        fault: fault,
        liveness: .connected,
        checkedAtUnix: 1_700_000_000,
        checking: checking,
        lastHealthyUnix: nil,
        unhealthySinceUnix: nil,
        consecutiveFailures: 0,
        capabilities: capabilities
    )
}

private func makeHealth(
    rows: [RelayHealthRowFfi] = [],
    warnings: [AccountRelayWarningFfi],
    highestSeverity: RelayWarningSeverityFfi?,
    activeHighestSeverity: RelayWarningSeverityFfi?
) -> AccountRelayHealthFfi {
    AccountRelayHealthFfi(
        inboxList: .published,
        rows: rows,
        warnings: warnings,
        highestSeverity: highestSeverity,
        fallsBackToDefaults: false,
        activeHighestSeverity: activeHighestSeverity
    )
}

private func makeProposal(
    scope: RelayRepairScopeFfi = .all,
    mode: RelayRepairModeFfi,
    proposalId: String,
    inboxChanges: [RelayRepairTagChangeFfi] = [],
    nip65Changes: [RelayRepairTagChangeFfi] = []
) -> RelayRepairProposalFfi {
    RelayRepairProposalFfi(
        scope: scope,
        mode: mode,
        proposalId: proposalId,
        baseInboxEventId: nil,
        baseNip65EventId: nil,
        baseInboxCreatedAt: nil,
        baseNip65CreatedAt: nil,
        inboxChanges: inboxChanges,
        nip65Changes: nip65Changes,
        adding: [],
        removing: [],
        retaining: []
    )
}

private func makeApplicableProposal(proposalId: String) -> RelayRepairProposalFfi {
    makeProposal(
        mode: .applicable,
        proposalId: proposalId,
        inboxChanges: [
            RelayRepairTagChangeFfi(
                disposition: .added,
                url: "wss://healthy.example",
                rawFields: ["relay", "wss://healthy.example"],
                roles: [.inbox],
                reason: .restoresMinimumRedundancy
            ),
        ]
    )
}

@MainActor
private final class RelayHealthDataSourceStub: RelaysViewModelDataSource {
    struct DismissCall: Equatable {
        let accountRef: String
        let kind: RelayWarningKindFfi
        let fingerprint: String
    }

    var activeAccountRef: String?
    var relayHealthSnapshot: AccountRelayHealthFfi?
    var lists: AccountRelayListsFfi = relayLists(["wss://relay.example.com"])
    var healthToLoad: AccountRelayHealthFfi = makeHealth(warnings: [], highestSeverity: nil, activeHighestSeverity: nil)

    var loadListsHandler: ((String) async throws -> AccountRelayListsFfi)?
    var classifyHandler: (([String]) async throws -> [RelayEndpointClassificationFfi])?
    var refreshHealthHandler: ((String) async throws -> AccountRelayHealthFfi)?
    var checkHandler: ((String) async throws -> AccountRelayHealthFfi)?
    var dismissHandler: ((String, RelayWarningKindFfi, String) async throws -> AccountRelayHealthFfi)?
    var clearDismissedHandler: ((String) async throws -> AccountRelayHealthFfi)?
    var proposeHandler: ((String, RelayRepairScopeFfi) async throws -> RelayRepairProposalFfi)?
    var applyHandler: ((String, RelayRepairProposalFfi) async throws -> RelayRepairApplyOutcomeFfi)?

    private(set) var lastSavedRelays: [String]?
    private(set) var dismissCalls: [DismissCall] = []
    private(set) var clearDismissedCallCount = 0
    private(set) var applyCalls: [RelayRepairProposalFfi] = []
    private(set) var committedHealthHistory: [AccountRelayHealthFfi] = []
    private(set) var presentedToasts: [Toast] = []

    init(activeAccountRef: String?) {
        self.activeAccountRef = activeAccountRef
    }

    func loadAccountRelayLists(accountRef: String) async throws -> AccountRelayListsFfi {
        if let loadListsHandler {
            return try await loadListsHandler(accountRef)
        }
        return lists
    }

    func classifyRelayEndpoints(_ endpoints: [String]) async throws -> [RelayEndpointClassificationFfi] {
        if let classifyHandler {
            return try await classifyHandler(endpoints)
        }
        return endpoints.map {
            RelayEndpointClassificationFfi(endpoint: $0, normalizedEndpoint: $0, policy: .allowed)
        }
    }

    func saveAccountRelayLists(
        accountRef _: String,
        relays: [String],
        target _: RelayListTarget,
        currentLists _: AccountRelayListsFfi?
    ) async throws -> AccountRelayListsFfi {
        lastSavedRelays = relays
        let saved = relayLists(relays)
        lists = saved
        return saved
    }

    func refreshRelayHealth(accountRef: String) async {
        let fetched: AccountRelayHealthFfi
        if let refreshHealthHandler {
            guard let next = try? await refreshHealthHandler(accountRef) else { return }
            fetched = next
        } else {
            fetched = healthToLoad
        }
        guard activeAccountRef == accountRef else { return }
        relayHealthSnapshot = fetched
    }

    func commitRelayHealth(_ health: AccountRelayHealthFfi, forAccountRef accountRef: String) {
        guard activeAccountRef == accountRef else { return }
        relayHealthSnapshot = health
        committedHealthHistory.append(health)
    }

    func checkAccountRelays(accountRef: String) async throws -> AccountRelayHealthFfi {
        if let checkHandler {
            return try await checkHandler(accountRef)
        }
        return healthToLoad
    }

    func dismissRelayWarning(
        accountRef: String,
        kind: RelayWarningKindFfi,
        affectedRelaysFingerprint: String
    ) async throws -> AccountRelayHealthFfi {
        dismissCalls.append(
            DismissCall(accountRef: accountRef, kind: kind, fingerprint: affectedRelaysFingerprint)
        )
        if let dismissHandler {
            return try await dismissHandler(accountRef, kind, affectedRelaysFingerprint)
        }
        return healthToLoad
    }

    func clearDismissedRelayWarnings(accountRef: String) async throws -> AccountRelayHealthFfi {
        clearDismissedCallCount += 1
        if let clearDismissedHandler {
            return try await clearDismissedHandler(accountRef)
        }
        return healthToLoad
    }

    func proposeRelayRepair(
        accountRef: String,
        scope: RelayRepairScopeFfi
    ) async throws -> RelayRepairProposalFfi {
        if let proposeHandler {
            return try await proposeHandler(accountRef, scope)
        }
        return makeProposal(scope: scope, mode: .noChanges, proposalId: "noop")
    }

    func applyRelayRepair(
        accountRef: String,
        proposal: RelayRepairProposalFfi
    ) async throws -> RelayRepairApplyOutcomeFfi {
        applyCalls.append(proposal)
        if let applyHandler {
            return try await applyHandler(accountRef, proposal)
        }
        return RelayRepairApplyOutcomeFfi(
            inboxPublished: true,
            nip65Published: true,
            inboxEventId: nil,
            nip65EventId: nil,
            inboxError: nil,
            nip65Error: nil,
            health: healthToLoad
        )
    }

    func present(_ toast: Toast) {
        presentedToasts.append(toast)
    }

    func enqueue(_ toast: Toast, accountRef _: String) {
        presentedToasts.append(toast)
    }
}
