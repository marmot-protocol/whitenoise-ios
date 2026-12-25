import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

@MainActor
struct AsyncReloadGateTests {
    @Test func privacyReloadStartedBeforeAuditSaveDoesNotOverwriteSavedToggle() async {
        let model = PrivacySecuritySettingsViewModel()
        let dataSource = PrivacySecuritySettingsDataSourceStub()
        let staleProjection = privacyProjection(auditEnabled: false)
        let currentProjection = privacyProjection(auditEnabled: true)
        dataSource.projectionResponses = [.suspended, .immediate(currentProjection)]
        model.usageEnabled = false
        model.auditSettings = PrivacyAuditSettingsProjection(enabled: false)

        let reloadTask = Task { @MainActor in
            await model.reload(using: dataSource)
        }
        await dataSource.waitUntilProjectionCallCount(1)

        await model.setAuditEnabled(true, using: dataSource)
        #expect(model.auditSettings?.enabled == true)

        dataSource.completeNextProjection(with: staleProjection)
        await reloadTask.value

        #expect(dataSource.projectionCallCount == 2)
        #expect(model.auditSettings?.enabled == true)
    }

    @Test func relayReloadStartedBeforeSaveDoesNotRevertSavedList() async {
        let model = RelaysViewModel()
        let dataSource = RelaysViewModelDataSourceStub()
        let staleLists = relayLists(["wss://old.example"])
        let savedLists = relayLists(["wss://new.example"])
        model.lists = staleLists
        dataSource.loadResponses = [.suspended, .immediate(savedLists)]
        dataSource.saveResponses = [.immediate(savedLists)]

        let reloadTask = Task { @MainActor in
            await model.reload(using: dataSource)
        }
        await dataSource.waitUntilLoadCallCount(1)

        let saved = await model.save(["wss://new.example"], using: dataSource)
        #expect(saved)
        #expect(model.currentRelays == ["wss://new.example"])

        dataSource.completeNextLoad(with: staleLists)
        await reloadTask.value

        #expect(dataSource.loadCallCount == 2)
        #expect(model.currentRelays == ["wss://new.example"])
    }

    @Test func inboxRelayEditsPublishOnlyTheInboxList() async {
        let model = RelaysViewModel()
        let dataSource = RelaysViewModelDataSourceStub()
        model.lists = AccountRelayListsFfi(
            complete: true,
            missing: [],
            defaultRelays: ["wss://wn.example", "wss://general.example"],
            bootstrapRelays: ["wss://wn.example"],
            nip65: RelayListFfi(kind: 10_002, relays: ["wss://wn.example", "wss://general.example"]),
            inbox: RelayListFfi(kind: 10_050, relays: ["wss://wn.example"])
        )
        #expect(model.currentInboxRelays == ["wss://wn.example"])
        model.pendingUrl = "wss://general.example"
        #expect(model.canAdd(to: .inbox))
        #expect(!model.canAdd(to: .nip65))

        let saved = await model.save(["wss://wn.example", "wss://inbox.example"], to: .inbox, using: dataSource)
        #expect(saved)
        #expect(dataSource.saveTargets == [.inbox])
        #expect(dataSource.saveRequests == [["wss://wn.example", "wss://inbox.example"]])
    }

    @Test func relaySaveRejectsRetiredEndpointBeforePublishing() async {
        let model = RelaysViewModel()
        let dataSource = RelaysViewModelDataSourceStub()
        model.lists = relayLists(["wss://old.example"])
        dataSource.classify = { endpoints in
            endpoints.map {
                RelayEndpointClassificationFfi(
                    endpoint: $0,
                    normalizedEndpoint: $0,
                    policy: .retired
                )
            }
        }

        let saved = await model.save(["wss://relay.damus.io"], using: dataSource)

        #expect(!saved)
        #expect(dataSource.saveCallCount == 0)
        #expect(dataSource.classificationRequests == [["wss://relay.damus.io"]])
        #expect(model.saveError?.contains("retired") == true)
    }

    @Test func relaySaveUsesMdkCanonicalEndpoint() async {
        let model = RelaysViewModel()
        let dataSource = RelaysViewModelDataSourceStub()
        model.lists = relayLists(["wss://old.example"])
        dataSource.classify = { endpoints in
            endpoints.map {
                RelayEndpointClassificationFfi(
                    endpoint: $0,
                    normalizedEndpoint: $0 + "/",
                    policy: .allowed
                )
            }
        }

        let saved = await model.save(["wss://new.example"], using: dataSource)

        #expect(saved)
        #expect(dataSource.saveRequests == [["wss://new.example/"]])
    }

    /// Relays that MDK stopped allowing used to block every edit of their list.
    @Test func editingAListLeavesOutRelaysThatAreNoLongerAllowed() async throws {
        let retired = ["wss://retired-a.example", "wss://retired-b.example"]
        let dataSource = RelaysViewModelDataSourceStub()
        dataSource.classify = { classify($0, retired: retired) }

        let deleting = RelaysViewModel()
        deleting.lists = relayLists(retired + ["wss://good.example"])
        deleting.deleteRelays(at: IndexSet(integer: 0), using: dataSource)
        try await eventually { dataSource.enqueuedToasts.count == 1 }
        #expect(dataSource.saveRequests == [["wss://good.example"]])
        let notice = try #require(dataSource.enqueuedToasts.first)
        #expect(notice.accountRef == "account-1")
        #expect(notice.toast.message?.contains("wss://retired-b.example") == true)
        #expect(notice.toast.message?.contains("wss://retired-a.example") == false)
        #expect(dataSource.presentedToasts.isEmpty)

        // Another app can publish the list with its addresses written differently.
        let adding = RelaysViewModel()
        adding.lists = relayLists(["WSS://Retired-A.Example", retired[1]])
        #expect(await adding.save(adding.currentRelays + ["wss://new.example"], using: dataSource))
        #expect(dataSource.saveRequests.last == ["wss://new.example"])
    }

    @Test func aNewRelayThatIsNotAllowedAndAnEmptyListAreStillRefused() async {
        let retired = ["wss://retired-a.example", "wss://retired-b.example"]
        let dataSource = RelaysViewModelDataSourceStub()
        dataSource.classify = { classify($0, retired: retired) }
        let model = RelaysViewModel()

        model.lists = relayLists(["wss://good.example"])
        #expect(await !model.save(["wss://good.example", retired[0]], using: dataSource))
        #expect(model.saveError?.contains("retired-a.example") == true)

        // It's in the account's other list, not in the one it is being added to.
        model.lists = relayLists(
            bootstrapRelays: [], nip65: ["wss://good.example", retired[0]], inbox: ["wss://good.example"])
        #expect(await !model.save(["wss://good.example", retired[0]], to: .inbox, using: dataSource))

        model.lists = relayLists(retired)
        #expect(await !model.save([retired[1]], using: dataSource))
        #expect(model.saveError == L10n.string("Keep at least one relay."))
        #expect(dataSource.saveRequests.isEmpty)
    }

    /// A queued delete reports its own result. That must not replace the notice
    /// naming the relays that the save before it left out.
    @Test(arguments: [true, false])
    func aQueuedDeleteKeepsTheNoticeAboutTheRelaysLeftOutBefore(queuedDeleteSucceeds: Bool) async {
        let dataSource = RelaysViewModelDataSourceStub()
        dataSource.classify = { classify($0, retired: ["wss://retired.example"]) }
        dataSource.saveResponses = [.suspended, .suspended]
        let model = RelaysViewModel()
        model.lists = relayLists(["wss://a.example", "wss://retired.example", "wss://b.example", "wss://c.example"])

        model.deleteRelays(at: IndexSet(integer: 0), using: dataSource)
        await dataSource.waitUntilSaveCallCount(1)
        model.deleteRelays(at: IndexSet(integer: 2), using: dataSource)
        dataSource.completeNextSave(with: relayLists(["wss://b.example", "wss://c.example"]))
        await dataSource.waitUntilSaveCallCount(2)
        if queuedDeleteSucceeds {
            dataSource.completeNextSave(with: relayLists(["wss://c.example"]))
        } else {
            dataSource.failNextSave(with: RelaysViewModelDataSourceStub.SaveError())
        }
        await dataSource.waitUntilPresentedToastCount(1)

        #expect(dataSource.enqueuedToasts.map(\.accountRef) == ["account-1"])
        #expect(dataSource.enqueuedToasts.first?.toast.message?.contains("wss://retired.example") == true)
        #expect(dataSource.presentedToasts.map(\.title) == [
            L10n.string(queuedDeleteSucceeds ? "Relay lists updated" : "Relay update failed")
        ])
    }

    @Test func deletesQueuedForBothListsEachNameWhatTheyLeftOut() async throws {
        let dataSource = RelaysViewModelDataSourceStub()
        dataSource.classify = { classify($0, retired: ["wss://old-a.example", "wss://old-b.example"]) }
        dataSource.saveResponses = [.suspended]
        let model = RelaysViewModel()
        model.lists = relayLists(
            bootstrapRelays: [], nip65: ["wss://a.example", "wss://old-a.example", "wss://b.example", "wss://c.example"],
            inbox: ["wss://a.example", "wss://old-b.example", "wss://b.example"])
        let afterFirstSave = relayLists(
            bootstrapRelays: [], nip65: ["wss://b.example", "wss://c.example"],
            inbox: ["wss://a.example", "wss://old-b.example", "wss://b.example"])
        dataSource.saveResponses += [.immediate(relayLists(
            bootstrapRelays: [], nip65: ["wss://c.example"], inbox: afterFirstSave.inbox.relays))]

        model.deleteRelays(at: IndexSet(integer: 0), using: dataSource)
        await dataSource.waitUntilSaveCallCount(1)
        model.deleteRelays(at: IndexSet(integer: 2), using: dataSource)
        model.deleteRelays(at: IndexSet(integer: 0), from: .inbox, using: dataSource)
        dataSource.completeNextSave(with: afterFirstSave)
        try await eventually { dataSource.enqueuedToasts.count == 2 }

        #expect(dataSource.saveTargets == [.nip65, .nip65, .inbox])
        #expect(dataSource.enqueuedToasts.map(\.accountRef) == ["account-1", "account-1"])
        #expect(dataSource.enqueuedToasts.first?.toast.message?.contains("wss://old-a.example") == true)
        #expect(dataSource.enqueuedToasts.last?.toast.message?.contains("wss://old-b.example") == true)
        #expect(dataSource.presentedToasts.map(\.title) == [L10n.string("Relay lists updated")])
    }

    /// The check answers for the profile that asked. Another one is open by then.
    @Test func aRelayRefusedAfterSwitchingProfilesReportsNothing() async {
        let dataSource = RelaysViewModelDataSourceStub()
        dataSource.classify = { [weak dataSource] endpoints in
            dataSource?.activeAccountRef = "account-2"
            return classify(endpoints, retired: ["wss://retired.example"])
        }
        let model = RelaysViewModel()
        model.lists = relayLists(["wss://good.example"])

        #expect(await !model.save(["wss://good.example", "wss://retired.example"], using: dataSource))
        #expect(dataSource.classificationRequests.count == 1)
        #expect(dataSource.saveRequests.isEmpty)
        #expect(model.saveError == nil)
        #expect(dataSource.presentedToasts.isEmpty && dataSource.enqueuedToasts.isEmpty)
    }

    private func classify(_ endpoints: [String], retired: [String]) -> [RelayEndpointClassificationFfi] {
        endpoints.map {
            RelayEndpointClassificationFfi(
                endpoint: $0, normalizedEndpoint: $0, policy: retired.contains($0) ? .retired : .allowed)
        }
    }

    @Test func relaySwipeDeleteQueuesSecondDeleteAgainstPostSaveList() async {
        let model = RelaysViewModel()
        let dataSource = RelaysViewModelDataSourceStub()
        model.lists = relayLists([
            "wss://a.example",
            "wss://b.example",
            "wss://c.example",
        ])
        dataSource.saveResponses = [.suspended, .suspended]

        model.deleteRelays(at: IndexSet(integer: 0), using: dataSource)
        await dataSource.waitUntilSaveCallCount(1)

        model.deleteRelays(at: IndexSet(integer: 1), using: dataSource)
        #expect(dataSource.saveRequests == [["wss://b.example", "wss://c.example"]])

        dataSource.completeNextSave(with: relayLists(["wss://b.example", "wss://c.example"]))
        await dataSource.waitUntilSaveCallCount(2)

        #expect(dataSource.saveRequests == [
            ["wss://b.example", "wss://c.example"],
            ["wss://c.example"],
        ])

        dataSource.completeNextSave(with: relayLists(["wss://c.example"]))
        await dataSource.waitUntilPresentedToastCount(2)

        #expect(model.currentRelays == ["wss://c.example"])
    }

    @Test func relaySwipeDeleteDrainsAfterInterveningExternalHealthChangeDuringSave() async {
        let model = RelaysViewModel()
        let dataSource = RelaysViewModelDataSourceStub()
        model.lists = relayLists([
            "wss://a.example",
            "wss://b.example",
            "wss://c.example",
        ])
        dataSource.saveResponses = [.suspended, .suspended]
        dataSource.loadResponses = [.immediate(relayLists([
            "wss://b.example",
            "wss://c.example",
        ]))]

        model.deleteRelays(at: IndexSet(integer: 0), using: dataSource)
        await dataSource.waitUntilSaveCallCount(1)

        // Queue a second swipe delete while the first save is in flight.
        model.deleteRelays(at: IndexSet(integer: 1), using: dataSource)

        // MDK emits RelayHealthChanged during the first save, marking lists stale
        // and scheduling a deferred reload behind actionGate.
        await model.handleExternalListChange(using: dataSource)
        #expect(model.listsStale)

        // Completing the first save runs the deferred reload first, clearing
        // listsStale, and then drains the queued second delete cleanly.
        dataSource.completeNextSave(with: relayLists(["wss://b.example", "wss://c.example"]))
        await dataSource.waitUntilSaveCallCount(2)

        #expect(dataSource.loadCallCount == 1)
        #expect(dataSource.saveRequests == [
            ["wss://b.example", "wss://c.example"],
            ["wss://c.example"],
        ])

        dataSource.completeNextSave(with: relayLists(["wss://c.example"]))
        await dataSource.waitUntilPresentedToastCount(2)

        #expect(!model.listsStale)
        #expect(model.currentRelays == ["wss://c.example"])
    }

    @Test func relaySwipeDeleteCompletesWhenExternalHealthChangeArrivesDuringHealthRefresh() async throws {
        let model = RelaysViewModel()
        let dataSource = RelaysViewModelDataSourceStub()
        model.lists = relayLists([
            "wss://a.example",
            "wss://b.example",
            "wss://c.example",
        ])
        dataSource.saveResponses = [.suspended, .suspended]
        dataSource.loadResponses = [.suspended]

        var healthRefreshContinuation: CheckedContinuation<Void, Never>?
        defer {
            healthRefreshContinuation?.resume()
            healthRefreshContinuation = nil
        }
        let healthRefreshStarted = TestLatch()
        var refreshCalls = 0
        dataSource.onRefreshRelayHealth = {
            refreshCalls += 1
            if refreshCalls == 1 {
                healthRefreshStarted.signal()
                await withCheckedContinuation { continuation in
                    healthRefreshContinuation = continuation
                }
            }
        }

        model.deleteRelays(at: IndexSet(integer: 0), using: dataSource)
        await dataSource.waitUntilSaveCallCount(1)

        // Queue a second swipe delete while the first save is in flight.
        model.deleteRelays(at: IndexSet(integer: 1), using: dataSource)

        // Complete the first save so it suspends on refreshRelayHealth while
        // actionGate is still held.
        dataSource.completeNextSave(with: relayLists(["wss://b.example", "wss://c.example"]))
        try await healthRefreshStarted.wait()

        // RelayHealthChanged arrives during refreshRelayHealth. Run in a
        // separate task so an early actionGate release fails the assertion
        // instead of hanging on the suspended load continuation.
        let externalChangeTask = Task { @MainActor in
            await model.handleExternalListChange(using: dataSource)
        }
        try await eventually {
            model.listsStale
        }
        #expect(dataSource.loadCallCount == 0)

        // Resuming refreshRelayHealth releases actionGate and starts the deferred reload.
        healthRefreshContinuation?.resume()
        healthRefreshContinuation = nil
        try await eventually {
            dataSource.loadCallCount == 1
        }
        dataSource.completeNextLoad(with: relayLists(["wss://b.example", "wss://c.example"]))
        await externalChangeTask.value

        // Deferred reload clears staleness and drains the second queued swipe delete
        // without requiring another user action.
        try await eventually {
            dataSource.saveCallCount == 2
        }
        #expect(dataSource.saveRequests == [
            ["wss://b.example", "wss://c.example"],
            ["wss://c.example"],
        ])

        dataSource.completeNextSave(with: relayLists(["wss://c.example"]))
        try await eventually {
            dataSource.presentedToasts.count == 2
        }

        #expect(!model.listsStale)
        #expect(model.currentRelays == ["wss://c.example"])
    }

    @Test func failedQueuedRelayDeleteDoesNotRetryImmediatelyAfterExternalHealthChange() async throws {
        let model = RelaysViewModel()
        let dataSource = RelaysViewModelDataSourceStub()
        model.lists = relayLists([
            "wss://a.example",
            "wss://b.example",
            "wss://c.example",
        ])
        dataSource.saveResponses = [
            .suspended,
            .suspended,
            .immediate(relayLists([
                "wss://b.example",
                "wss://c.example",
            ])),
            .immediate(relayLists([
                "wss://c.example",
            ])),
        ]
        dataSource.loadResponses = [
            .immediate(relayLists([
                "wss://b.example",
                "wss://c.example",
            ])),
            .immediate(relayLists([
                "wss://b.example",
                "wss://c.example",
            ])),
        ]

        let firstSaveTask = Task { @MainActor in
            await model.save(["wss://b.example", "wss://c.example"], using: dataSource)
        }
        try await eventually {
            dataSource.saveCallCount == 1
        }

        // Queue a second swipe delete while the first save is in flight.
        model.deleteRelays(at: IndexSet(integer: 1), using: dataSource)

        // Intervening RelayHealthChanged marks lists stale and defers reload behind actionGate.
        await model.handleExternalListChange(using: dataSource)
        #expect(model.listsStale)

        // Completing the first save runs the deferred reload once, then drains the queued delete once.
        dataSource.completeNextSave(with: relayLists([
            "wss://b.example",
            "wss://c.example",
        ]))
        try await eventually {
            dataSource.saveCallCount == 2
        }
        #expect(dataSource.loadCallCount == 1)

        // Failing the queued delete must NOT trigger an immediate third publish.
        dataSource.failNextSave(with: RelaysViewModelDataSourceStub.SaveError())
        let firstSaved = await firstSaveTask.value
        #expect(firstSaved)
        #expect(dataSource.saveCallCount == 2)
        #expect(dataSource.saveRequests == [
            ["wss://b.example", "wss://c.example"],
            ["wss://c.example"],
        ])
        #expect(model.saveError == "Save failed")

        // An unrelated external health event reloads lists without retrying the failed deletion.
        await model.handleExternalListChange(using: dataSource)
        #expect(dataSource.loadCallCount == 2)
        #expect(dataSource.saveCallCount == 2)

        // Only the next successful manual save retries the failed queued deletion.
        let manualSaved = await model.save([
            "wss://b.example",
            "wss://c.example",
        ], using: dataSource)
        #expect(manualSaved)
        #expect(dataSource.saveCallCount == 4)
        #expect(dataSource.saveRequests == [
            ["wss://b.example", "wss://c.example"],
            ["wss://c.example"],
            ["wss://b.example", "wss://c.example"],
            ["wss://c.example"],
        ])
        #expect(model.currentRelays == ["wss://c.example"])
    }

    @Test func failedQueuedRelayDeleteRetriesAfterNextSuccessfulSave() async {
        let model = RelaysViewModel()
        let dataSource = RelaysViewModelDataSourceStub()
        model.lists = relayLists([
            "wss://a.example",
            "wss://b.example",
            "wss://c.example",
        ])
        dataSource.saveResponses = [
            .suspended,
            .suspended,
            .immediate(relayLists([
                "wss://b.example",
                "wss://c.example",
            ])),
            .immediate(relayLists([
                "wss://c.example",
            ])),
        ]

        model.deleteRelays(at: IndexSet(integer: 0), using: dataSource)
        await dataSource.waitUntilSaveCallCount(1)

        model.deleteRelays(at: IndexSet(integer: 1), using: dataSource)
        dataSource.completeNextSave(with: relayLists([
            "wss://b.example",
            "wss://c.example",
        ]))
        await dataSource.waitUntilSaveCallCount(2)

        #expect(dataSource.saveRequests == [
            ["wss://b.example", "wss://c.example"],
            ["wss://c.example"],
        ])
        #expect(model.currentRelays == ["wss://b.example", "wss://c.example"])

        dataSource.failNextSave(with: RelaysViewModelDataSourceStub.SaveError())
        await dataSource.waitUntilPresentedToastCount(2)
        #expect(model.saveError == "Save failed")

        let saved = await model.save([
            "wss://b.example",
            "wss://c.example",
        ], using: dataSource)

        #expect(saved)
        #expect(dataSource.saveRequests == [
            ["wss://b.example", "wss://c.example"],
            ["wss://c.example"],
            ["wss://b.example", "wss://c.example"],
            ["wss://c.example"],
        ])
        #expect(model.currentRelays == ["wss://c.example"])
    }

    @Test func failedQueuedRelayDeleteDoesNotRemoveRelayReintroducedByNewerSave() async {
        let model = RelaysViewModel()
        let dataSource = RelaysViewModelDataSourceStub()
        model.lists = relayLists([
            "wss://a.example",
            "wss://b.example",
            "wss://c.example",
        ])
        dataSource.saveResponses = [
            .suspended,
            .suspended,
            .immediate(relayLists([
                "wss://b.example",
                "wss://c.example",
                "wss://d.example",
            ])),
        ]

        model.deleteRelays(at: IndexSet(integer: 0), using: dataSource)
        await dataSource.waitUntilSaveCallCount(1)

        model.deleteRelays(at: IndexSet(integer: 1), using: dataSource)
        dataSource.completeNextSave(with: relayLists([
            "wss://b.example",
            "wss://c.example",
        ]))
        await dataSource.waitUntilSaveCallCount(2)

        dataSource.failNextSave(with: RelaysViewModelDataSourceStub.SaveError())
        await dataSource.waitUntilPresentedToastCount(2)

        let saved = await model.save([
            "wss://b.example",
            "wss://c.example",
            "wss://d.example",
        ], using: dataSource)

        #expect(saved)
        #expect(dataSource.saveRequests == [
            ["wss://b.example", "wss://c.example"],
            ["wss://c.example"],
            ["wss://b.example", "wss://c.example", "wss://d.example"],
        ])
        #expect(model.currentRelays == ["wss://b.example", "wss://c.example", "wss://d.example"])
    }
}

@MainActor
private final class PrivacySecuritySettingsDataSourceStub: PrivacySecuritySettingsViewModelDataSource {
    var activeAccountRef: String? = "account-1"
    var projectionResponses: [SuspendingResponse<PrivacySecuritySettingsProjection?>] = []
    private(set) var projectionCallCount = 0

    private var projectionWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var projectionContinuations: [CheckedContinuation<PrivacySecuritySettingsProjection?, Error>] = []

    func privacySecuritySettingsProjection() async throws -> PrivacySecuritySettingsProjection? {
        projectionCallCount += 1
        resumeProjectionWaiters()
        guard !projectionResponses.isEmpty else { return nil }
        switch projectionResponses.removeFirst() {
        case .immediate(let projection):
            return projection
        case .suspended:
            return try await withCheckedThrowingContinuation { continuation in
                projectionContinuations.append(continuation)
            }
        }
    }

    func auditLogFileRows() async throws -> [AuditFileRow]? {
        []
    }

    func deleteAllAuditLogFiles() async throws {}

    func setAuditLogEnabled(_ enabled: Bool) async throws -> AuditLogSettingsFfi {
        AuditLogSettingsFfi(enabled: enabled)
    }

    func waitUntilProjectionCallCount(_ count: Int) async {
        guard projectionCallCount < count else { return }
        await withCheckedContinuation { continuation in
            projectionWaiters.append((count, continuation))
        }
    }

    func completeNextProjection(with projection: PrivacySecuritySettingsProjection?) {
        projectionContinuations.removeFirst().resume(returning: projection)
    }

    private func resumeProjectionWaiters() {
        let ready = projectionWaiters.filter { projectionCallCount >= $0.0 }
        projectionWaiters.removeAll { projectionCallCount >= $0.0 }
        ready.forEach { $0.1.resume() }
    }
}

@MainActor
private final class RelaysViewModelDataSourceStub: RelaysViewModelDataSource {
    struct SaveError: LocalizedError {
        var errorDescription: String? { "Save failed" }
    }

    var activeAccountRef: String? = "account-1"
    var relayHealthSnapshot: AccountRelayHealthFfi?
    var loadResponses: [SuspendingResponse<AccountRelayListsFfi>] = []
    var saveResponses: [SuspendingResponse<AccountRelayListsFfi>] = []
    var classify: (([String]) -> [RelayEndpointClassificationFfi])?
    var onRefreshRelayHealth: (() async -> Void)?
    private(set) var loadCallCount = 0
    private(set) var saveCallCount = 0
    private(set) var classificationRequests: [[String]] = []
    private(set) var saveRequests: [[String]] = []
    private(set) var saveTargets: [RelayListTarget] = []
    private(set) var presentedToasts: [Toast] = []
    private(set) var enqueuedToasts: [(toast: Toast, accountRef: String)] = []

    private var loadWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var saveWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var toastWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var loadContinuations: [CheckedContinuation<AccountRelayListsFfi, Error>] = []
    private var saveContinuations: [CheckedContinuation<AccountRelayListsFfi, Error>] = []

    func loadAccountRelayLists(accountRef _: String) async throws -> AccountRelayListsFfi {
        loadCallCount += 1
        resumeLoadWaiters()
        guard !loadResponses.isEmpty else { return relayLists([]) }
        switch loadResponses.removeFirst() {
        case .immediate(let lists):
            return lists
        case .suspended:
            return try await withCheckedThrowingContinuation { continuation in
                loadContinuations.append(continuation)
            }
        }
    }

    func classifyRelayEndpoints(
        _ endpoints: [String]
    ) async throws -> [RelayEndpointClassificationFfi] {
        classificationRequests.append(endpoints)
        if let classify {
            return classify(endpoints)
        }
        return endpoints.map {
            RelayEndpointClassificationFfi(
                endpoint: $0,
                normalizedEndpoint: $0,
                policy: .allowed
            )
        }
    }

    func saveAccountRelayLists(
        accountRef _: String,
        relays: [String],
        target: RelayListTarget,
        currentLists _: AccountRelayListsFfi?
    ) async throws -> AccountRelayListsFfi {
        saveCallCount += 1
        saveRequests.append(relays)
        saveTargets.append(target)
        resumeSaveWaiters()
        guard !saveResponses.isEmpty else { return relayLists(relays) }
        switch saveResponses.removeFirst() {
        case .immediate(let lists):
            return lists
        case .suspended:
            return try await withCheckedThrowingContinuation { continuation in
                saveContinuations.append(continuation)
            }
        }
    }

    func present(_ toast: Toast) {
        presentedToasts.append(toast)
        resumeToastWaiters()
    }

    func enqueue(_ toast: Toast, accountRef: String) {
        enqueuedToasts.append((toast, accountRef))
    }

    func refreshRelayHealth(accountRef _: String) async {
        await onRefreshRelayHealth?()
    }

    func commitRelayHealth(_ health: AccountRelayHealthFfi, forAccountRef _: String) {
        relayHealthSnapshot = health
    }

    func checkAccountRelays(accountRef _: String) async throws -> AccountRelayHealthFfi {
        emptyHealth()
    }

    func dismissRelayWarning(
        accountRef _: String,
        kind _: RelayWarningKindFfi,
        affectedRelaysFingerprint _: String
    ) async throws -> AccountRelayHealthFfi {
        emptyHealth()
    }

    func clearDismissedRelayWarnings(accountRef _: String) async throws -> AccountRelayHealthFfi {
        emptyHealth()
    }

    func proposeRelayRepair(
        accountRef _: String,
        scope: RelayRepairScopeFfi
    ) async throws -> RelayRepairProposalFfi {
        RelayRepairProposalFfi(
            scope: scope,
            mode: .noChanges,
            proposalId: "",
            baseInboxEventId: nil,
            baseNip65EventId: nil,
            baseInboxCreatedAt: nil,
            baseNip65CreatedAt: nil,
            inboxChanges: [],
            nip65Changes: [],
            adding: [],
            removing: [],
            retaining: []
        )
    }

    func applyRelayRepair(
        accountRef _: String,
        proposal _: RelayRepairProposalFfi
    ) async throws -> RelayRepairApplyOutcomeFfi {
        RelayRepairApplyOutcomeFfi(
            inboxPublished: false,
            nip65Published: false,
            inboxEventId: nil,
            nip65EventId: nil,
            inboxError: nil,
            nip65Error: nil,
            health: emptyHealth()
        )
    }

    private func emptyHealth() -> AccountRelayHealthFfi {
        AccountRelayHealthFfi(
            inboxList: .unknown,
            rows: [],
            warnings: [],
            highestSeverity: nil,
            fallsBackToDefaults: false,
            activeHighestSeverity: nil
        )
    }

    func waitUntilLoadCallCount(_ count: Int) async {
        guard loadCallCount < count else { return }
        await withCheckedContinuation { continuation in
            loadWaiters.append((count, continuation))
        }
    }

    func waitUntilSaveCallCount(_ count: Int) async {
        guard saveCallCount < count else { return }
        await withCheckedContinuation { continuation in
            saveWaiters.append((count, continuation))
        }
    }

    func waitUntilPresentedToastCount(_ count: Int) async {
        guard presentedToasts.count < count else { return }
        await withCheckedContinuation { continuation in
            toastWaiters.append((count, continuation))
        }
    }

    func completeNextLoad(with lists: AccountRelayListsFfi) {
        loadContinuations.removeFirst().resume(returning: lists)
    }

    func completeNextSave(with lists: AccountRelayListsFfi) {
        saveContinuations.removeFirst().resume(returning: lists)
    }

    func failNextSave(with error: any Error) {
        saveContinuations.removeFirst().resume(throwing: error)
    }

    private func resumeLoadWaiters() {
        let ready = loadWaiters.filter { loadCallCount >= $0.0 }
        loadWaiters.removeAll { loadCallCount >= $0.0 }
        ready.forEach { $0.1.resume() }
    }

    private func resumeSaveWaiters() {
        let ready = saveWaiters.filter { saveCallCount >= $0.0 }
        saveWaiters.removeAll { saveCallCount >= $0.0 }
        ready.forEach { $0.1.resume() }
    }

    private func resumeToastWaiters() {
        let ready = toastWaiters.filter { presentedToasts.count >= $0.0 }
        toastWaiters.removeAll { presentedToasts.count >= $0.0 }
        ready.forEach { $0.1.resume() }
    }
}

private enum SuspendingResponse<Value> {
    case immediate(Value)
    case suspended
}

private func privacyProjection(auditEnabled: Bool) -> PrivacySecuritySettingsProjection {
    PrivacySecuritySettingsProjection(
        usageEnabled: false,
        auditSettings: PrivacyAuditSettingsProjection(enabled: auditEnabled),
        auditFileRows: []
    )
}
