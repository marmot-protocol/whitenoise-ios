import Foundation
import Synchronization
import Testing
@testable import MarmotKit
@testable import whitenoise_ios

@MainActor
struct ProxySettingsModelTests {
    private let torStatus = NetworkStatusFfi(
        mode: .required, proxyEndpoint: "192.168.1.20:9050", authenticated: false, torEgress: true
    )
    private let torWithLogin = NetworkStatusFfi(
        mode: .required, proxyEndpoint: "192.168.1.20:9050", authenticated: true, torEgress: true
    )

    private func model(
        _ scripted: ScriptedPolicyCalls,
        store: NetworkSettingsStore? = nil,
        onWelcome: Bool = false
    ) -> ProxySettingsModel {
        ProxySettingsModel(
            store: store ?? .test(calls: scripted.calls),
            keepsDraftUntilWelcomeExit: onWelcome,
            target: { .root(path: "/unused") }
        )
    }

    private func chooseTor(_ model: ProxySettingsModel, endpoint: String = "192.168.1.20:9050") {
        model.setKind(.tor)
        model.setEndpoint(endpoint)
    }

    // MARK: Loading

    @Test func freshInstallStartsOffWithNothingToSave() async {
        let model = model(ScriptedPolicyCalls([]))

        await model.load()

        #expect(model.loadState == .loaded)
        #expect(model.draft == .direct)
        #expect(!model.canSave)
        #expect(!model.routeInUseDiffers)
    }

    @Test func startsFromTheSavedChoice() async {
        let model = model(ScriptedPolicyCalls([], saved: .success(torStatus)))

        await model.load()

        #expect(model.draft.kind == .tor)
        #expect(model.draft.endpoint == "192.168.1.20:9050")
        #expect(!model.hasChanges)
    }

    @Test func aSavedLoginIsKnownButNeverShown() async {
        let model = model(ScriptedPolicyCalls([], saved: .success(torWithLogin)))

        await model.load()

        #expect(model.hasStoredLogin)
        #expect(model.draft.usesLogin && model.draft.username.isEmpty && model.draft.password.isEmpty)
        // Testing or saving needs the login typed again, or the login off.
        #expect(!model.canCheck)
        model.setUsesLogin(false)
        #expect(model.canSave)
    }

    @Test func unreadableSavedPolicyStartsFromTheRouteInUseAndCanBeReplaced() async {
        let scripted = ScriptedPolicyCalls(
            [.success(.installed)], live: torStatus,
            saved: .failure(.NetworkPolicyUnavailable(details: "stored credential does not open"))
        )
        let model = model(scripted)

        await model.load()

        #expect(model.loadState == .savedUnreadable)
        #expect(model.draft.kind == .tor)
        // Saving what is shown replaces the policy that can't be read.
        #expect(model.canSave)
        #expect(await model.save())
        #expect(scripted.saved.withLock { $0.count } == 1)
    }

    @Test func offAfterAnUnreadablePolicyNeedsAClearYes() async {
        let scripted = ScriptedPolicyCalls(
            [], saved: .failure(.NetworkPolicyUnavailable(details: "the network policy key is missing from the keyring"))
        )
        let model = model(scripted)
        await model.load()

        // Off is only where the screen starts; the policy may have been Tor.
        #expect(model.draft.kind == .direct)
        #expect(model.savingConnectsDirectlyUnasked)

        chooseTor(model)
        #expect(!model.savingConnectsDirectlyUnasked)
    }

    @Test func offNeedsNoQuestionWhenItWasReadOrChosen() async {
        let readable = model(ScriptedPolicyCalls([]))
        await readable.load()
        #expect(!readable.savingConnectsDirectlyUnasked)

        // Unreadable, but the route in use is Tor: picking Off is a choice.
        let unreadable = model(ScriptedPolicyCalls(
            [], live: torStatus, saved: .failure(.NetworkPolicyUnavailable(details: "stored credential does not open"))
        ))
        await unreadable.load()
        unreadable.setKind(.direct)
        #expect(!unreadable.savingConnectsDirectlyUnasked)
    }

    @Test func aSaveReportsWhatMDKAnswered() async {
        let model = model(ScriptedPolicyCalls([.success(.savedForRestart)]))
        await model.load()
        chooseTor(model)

        #expect(await model.save())

        #expect(model.savedResult == .savedForRestart)
    }

    @Test func aHeldRootSaysSoAndOffersNothingToSave() async {
        let scripted = ScriptedPolicyCalls(
            [], live: torStatus, saved: .failure(.NetworkPolicyUnavailable(details: "a client is open on this root"))
        )
        let model = model(scripted)

        await model.load()

        #expect(model.loadState == .busy)
        model.setKind(.direct)
        #expect(!model.canSave)
    }

    // MARK: Editing

    @Test func saveNeedsAChangeTheProxyCanUse() async {
        let model = model(ScriptedPolicyCalls([]))
        await model.load()

        model.setKind(.tor)
        #expect(!model.canSave)
        model.setEndpoint("tor.lan:9050")
        #expect(!model.canSave)
        model.setEndpoint("192.168.1.20:9050")
        #expect(model.canSave)
    }

    @Test func aHiddenLoginIsNotKeptOrCountedAsAChange() async {
        let model = model(ScriptedPolicyCalls([], saved: .success(torStatus)))
        await model.load()

        model.setUsesLogin(true)
        model.setUsername("whitenoise")
        model.setPassword("circuit-a")
        model.setUsesLogin(false)

        #expect(model.draft.username.isEmpty && model.draft.password.isEmpty)
        #expect(!model.hasChanges)
    }

    @Test func choosingOffDropsATypedLogin() async {
        let model = model(ScriptedPolicyCalls([]))
        await model.load()
        chooseTor(model)
        model.setUsesLogin(true)
        model.setUsername("whitenoise")
        model.setPassword("circuit-a")

        model.setKind(.direct)

        #expect(model.draft.username.isEmpty && model.draft.password.isEmpty)
    }

    @Test func anAddressWrittenDifferentlyIsTheSameAddress() async {
        let saved = NetworkStatusFfi(mode: .required, proxyEndpoint: "[fd00::20]:1080", authenticated: false, torEgress: false)
        let model = model(ScriptedPolicyCalls([], saved: .success(saved), live: saved))
        await model.load()

        model.setEndpoint("[FD00:0:0::20]:1080")

        #expect(!model.hasChanges)
        #expect(!model.routeInUseDiffers)
    }

    // MARK: Saving

    @Test func successfulSaveLeavesNothingUnsaved() async {
        let scripted = ScriptedPolicyCalls([.success(.installed)])
        let model = model(scripted)
        await model.load()
        chooseTor(model)

        #expect(await model.save())

        #expect(!model.hasChanges)
        #expect(model.saveFailure == nil)
        #expect(model.store.savedKind == .tor)
        #expect(scripted.saved.withLock { $0.map(\.proxyEndpoint) } == ["192.168.1.20:9050"])
    }

    @Test func aSaveRemembersWhatItSavedEvenIfTheDraftChangedMeanwhile() async {
        let (answers, answer) = AsyncStream<Void>.makeStream()
        var calls = NetworkPolicyCalls.inert
        calls.saveOnRoot = { _, _ in
            for await _ in answers { break }
            return .installed
        }
        let model = ProxySettingsModel(store: .test(calls: calls), keepsDraftUntilWelcomeExit: false, target: { .root(path: "/unused") })
        await model.load()
        chooseTor(model)

        let save = Task { await model.save() }
        while !model.isSaving { await Task.yield() }
        model.setKind(.direct)
        answer.yield()

        #expect(await save.value)
        // Off was never saved, so it still counts as a change.
        #expect(model.hasChanges)
        #expect(model.original.kind == .tor)
    }

    @Test func failedSaveKeepsTheDraftAndSaysWhy() async {
        let scripted = ScriptedPolicyCalls([.failure(.NetworkPolicyUnavailable(details: "a client is open on this root"))])
        let model = model(scripted)
        await model.load()
        model.setKind(.socks5)
        model.setEndpoint("[fd00::20]:1080")
        let draft = model.draft

        #expect(!(await model.save()))

        #expect(model.draft == draft)
        #expect(model.hasChanges)
        #expect(model.saveFailure == .busy)
    }

    @Test func onWelcomeSaveKeepsTheChoiceForTheExitAndNeverCallsMDK() async throws {
        let scripted = ScriptedPolicyCalls([.success(.installed)])
        let store = NetworkSettingsStore.test(calls: scripted.calls)
        let first = model(scripted, store: store, onWelcome: true)
        await first.load()
        chooseTor(first, endpoint: "192.168.1.2:9050")
        #expect(await first.save())

        // A second change on Welcome needs no restart either.
        let second = model(scripted, store: store, onWelcome: true)
        await second.load()
        #expect(second.draft.endpoint == "192.168.1.2:9050")
        second.setEndpoint("192.168.1.20:9050")
        #expect(await second.save())

        #expect(scripted.saved.withLock { $0.isEmpty })
        #expect(store.savedKind == .tor)
        #expect(!store.restartPending)

        #expect(try await store.commitForWelcomeExit(on: .root(path: "/unused")).get() == .installed)
        #expect(scripted.saved.withLock { $0.map(\.proxyEndpoint) } == ["192.168.1.20:9050"])
        #expect(store.welcomeDraft == nil)
    }

    @Test func afterAnEraseTheRouteInUseShowsWithoutClaimingASavedLogin() async {
        let model = model(ScriptedPolicyCalls([], live: torWithLogin), onWelcome: true)

        await model.load()

        #expect(model.draft.kind == .tor)
        #expect(model.draft.problem == .savedLoginNeedsReentry)
        #expect(!model.hasStoredLogin)
    }

    // MARK: Test Connection

    @Test func aTestResultBelongsToTheDraftItTested() async {
        let scripted = ScriptedPolicyCalls([], check: .notTor)
        let model = model(scripted)
        await model.load()
        chooseTor(model)

        #expect(await model.check() == .notTor)
        #expect(model.currentCheck == .notTor)
        #expect(scripted.checked.withLock { $0.map(\.torEgress) } == [true])

        model.setEndpoint("192.168.1.21:9050")
        #expect(model.currentCheck == nil)
    }

    @Test func directNeedsNoTest() async {
        let scripted = ScriptedPolicyCalls([])
        let model = model(scripted)
        await model.load()

        #expect(await model.check() == nil)

        #expect(!model.canCheck)
        #expect(scripted.checked.withLock { $0.isEmpty })
    }

    // MARK: Route in use

    @Test func aDraftThatDiffersFromTheRouteInUseWaitsForAReopen() async {
        let model = model(ScriptedPolicyCalls([], saved: .success(torStatus), live: torStatus))
        await model.load()
        #expect(!model.routeInUseDiffers)

        model.setEndpoint("192.168.1.21:9050")
        #expect(model.routeInUseDiffers)

        model.setEndpoint("192.168.1.20:9050")
        model.setUsesLogin(true)
        #expect(model.routeInUseDiffers)

        model.setKind(.direct)
        #expect(model.routeInUseDiffers)
    }

    @Test func aSavedChangeKeepsSayingItWaitsForAReopen() async {
        let scripted = ScriptedPolicyCalls([.success(.savedForRestart)], live: torStatus)
        let model = model(scripted)
        await model.load()
        model.setKind(.direct)

        #expect(await model.save())

        #expect(!model.hasChanges)
        #expect(model.store.restartPending)
        #expect(model.routeInUseDiffers)
    }
}

private extension ScriptedPolicyCalls {
    convenience init(
        _ results: [Result<NetworkPolicySaveFfi, MarmotKitError>],
        saved: Result<NetworkStatusFfi?, MarmotKitError>,
        live: NetworkStatusFfi?
    ) {
        self.init(results, live: live, saved: saved)
    }
}
