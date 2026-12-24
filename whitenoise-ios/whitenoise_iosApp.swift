import MarmotKit
import SwiftUI
import UIKit

enum SceneRuntimeAction: Equatable {
    case activate
    case remainInactive
    case suspend

    static func resolve(_ phase: ScenePhase) -> Self {
        switch phase {
        case .active:
            .activate
        case .inactive:
            .remainInactive
        case .background:
            .suspend
        @unknown default:
            .remainInactive
        }
    }
}

@MainActor
final class BackgroundRuntimeSuspensionTask {
    typealias BeginBackgroundTask = @MainActor (
        _ name: String,
        _ expirationHandler: @escaping @Sendable () -> Void
    ) -> UIBackgroundTaskIdentifier
    typealias EndBackgroundTask = @MainActor (_ taskID: UIBackgroundTaskIdentifier) -> Void

    private let endBackgroundTask: EndBackgroundTask
    private let onExpiration: @MainActor () -> Void
    private var taskID: UIBackgroundTaskIdentifier = .invalid
    private var suspensionTask: Task<Void, Never>?
    private var endObserverTask: Task<Void, Never>?

    var isActive: Bool { taskID != .invalid }

    init(
        name: String,
        onExpiration: @escaping @MainActor () -> Void = {},
        beginBackgroundTask: BeginBackgroundTask = { name, expirationHandler in
            UIApplication.shared.beginBackgroundTask(
                withName: name,
                expirationHandler: expirationHandler
            )
        },
        endBackgroundTask: @escaping EndBackgroundTask = { taskID in
            UIApplication.shared.endBackgroundTask(taskID)
        }
    ) {
        self.endBackgroundTask = endBackgroundTask
        self.onExpiration = onExpiration
        taskID = beginBackgroundTask(name) { [weak self] in
            guard let owner = self else { return }
            Task { @MainActor in
                owner.expireIfNeeded()
            }
        }
    }

    func endWhenSuspensionCompletes(_ suspensionTask: Task<Void, Never>) {
        self.suspensionTask = suspensionTask
        beginEndObserverIfPossible()
    }

    func endIfNeeded() {
        guard taskID != .invalid else { return }
        let taskIDToEnd = taskID
        taskID = .invalid
        endObserverTask?.cancel()
        endObserverTask = nil
        endBackgroundTask(taskIDToEnd)
    }

    private func expireIfNeeded() {
        guard taskID != .invalid else { return }
        onExpiration()
        endIfNeeded()
    }

    private func beginEndObserverIfPossible() {
        guard endObserverTask == nil else { return }
        guard let suspensionTask else { return }
        endObserverTask = Task { @MainActor in
            await suspensionTask.value
            self.endIfNeeded()
        }
    }
}

@main
struct whitenoise_iosApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var appState: AppState
    @State private var appearance: AppAppearanceStore
    @State private var appLockOverlay = AppLockOverlayPresenter()
    /// False while the app only hosts the unit-test bundle: the scene stays
    /// (window-hosting tests attach to it) but shows nothing and never boots
    /// the production runtime.
    private let startsRuntime = !ProcessEnvironment.isUnitTestHost()

    init() {
        let windowInitStartedAt = ContinuousClock.now
        let appState = AppState()
        appState.hostWindowInitStartedAt = windowInitStartedAt
        if startsRuntime {
            // Wire notifications at app init so cold UI-less reply and mark-read
            // actions dispatch immediately without waiting for a UI scene to
            // bootstrap `.ready`. Tap routes stay buffered until `.ready`.
            appState.notifications.configure(appState: appState)
        }
        HostSettingsSaveTiming.install { [recorder = appState.productAnalytics] milliseconds in
            recorder.recordPerformance(.settingsSave, milliseconds: milliseconds, ticket: recorder.ticket())
        }
        let appearance = AppAppearanceStore()
        _appState = State(initialValue: appState)
        _appearance = State(initialValue: appearance)
    }

    var body: some Scene {
        WindowGroup {
            if startsRuntime {
                RootView()
                    .environment(appState)
                    .environment(appState.toastState)
                    .environment(appState.navigation)
                    .environment(appearance)
                    .onChange(of: appState.appDataErasureGeneration) {
                        appearance.resetToDefaults()
                        AppLanguage.setCurrentRawValue(AppLanguage.system.rawValue)
                    }
                    .appAppearance(appearance)
                    .dismissesKeyboardOnTap()
                    .task {
                        appState.noteHostWindowInitialized()
                        // The path monitor lives in this lazy singleton; touch it
                        // at launch so connectivity-restored events fire even in
                        // sessions that never read a media setting.
                        _ = MediaAutoDownloadStore.shared
                        handleScenePhase(scenePhase, isInitial: true)
                        appLockOverlay.update(
                            for: appState.appLock.shield,
                            controller: appState.appLock,
                            appearance: appearance
                        )
                        await appState.bootstrap()
                    }
                    .task(id: "\(appState.runtimeGeneration)/\(appState.allowsAutomaticAttachmentPolicySync)/\(appState.accounts.map { "\($0.accountIdHex):\($0.signedOut)" }.joined())") {
                        do { try await appState.synchronizeAutomaticAttachmentPolicyIfAllowed() }
                        catch is CancellationError { return }
                        catch { appState.present(UserFacingError.toast(title: L10n.string("Couldn't update download settings"), error: error)) }
                    }
                    .onOpenURL { url in
                        appState.handle(url: url)
                    }
                    .onChange(of: scenePhase) { _, phase in
                        handleScenePhase(phase, isInitial: false)
                    }
                    .onReceive(NotificationCenter.default.publisher(for: MediaAutoDownloadStore.connectivityRestored)) { _ in
                        // Wake MDK's durable outbound retries before the ordinary
                        // relay catch-up when the path monitor sees the network return.
                        appState.scheduleConnectivityCatchUp(connectivityRestored: true)
                    }
                    .onChange(of: appState.activeAccount?.accountIdHex, initial: true) { _, accountIdHex in
                        MediaAutoDownloadStore.shared.setActiveAccount(accountIdHex)
                    }
                    .onChange(of: appState.appLock.shield) { _, shield in
                        appState.toastState.setVisible(scenePhase == .active && shield == .hidden)
                        appLockOverlay.update(
                            for: shield,
                            controller: appState.appLock,
                            appearance: appearance
                        )
                    }
                    .background {
                        ScreenPrivacyProtection(isEnabled: appState.blockScreenshots)
                            .allowsHitTesting(false)
                    }
            }
        }
    }

    @MainActor
    private func handleScenePhase(_ phase: ScenePhase, isInitial: Bool) {
        switch SceneRuntimeAction.resolve(phase) {
        case .activate:
            appState.appLock.handleScenePhaseActive()
            Task { await appState.appLock.requestUnlock() }
            appState.receiveSharedItems()
            if isInitial {
                appState.setAppSceneActive(true)
            } else {
                appState.startForegroundActivation()
            }
        case .remainInactive:
            appState.appLock.handleScenePhaseInactive()
            appState.setAppSceneActive(false)
        case .suspend:
            appState.appLock.handleScenePhaseBackground()
            beginBackgroundRuntimeSuspension()
        }
        appState.toastState.setVisible(phase == .active && appState.appLock.shield == .hidden)
    }

    @MainActor
    private func beginBackgroundRuntimeSuspension() {
        let backgroundTask = BackgroundRuntimeSuspensionTask(name: "Suspend Marmot runtime")
        let suspensionTask = appState.startRuntimeSuspension()
        backgroundTask.endWhenSuspensionCompletes(suspensionTask)
    }

}
