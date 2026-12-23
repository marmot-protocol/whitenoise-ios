import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

@MainActor
@Suite("Relay health and repair")
struct RelayHealthAndRepairTests {

    // MARK: - Warning Presentation & Severity Sorting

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

        // Every warning kind has its own clear title.
        #expect(Set(titles).count == kinds.count)

        // Observed/recommended metrics are surfaced in the formatted copy.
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
        #expect(RelayHealthPresentation.dismissedWarnings(from: health).map(\.kind) == [.nip65RelayUnreachable])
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
    }

    // MARK: - Chats Critical Banner Gating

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
        #expect(bannerNoAllowed?.title == L10n.string("No working inbox relay"))
        #expect(bannerNoAllowed?.actionTitle == L10n.string("Fix Relays"))

        let criticalUnreachable = makeHealth(
            warnings: [makeWarning(kind: .allInboxRelaysUnreachable, severity: .critical, observedValue: 43_200, recommendedValue: 43_200)],
            highestSeverity: .critical,
            activeHighestSeverity: .critical
        )
        let bannerUnreachable = RelayHealthPresentation.criticalBanner(for: criticalUnreachable)
        #expect(bannerUnreachable != nil)
        #expect(bannerUnreachable?.title == L10n.string("Inbox relays unreachable"))
    }

    // MARK: - Warning Dismissal & Restore

    @Test func nonCriticalWarningDismissesAndRestoresWhileCriticalIsNeverDismissible() async {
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
        stub.health = initialHealth
        stub.dismissHandler = { _, _, _ in afterDismissHealth }
        stub.clearDismissedHandler = { _ in initialHealth }

        await model.reload(using: stub)
        #expect(model.activeWarnings.count == 2)

        // Critical warnings must never invoke dismissRelayWarning.
        let criticalItem = try! #require(model.activeWarnings.first { $0.severity == .critical })
        #expect(!criticalItem.isDismissible)
        let criticalResult = await model.dismissWarning(criticalItem, using: stub)
        #expect(!criticalResult)
        #expect(stub.dismissCalls.isEmpty)

        // Non-critical warnings invoke dismissRelayWarning with exact kind and fingerprint.
        let warningItem = try! #require(model.activeWarnings.first { $0.severity == .warning })
        #expect(warningItem.isDismissible)
        let warningResult = await model.dismissWarning(warningItem, using: stub)
        #expect(warningResult)
        #expect(stub.dismissCalls.count == 1)
        #expect(stub.dismissCalls[0].kind == .inboxRelayFailing)
        #expect(stub.dismissCalls[0].fingerprint == "fp-warn")
        #expect(model.activeWarnings.count == 1)
        #expect(model.dismissedWarnings.count == 1)

        // Restore dismissed warnings clears snoozes.
        let restored = await model.clearDismissedWarnings(using: stub)
        #expect(restored)
        #expect(stub.clearDismissedCallCount == 1)
        #expect(model.activeWarnings.count == 2)
        #expect(model.dismissedWarnings.isEmpty)
    }

    // MARK: - Explicit Check Relays & RelayCheckRunning

    @Test func checkRelaysHandlesRelayCheckRunningGracefullyWithoutErrorToast() async {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        let checkingHealth = makeHealth(
            rows: [makeRow(url: "wss://a.example", roles: [.inbox], state: .unchecked, checking: true)],
            warnings: [],
            highestSeverity: nil,
            activeHighestSeverity: nil
        )
        stub.health = checkingHealth
        stub.checkHandler = { _ in throw MarmotKitError.RelayCheckRunning }

        await model.checkRelays(using: stub)

        #expect(!model.isCheckingRelays)
        #expect(stub.presentedToasts.isEmpty)
        #expect(model.checkStatusMessage == UserFacingError.message(for: MarmotKitError.RelayCheckRunning))
        #expect(model.health == checkingHealth)
        #expect(stub.loadHealthCallCount >= 1)
    }

    // MARK: - Consent-Gated Relay Repair Flows

    @Test func repairReasonDescriptionsCoverAllReasonsAndLosslessDiffPreservesUnknownTags() {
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
                    rawFields: ["relay", "wss://default.example"],
                    roles: [.inbox],
                    reason: .restoresMinimumRedundancy
                ),
                RelayRepairTagChangeFfi(
                    disposition: .retained,
                    url: nil,
                    rawFields: ["client", "custom-tag"],
                    roles: [],
                    reason: nil
                ),
            ],
            nip65Changes: []
        )
        let presentation = RelayRepairProposalPresentation(proposal: proposal)
        #expect(presentation.canApply)
        #expect(presentation.inboxRows.count == 3)
        #expect(presentation.inboxRows[0].kind == .removed)
        #expect(presentation.inboxRows[0].reasonText == RelayRepairProposalPresentation.reasonDescription(for: .retired))
        #expect(presentation.inboxRows[1].kind == .added)
        #expect(presentation.inboxRows[1].reasonText == RelayRepairProposalPresentation.reasonDescription(for: .restoresMinimumRedundancy))
        #expect(presentation.inboxRows[2].isOtherTag)
        #expect(presentation.inboxRows[2].title == L10n.string("Other entry"))
        #expect(presentation.inboxRows[2].detail == "client custom-tag")
    }

    @Test func applicableRepairRequiresExplicitConfirmationAndHandlesPartialPublishOutcome() async {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        let proposal = makeProposal(mode: .applicable, proposalId: "prop-1")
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
        #expect(model.health == updatedHealth)
        #expect(model.lists == updatedLists)
        #expect(model.repairOutcome?.kind == .partialFailure)
        #expect(model.repairOutcome?.nip65Error == "relay timeout")
        #expect(model.repairOutcome?.inboxError == nil)
        #expect(stub.publishedHealthHistory.last == updatedHealth)
    }

    @Test func manualReviewProposalNeverCallsApplyRelayRepair() async {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-1")
        stub.proposeHandler = { _, _ in
            makeProposal(mode: .manualReview, proposalId: "prop-manual")
        }

        await model.proposeRepair(scope: .all, using: stub)
        #expect(model.repairProposal?.isManualReview == true)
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
        let firstProposal = makeProposal(mode: .applicable, proposalId: "prop-v1")
        let refreshedProposal = makeProposal(mode: .applicable, proposalId: "prop-v2")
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

        // First apply hits StaleRelayRepairProposal: must NOT auto-retry apply,
        // must refresh proposal to v2 and show stale notice for fresh consent.
        let firstAttempt = await model.applyConfirmedRepair(using: stub)
        #expect(!firstAttempt)
        #expect(stub.applyCalls.map(\.proposalId) == ["prop-v1"])
        #expect(proposeCount == 2)
        #expect(model.repairProposal?.proposal.proposalId == "prop-v2")
        #expect(model.staleProposalNotice == UserFacingError.message(for: MarmotKitError.StaleRelayRepairProposal))

        // Explicit second confirmation applies v2 cleanly.
        let secondAttempt = await model.applyConfirmedRepair(using: stub)
        #expect(secondAttempt)
        #expect(stub.applyCalls.map(\.proposalId) == ["prop-v1", "prop-v2"])
        #expect(model.repairProposal == nil)
        #expect(model.staleProposalNotice == nil)
        #expect(model.repairOutcome == nil)
    }

    // MARK: - Account-Switch Isolation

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
        stub.proposeHandler = { _, _ in
            makeProposal(mode: .applicable, proposalId: "prop-acct-a")
        }

        await model.proposeRepair(scope: .all, using: stub)
        #expect(model.repairProposal?.proposal.proposalId == "prop-acct-a")

        let checkTask = Task { @MainActor in
            await model.checkRelays(using: stub)
        }
        try await checkStarted.wait()

        // Switch to acct-b while acct-a's check is in flight and proposal is staged.
        stub.activeAccountRef = "acct-b"
        stub.health = acctBHealth
        model.resetForAccountChangeIfNeeded(to: "acct-b")

        #expect(model.health == nil)
        #expect(model.repairProposal == nil)
        #expect(!model.isCheckingRelays)

        // Late completion from acct-a's check must be discarded and never leak into acct-b.
        checkContinuation?.resume(returning: acctAHealth)
        await checkTask.value

        #expect(model.health == nil)
        #expect(stub.publishedHealthHistory.isEmpty)

        // Reloading acct-b reflects only acct-b's healthy state.
        await model.reloadHealth(using: stub)
        #expect(model.health == acctBHealth)
        #expect(stub.publishedHealthHistory == [acctBHealth])
    }

    @Test func applyConfirmedRepairRefusesStaleProposalAfterAccountSwitchEvenBeforeReset() async {
        let model = RelaysViewModel()
        let stub = RelayHealthDataSourceStub(activeAccountRef: "acct-a")
        stub.proposeHandler = { _, _ in
            makeProposal(mode: .applicable, proposalId: "prop-acct-a")
        }

        await model.proposeRepair(scope: .all, using: stub)
        #expect(model.repairProposal?.proposal.proposalId == "prop-acct-a")

        // Active account flips before resetForAccountChangeIfNeeded fires.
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

        let partial = RelayRepairApplyOutcomePresentation(
            outcome: RelayRepairApplyOutcomeFfi(
                inboxPublished: false,
                nip65Published: true,
                inboxEventId: nil,
                nip65EventId: "n",
                inboxError: "inbox publish refused",
                nip65Error: nil,
                health: healthy
            )
        )
        #expect(partial.kind == .partialFailure)
        #expect(partial.inboxError == "inbox publish refused")
        #expect(partial.nip65Error == nil)

        let totalFailure = RelayRepairApplyOutcomePresentation(
            outcome: RelayRepairApplyOutcomeFfi(
                inboxPublished: false,
                nip65Published: false,
                inboxEventId: nil,
                nip65EventId: nil,
                inboxError: "inbox timeout",
                nip65Error: "nip65 timeout",
                health: healthy
            )
        )
        #expect(totalFailure.kind == .failed)
        #expect(totalFailure.inboxError == "inbox timeout")
        #expect(totalFailure.nip65Error == "nip65 timeout")
    }
}

// MARK: - Fixtures & Stub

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

@MainActor
private final class RelayHealthDataSourceStub: RelaysViewModelDataSource {
    struct DismissCall: Equatable {
        let accountRef: String
        let kind: RelayWarningKindFfi
        let fingerprint: String
    }

    var activeAccountRef: String?
    var lists: AccountRelayListsFfi = relayLists(["wss://relay.example.com"])
    var health: AccountRelayHealthFfi = makeHealth(warnings: [], highestSeverity: nil, activeHighestSeverity: nil)

    var checkHandler: ((String) async throws -> AccountRelayHealthFfi)?
    var dismissHandler: ((String, RelayWarningKindFfi, String) async throws -> AccountRelayHealthFfi)?
    var clearDismissedHandler: ((String) async throws -> AccountRelayHealthFfi)?
    var proposeHandler: ((String, RelayRepairScopeFfi) async throws -> RelayRepairProposalFfi)?
    var applyHandler: ((String, RelayRepairProposalFfi) async throws -> RelayRepairApplyOutcomeFfi)?

    private(set) var loadHealthCallCount = 0
    private(set) var dismissCalls: [DismissCall] = []
    private(set) var clearDismissedCallCount = 0
    private(set) var applyCalls: [RelayRepairProposalFfi] = []
    private(set) var publishedHealthHistory: [AccountRelayHealthFfi] = []
    private(set) var presentedToasts: [Toast] = []

    init(activeAccountRef: String?) {
        self.activeAccountRef = activeAccountRef
    }

    func loadAccountRelayLists(accountRef _: String) async throws -> AccountRelayListsFfi {
        lists
    }

    func classifyRelayEndpoints(_ endpoints: [String]) async throws -> [RelayEndpointClassificationFfi] {
        endpoints.map {
            RelayEndpointClassificationFfi(endpoint: $0, normalizedEndpoint: $0, policy: .allowed)
        }
    }

    func saveAccountRelayLists(
        accountRef _: String,
        relays: [String],
        target _: RelayListTarget,
        currentLists _: AccountRelayListsFfi?
    ) async throws -> AccountRelayListsFfi {
        relayLists(relays)
    }

    func loadAccountRelayHealth(accountRef _: String) async throws -> AccountRelayHealthFfi {
        loadHealthCallCount += 1
        return health
    }

    func checkAccountRelays(accountRef: String) async throws -> AccountRelayHealthFfi {
        if let checkHandler {
            return try await checkHandler(accountRef)
        }
        return health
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
        return health
    }

    func clearDismissedRelayWarnings(accountRef: String) async throws -> AccountRelayHealthFfi {
        clearDismissedCallCount += 1
        if let clearDismissedHandler {
            return try await clearDismissedHandler(accountRef)
        }
        return health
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
            health: health
        )
    }

    func publishRelayHealth(_ health: AccountRelayHealthFfi, forAccountRef _: String) {
        publishedHealthHistory.append(health)
    }

    func present(_ toast: Toast) {
        presentedToasts.append(toast)
    }
}
