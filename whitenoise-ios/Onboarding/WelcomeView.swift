import SwiftUI

nonisolated struct WelcomeBrandBoundsKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

nonisolated struct WelcomeActionsBoundsKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// First-launch and add-profile entry point. First launch presents bounded
/// sheets; Add Profile pushes into the sheet's existing navigation stack.
struct WelcomeView: View {
    private enum SheetRoute: Identifiable {
        case signIn
        case signUp

        var id: Self { self }
    }

    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var sheetRoute: SheetRoute?
    /// The route whose runtime is opening; Welcome holds none until the user
    /// continues from a first launch.
    @State private var openingRoute: SheetRoute?
    @State private var showSignIn = false
    @State private var showSignUp = false
    @State private var showsProxySettings = false
    /// Why the last Sign In or Sign Up tap couldn't save the proxy setting.
    @State private var exitFailure: NetworkPolicyFailure?
    @State private var selectedSheetDetent = PresentationDetent.large
    // Shared by profiles on this installation; Erase App Data clears app defaults.
    @AppStorage(Self.hasAcceptedTermsStorageKey) private var hasAcceptedTerms = false

    nonisolated static let hasAcceptedTermsStorageKey = "welcome.hasAcceptedTerms"

    let isAddingProfile: Bool
    let onPresentSignIn: (() -> Void)?
    let onChatsOpened: () -> Void

    init(
        isAddingProfile: Bool = false,
        onPresentSignIn: (() -> Void)? = nil,
        onChatsOpened: @escaping () -> Void = {}
    ) {
        self.isAddingProfile = isAddingProfile
        self.onPresentSignIn = onPresentSignIn
        self.onChatsOpened = onChatsOpened
    }

    private var accentColor: Color {
        colorScheme == .dark ? .white : .black
    }

    private var actionLayout: AnyLayout {
        verticalSizeClass == .compact ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout())
    }

    private var showsTermsAgreement: Bool {
        !isAddingProfile && !hasAcceptedTerms
    }

    /// Accessibility text sizes can make the agreement notice plus both buttons
    /// taller than the viewport, so keep them inside the ScrollView there
    /// instead of a fixed bottom inset.
    private var placesActionsInScrollContent: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        GeometryReader { geometry in
            // Match LaunchScreen's centered, half-width mark independently of the copy and actions.
            let fullHeight = geometry.size.height + geometry.safeAreaInsets.top + geometry.safeAreaInsets.bottom
            let markHeight = min(geometry.size.width * 0.5 * (460.0 / 598.0), fullHeight * 0.3)
            let markTop = max(0, fullHeight / 2 - geometry.safeAreaInsets.top - markHeight / 2)

            ScrollView {
                VStack(spacing: 0) {
                    Image("WhiteNoiseMark")
                        .resizable()
                        .scaledToFit()
                        .frame(width: markHeight * (598.0 / 460.0), height: markHeight)
                        .accessibilityLabel("White Noise")
                        .anchorPreference(key: WelcomeBrandBoundsKey.self, value: .bounds) { $0 }
                        .padding(.top, markTop)

                    if showsTermsAgreement {
                        Text("Welcome to White Noise")
                            .font(.title.bold())
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 32)
                    }

                    if placesActionsInScrollContent {
                        welcomeActions
                            .padding(.top, 24)
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, placesActionsInScrollContent ? 24 : 32)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !placesActionsInScrollContent {
                    welcomeActions
                        .padding(.horizontal)
                        .padding(.bottom)
                }
            }
        }
        .background(.background)
        .tint(accentColor)
        .navigationDestination(isPresented: $showSignIn) {
            ImportIdentityView(
                isPushed: true,
                onPreferredSheetExpansionChange: updateSignInExpansion,
                onChatsOpened: onChatsOpened
            )
        }
        .navigationDestination(isPresented: $showSignUp) {
            CreateIdentityView(isPushed: true, onCompletion: isAddingProfile ? onChatsOpened : nil)
        }
        .sheet(item: $sheetRoute, onDismiss: {
            appState.cancelProductOnboardingIfAbandoned()
        }) { route in
            NavigationStack {
                switch route {
                case .signIn:
                    ImportIdentityView(
                        onPreferredSheetExpansionChange: updateSignInExpansion
                    )
                case .signUp:
                    CreateIdentityView()
                }
            }
            .tint(accentColor)
            .appAppearance()
            .presentationDetents(
                route != .signUp && !dynamicTypeSize.isAccessibilitySize ? [.medium, .large] : [.large],
                selection: $selectedSheetDetent
            )
            .presentationDragIndicator(.visible)
            .presentationContentInteraction(.resizes)
            .presentationSizing(WelcomeSheetSizing(isSignUp: route == .signUp))
        }
        .toolbar {
            if !isAddingProfile {
                ToolbarItem(placement: .topBarTrailing) {
                    WNButton(title: proxyEntryTitle, emphasis: .secondary, size: .compact) {
                        showsProxySettings = true
                    }
                    .disabled(openingRoute != nil || !appState.canEditNetworkPolicy)
                    .accessibilityLabel(L10n.string("Proxy"))
                    .accessibilityValue(ProxySettingsPresentation.entryValue(appState.networkSettings.savedKind))
                    .accessibilityIdentifier("welcome.proxy")
                }
            }
        }
        .sheet(isPresented: $showsProxySettings, onDismiss: proxySettingsClosed) {
            NavigationStack {
                ProxySettingsView(model: ProxySettingsModel(
                    store: appState.networkSettings,
                    keepsDraftUntilWelcomeExit: appState.runtimeLifecycle.runtimeDeferredUntilWelcomeExit,
                    target: { appState.networkPolicyTarget }
                ))
            }
            .tint(accentColor)
            .appAppearance()
        }
        .task {
            if !isAddingProfile { refreshProxyEntry() }
        }
        .onChange(of: appState.canEditNetworkPolicy) { _, canEdit in
            if canEdit, !isAddingProfile { refreshProxyEntry() }
        }
        .productScreen(.onboarding)
        .onChange(of: showSignIn) {
            if !showSignIn {
                appState.cancelProductOnboardingIfAbandoned()
            }
        }
        .onChange(of: sheetRoute) { previous, current in
            if previous == .signUp && current == nil {
                appState.closeSignUpDraft()
            }
        }
        .onChange(of: showSignUp) {
            if !showSignUp {
                appState.closeSignUpDraft()
                appState.cancelProductOnboardingIfAbandoned()
            }
        }
    }

    private var welcomeActions: some View {
        VStack(spacing: 12) {
            if showsTermsAgreement {
                Text("By tapping Sign In or Sign Up, you agree to our [Terms of Service](https://whitenoise.chat/terms) and [Acceptable Use Policy](https://whitenoise.chat/terms#section-7).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                    .accessibilityIdentifier("welcome.terms")
            }
            actionLayout {
                WNButton(title: "Sign In", emphasis: .secondary, isLoading: openingRoute == .signIn) { open(.signIn) }
                    .disabled(openingRoute == .signUp || restartPending)
                    .accessibilityIdentifier("welcome.sign-in")
                WNButton(title: "Sign Up", isLoading: openingRoute == .signUp) { open(.signUp) }
                    .disabled(openingRoute == .signIn || restartPending)
                    .accessibilityIdentifier("welcome.sign-up")
            }
            if restartPending {
                Text("Close and reopen White Noise to use the new proxy setting.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("welcome.proxy-restart")
            } else if let exitFailure {
                Text(verbatim: ProxySettingsPresentation.welcomeExitMessage(exitFailure))
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("welcome.proxy-error")
            }
        }
        .anchorPreference(key: WelcomeActionsBoundsKey.self, value: .bounds) { $0 }
    }

    private var restartPending: Bool {
        appState.networkSettings.restartPending
    }

    private var proxyEntryTitle: LocalizedStringKey {
        switch appState.networkSettings.savedKind {
        case .tor: "Proxy: Tor"
        case .socks5: "Proxy: SOCKS5"
        case .direct, nil: "Proxy"
        }
    }

    private func proxySettingsClosed() {
        let settings = appState.networkSettings
        if settings.hasSavedThisLaunch || settings.welcomeDraft != nil {
            exitFailure = nil
        }
        if settings.restartPending {
            AccessibilityNotification.Announcement(
                L10n.string("Close and reopen White Noise to use the new proxy setting.")
            ).post()
        }
        refreshProxyEntry()
    }

    private func refreshProxyEntry() {
        let target = appState.networkPolicyTarget
        Task { await appState.networkSettings.refreshSavedKind(on: target) }
    }

    private func open(_ route: SheetRoute) {
        guard openingRoute == nil else { return }
        openingRoute = route
        exitFailure = nil
        Task {
            let outcome = await appState.openRuntimeForWelcomeExit()
            openingRoute = nil
            switch outcome {
            case .ready:
                present(route)
            case .couldNotSave(let failure):
                exitFailure = failure
                AccessibilityNotification.Announcement(ProxySettingsPresentation.welcomeExitMessage(failure)).post()
            case .restartNeeded:
                AccessibilityNotification.Announcement(
                    L10n.string("Close and reopen White Noise to use the new proxy setting.")
                ).post()
            case .failed, .interrupted:
                // The failure screen replaced Welcome, or leaving the app cut
                // the open off and another tap continues.
                break
            }
        }
    }

    private func present(_ route: SheetRoute) {
        // Recorded once the tap goes through, so the agreement stays in view
        // while the runtime opens.
        if showsTermsAgreement {
            hasAcceptedTerms = true
        }
        let path: ProductOnboardingPath = route == .signIn ? .import : .create
        appState.beginProductOnboarding(path)
        selectedSheetDetent = route == .signIn ? .medium : .large
        if !isAddingProfile {
            if route == .signIn, let onPresentSignIn {
                onPresentSignIn()
            } else {
                sheetRoute = route
            }
        } else {
            switch route {
            case .signIn:
                showSignIn = true
            case .signUp:
                showSignUp = true
            }
        }
    }

    private func updateSignInExpansion(_ isExpanded: Bool) {
        selectedSheetDetent = isExpanded ? .large : .medium
    }
}

/// iPad form sheets are too short to show the whole sign-up form.
private struct WelcomeSheetSizing: PresentationSizing {
    let isSignUp: Bool

    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        isSignUp
            ? PagePresentationSizing.page.proposedSize(for: root, context: context)
            : FormPresentationSizing.form.proposedSize(for: root, context: context)
    }
}
