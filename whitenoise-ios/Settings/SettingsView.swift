import SwiftUI
import MarmotKit

private enum SettingsDestination: String, CaseIterable, Hashable {
    case profile
    case profileKeys
    case devices
    case notifications
    case appearance
    case privacyAndSecurity
    case dataAndStorage
    case relays
    case proxy
    case aiAgents
    case support
    case donate
    case developerTools

    var title: LocalizedStringKey {
        switch self {
        case .profile: "Profile"
        case .profileKeys: "Profile Keys"
        case .devices: "Devices"
        case .notifications: "Notifications"
        case .appearance: "Appearance"
        case .privacyAndSecurity: "Privacy & Security"
        case .dataAndStorage: "Data & Storage"
        case .relays: "Relays"
        case .proxy: "Proxy"
        case .aiAgents: "AI Agents"
        case .support: "Chat with support"
        case .donate: "Donate"
        case .developerTools: "Developer Tools"
        }
    }

    var symbol: String {
        switch self {
        case .profile: "person.crop.circle"
        case .profileKeys: "key"
        case .devices: "laptopcomputer.and.iphone"
        case .notifications: "bell"
        case .appearance: "circle.lefthalf.filled"
        case .privacyAndSecurity: "hand.raised"
        case .dataAndStorage: "externaldrive"
        case .relays: "antenna.radiowaves.left.and.right"
        case .proxy: "network.badge.shield.half.filled"
        case .aiAgents: "sparkles"
        case .support: "message"
        case .donate: "heart"
        case .developerTools: "wrench.and.screwdriver"
        }
    }
}

/// Settings pages that regular width shows in the chat split's detail column.
enum SettingsDetailDestination: Equatable {
    case shareAndConnect
    case devices
}

/// Every sidebar row, so the one last opened or tapped keeps the selection grey.
private enum SettingsRow: Hashable {
    case activeProfile
    case addProfile
    case switchProfile
    case destination(SettingsDestination)
    case deleteProfile
    case signOut
}

struct SettingsView: View {
    // Nil only for the disabled Settings background while a profile is being chosen.
    var chatsViewModel: ChatsListViewModel? = nil

    @Environment(ConversationSpeech.self) private var conversationSpeech: ConversationSpeech?
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var showDeleteProfile = false
    @State private var showAccounts = false
    @State private var addProfileAfterSwitcherCloses = false
    let onAddProfile: () -> Void
    var recordsScreenView = true
    @State private var supportEntry = SupportChatEntryModel()
    @State private var supportRequestID: UUID?
    @State private var selectedRow: SettingsRow?
    @State private var showActiveProfile = false
    @State private var isQuantumChatReady = false
    @State private var showQuantumChatTooltip = false
    @State private var showsProxySettings = false
    /// Regular width: Devices and Share and Connect open in the detail column
    /// instead of pushing within the sidebar. Nil where the list is a phone stack.
    var onShowInDetail: ((SettingsDetailDestination) -> Void)? = nil

    var body: some View {
        List(selection: $selectedRow) {
            Section {
                activeProfileRow
                profileManagementRow
            }

            destinationSection([
                .profile,
                .profileKeys,
                .devices,
            ])

            destinationSection([
                .notifications,
                .appearance,
            ])

            destinationSection([
                .privacyAndSecurity,
                .dataAndStorage,
                .relays,
                .proxy,
                .aiAgents,
            ], footer: appState.networkSettings.restartPending
                ? L10n.string("White Noise still uses the earlier proxy setting until you close and reopen it.")
                : nil)

            destinationSection([.support, .donate, .developerTools])

            Section {
                Button {
                    selectedRow = .deleteProfile
                    showDeleteProfile = true
                } label: {
                    Label("Delete Profile", systemImage: "trash")
                        .foregroundStyle(SidebarPalette.label)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                }
                .disabled(appState.activeAccount == nil || appState.isAccountExitInProgress)
                .listRowBackground(rowBackground(.deleteProfile))
                .accessibilityIdentifier("settings.deleteProfile")

                Button {
                    selectedRow = .signOut
                    appState.accountExitIntent = .signOut
                } label: {
                    Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                        .foregroundStyle(SidebarPalette.label)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                }
                .disabled(appState.activeAccount == nil || appState.isAccountExitInProgress)
                .listRowBackground(rowBackground(.signOut))
                .accessibilityIdentifier("settings.signOut")
            } footer: {
                Text("White Noise · \(appVersion)")
                    .frame(maxWidth: .infinity)
            }
        }
        .listStyle(.insetGrouped)
        .navigationDestination(isPresented: $showActiveProfile) {
            if let active = appState.activeAccount {
                ShareAndConnectView(accountIdHex: active.accountIdHex)
            }
        }
        .task {
            guard let onShowInDetail, selectedRow == nil, appState.activeAccount != nil else { return }
            selectedRow = .activeProfile
            onShowInDetail(.shareAndConnect)
        }
        .navigationDestination(isPresented: $showDeleteProfile) {
            SignOutView(intent: .deleteProfile) {
                showDeleteProfile = false
            }
        }
        .productScreen(.settings, isEnabled: recordsScreenView)
        .localizedNavigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: appState.activeAccount?.accountIdHex) {
            guard chatsViewModel != nil, let id = appState.activeAccount?.accountIdHex else { return }
            await appState.reloadProfileProjection(forAccountIdHex: id)
        }
        .task(
            id: "\(appState.activeAccountRef ?? "")/\(appState.runtimeGeneration)/"
                + "\(appState.canUseLiveRuntime)/\(appState.deviceLinks.deviceSecurityRefreshToken)"
        ) {
            await refreshQuantumChatReadiness()
            await appState.relayHealth.refresh(using: appState)
        }
        .task(id: supportRequestID) {
            guard supportRequestID != nil, let chatsViewModel else { return }
            await supportEntry.prepare(using: appState) { groupIdHex in
                if chatsViewModel.item(groupIdHex: groupIdHex) == nil {
                    await chatsViewModel.refreshRow(groupIdHex: groupIdHex)
                }
                chatsViewModel.retainDestination(groupIdHex: groupIdHex)
            }
        }
        .onDisappear { supportRequestID = nil }
        .navigationDestination(item: $supportEntry.destination) { destination in
            if let chatsViewModel {
                SupportChatView(chatsViewModel: chatsViewModel, initialTarget: destination.chatTarget)
            }
        }
        .onChange(of: supportEntry.destination) { previous, _ in
            if previous != nil { conversationSpeech?.reset() }
            previous?.chatTarget?.performance?.finish(.cancelled, recorder: appState.productAnalytics)
        }
        .alert(SupportChatPresentation.failureTitle, isPresented: $supportEntry.showsFailure) {
            Button("Try Again") { supportRequestID = UUID() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(SupportChatPresentation.failureMessage)
        }
        .sheet(isPresented: $showAccounts, onDismiss: {
            guard addProfileAfterSwitcherCloses else { return }
            addProfileAfterSwitcherCloses = false
            onAddProfile()
        }) {
            NavigationStack {
                AccountsView(
                    activeAccountRef: appState.activeAccountRef,
                    signedInAccountCount: appState.accounts.filter { !$0.signedOut }.count,
                    showsCloseButton: true,
                    onAddProfile: {
                        addProfileAfterSwitcherCloses = true
                        showAccounts = false
                    }
                )
            }
            .appAppearance()
        }
        .onChange(of: appState.activeAccountRef) { _, _ in
            showDeleteProfile = false
            showQuantumChatTooltip = false
            isQuantumChatReady = false
        }
    }

    private func openShareAndConnect() {
        selectedRow = .activeProfile
        if let onShowInDetail {
            onShowInDetail(.shareAndConnect)
        } else {
            showActiveProfile = true
        }
    }

    private func refreshQuantumChatReadiness() async {
        guard appState.canUseLiveRuntime,
              let accountRef = appState.activeAccountRef,
              let client = try? appState.currentMarmotClient() else {
            isQuantumChatReady = false
            showQuantumChatTooltip = false
            return
        }
        let status = try? await client.deviceSecurityStatus(accountRef: accountRef)
        guard !Task.isCancelled, appState.activeAccountRef == accountRef else { return }
        let ready = status.map(QuantumChatReadinessPresentation.isReady(for:)) ?? false
        isQuantumChatReady = ready
        if !ready { showQuantumChatTooltip = false }
    }

    @ViewBuilder
    private var activeProfileRow: some View {
        if let active = appState.activeAccount {
            HStack(spacing: 4) {
                Button {
                    openShareAndConnect()
                } label: {
                    HStack {
                        AccountIdentitySummary(account: active, avatarSize: 56, spacing: nil)
                        Spacer(minLength: 8)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    L10n.formatted(
                        "Open Share and Connect for %@",
                        appState.displayName(forAccountIdHex: active.accountIdHex)
                    )
                )

                if isQuantumChatReady {
                    Button {
                        showQuantumChatTooltip = true
                    } label: {
                        Image(systemName: "lock.circle.fill")
                            .font(.title3)
                            .foregroundStyle(QuantumSafePalette.accent)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.string("Quantum-safe ready"))
                    .accessibilityHint(L10n.string("Shows quantum-safe encryption details"))
                    .accessibilityIdentifier("settings.quantumReadyBadge")
                    .popover(isPresented: $showQuantumChatTooltip, arrowEdge: .top) {
                        QuantumChatReadyTooltip()
                    }
                }

                Button {
                    openShareAndConnect()
                } label: {
                    Image(systemName: "qrcode")
                        .foregroundStyle(SidebarPalette.label)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
            }
            .listRowBackground(rowBackground(.activeProfile))
        }
    }

    @ViewBuilder
    private var profileManagementRow: some View {
        if inactiveAccounts.isEmpty {
            Button {
                selectedRow = .addProfile
                onAddProfile()
            } label: {
                Label("Add Profile", systemImage: "person.crop.circle.badge.plus")
                    .foregroundStyle(SidebarPalette.label)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .listRowBackground(rowBackground(.addProfile))
        } else {
            Button {
                selectedRow = .switchProfile
                showAccounts = true
            } label: {
                HStack {
                    AccountAvatarStack(accounts: inactiveAccounts)
                    Text("Switch Profile")
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .foregroundStyle(SidebarPalette.label)
                .contentShape(.rect)
            }
            .listRowBackground(rowBackground(.switchProfile))
        }
    }

    private func destinationSection(_ destinations: [SettingsDestination], footer: String? = nil) -> some View {
        Section {
            ForEach(destinations, id: \.self) { destination in
                Group {
                    if destination == .support {
                        supportRow
                    } else if destination == .proxy {
                        proxyRow
                    } else if destination == .devices, let onShowInDetail {
                        Button {
                            selectedRow = .destination(.devices)
                            onShowInDetail(.devices)
                        } label: {
                            Label(destination.title, systemImage: destination.symbol)
                                .foregroundStyle(SidebarPalette.label)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(.rect)
                        }
                        .tag(SettingsRow.destination(destination))
                        .listRowBackground(destinationRowBackground(destination))
                    } else {
                        NavigationLink {
                            destinationView(destination)
                        } label: {
                            HStack(spacing: 8) {
                                Label(destination.title, systemImage: destination.symbol)
                                    .foregroundStyle(SidebarPalette.label)
                                if destination == .relays,
                                   let severity = appState.relayHealth.activeHighestSeverity {
                                    Spacer(minLength: 4)
                                    relayStatusIndicator(severity)
                                }
                            }
                        }
                        .tag(SettingsRow.destination(destination))
                        .listRowBackground(destinationRowBackground(destination))
                    }
                }
                .accessibilityIdentifier("settings.\(destination.rawValue)")
            }
        } footer: {
            if let footer {
                Text(verbatim: footer)
            }
        }
    }

    /// Opens the same proxy screen as Welcome, as a sheet, so Cancel and Save
    /// work alike and the typed login is cleared before it closes.
    private var proxyRow: some View {
        Button {
            selectedRow = .destination(.proxy)
            showsProxySettings = true
        } label: {
            HStack {
                Label("Proxy", systemImage: SettingsDestination.proxy.symbol)
                    .foregroundStyle(SidebarPalette.label)
                Spacer()
                Text(verbatim: ProxySettingsPresentation.entryValue(appState.networkSettings.savedKind))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .accessibilityLabel(L10n.string("Proxy"))
        .accessibilityValue(ProxySettingsPresentation.entryValue(appState.networkSettings.savedKind))
        .listRowBackground(rowBackground(.destination(.proxy)))
        .disabled(!appState.canEditNetworkPolicy)
        .task(id: appState.canEditNetworkPolicy) {
            guard appState.canEditNetworkPolicy else { return }
            await appState.networkSettings.refreshSavedKind(on: appState.networkPolicyTarget)
        }
        .sheet(isPresented: $showsProxySettings, onDismiss: {
            if appState.networkSettings.restartPending {
                AccessibilityNotification.Announcement(
                    L10n.string("Close and reopen White Noise to use the new proxy setting.")
                ).post()
            }
        }) {
            NavigationStack {
                ProxySettingsView(model: ProxySettingsModel(
                    store: appState.networkSettings,
                    keepsDraftUntilWelcomeExit: false,
                    target: { appState.networkPolicyTarget }
                ))
            }
            .tint(colorScheme == .dark ? .white : .black)
            .appAppearance()
        }
    }

    private var supportRow: some View {
        Button {
            selectedRow = .destination(.support)
            supportRequestID = UUID()
        } label: {
            HStack {
                Label("Chat with support", systemImage: "message")
                    .foregroundStyle(SidebarPalette.label)
                Spacer()
                if supportEntry.isLoading {
                    ProgressView()
                } else {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .contentShape(.rect)
        }
        .disabled(supportEntry.isLoading)
        .listRowBackground(rowBackground(.destination(.support)))
    }

    @ViewBuilder
    private func relayStatusIndicator(_ severity: RelayWarningSeverityFfi) -> some View {
        let symbol: String = switch severity {
        case .critical: "exclamationmark.triangle.fill"
        case .warning: "exclamationmark.circle.fill"
        case .notice: "info.circle"
        }
        let tint: Color = switch severity {
        case .critical: .red
        case .warning: .orange
        case .notice: .secondary
        }
        Image(systemName: symbol)
            .font(.subheadline)
            .foregroundStyle(tint)
            .accessibilityLabel(RelayHealthPresentation.severityLabel(severity))
    }

    @ViewBuilder
    private func destinationView(_ destination: SettingsDestination) -> some View {
        switch destination {
        case .profile: ProfileEditView()
        case .profileKeys: IdentityView()
        case .devices: LinkedDevicesView()
        case .notifications: NotificationSettingsView()
        case .appearance: AppearanceSettingsView()
        case .privacyAndSecurity: PrivacySecuritySettingsView()
        case .dataAndStorage: DataAndStorageView()
        case .relays: RelaysView()
        case .proxy: EmptyView() // The proxy row opens a sheet.
        case .aiAgents: AIAgentsSettingsView()
        case .support: EmptyView() // Support resolves its destination before pushing.
        case .donate:
            DonateView()
        case .developerTools: DeveloperToolsSettingsView()
        }
    }

    /// Selected navigation rows keep the system highlight alone, without our fill's outline.
    private func destinationRowBackground(_ destination: SettingsDestination) -> Color? {
        selectedRow == .destination(destination) ? nil : rowBackground(.destination(destination))
    }

    /// Light mode paints every row white; the selected row keeps the grey indicator.
    /// Dark mode keeps the system card fill.
    private func rowBackground(_ row: SettingsRow) -> Color? {
        if selectedRow == row { return SidebarPalette.selectionBackground }
        return colorScheme == .light ? Color.white : nil
    }

    private var inactiveAccounts: [AccountSummaryFfi] {
        AccountsView.switcherAccounts(appState.accounts, activeAccountRef: appState.activeAccountRef)
            .filter { $0.label != appState.activeAccountRef }
    }

    private var appVersion: String {
        let dict = Bundle.main.infoDictionary
        let version = dict?["CFBundleShortVersionString"] as? String ?? "—"
        let build = dict?["CFBundleVersion"] as? String ?? "—"
        return "\(version) (\(build))"
    }

}

struct AccountIdentitySummary: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let account: AccountSummaryFfi
    let avatarSize: CGFloat
    var spacing: CGFloat? = 12

    /// At accessibility sizes the name goes under the avatar, so it gets the
    /// row's full width instead of breaking mid-word beside it.
    private var layout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: spacing))
            : AnyLayout(HStackLayout(spacing: spacing))
    }

    var body: some View {
        layout {
            AvatarBubble(
                seed: account.accountIdHex,
                title: appState.displayName(forAccountIdHex: account.accountIdHex),
                pictureURL: appState.avatarURL(forAccountIdHex: account.accountIdHex)
            )
            .frame(width: avatarSize, height: avatarSize)

            VStack(alignment: .leading, spacing: 2) {
                Text(appState.displayName(forAccountIdHex: account.accountIdHex))
                    .font(.headline)
                    .foregroundStyle(SidebarPalette.label)
                Text(appState.shortNpub(forAccountIdHex: account.accountIdHex))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    // Already shortened; wrapping would split it mid-key.
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct AccountAvatarStack: View {
    @Environment(AppState.self) private var appState
    let accounts: [AccountSummaryFfi]

    var body: some View {
        HStack(spacing: -10) {
            ForEach(accounts.prefix(3), id: \.label) { account in
                AvatarBubble(
                    seed: account.accountIdHex,
                    title: appState.displayName(forAccountIdHex: account.accountIdHex),
                    pictureURL: appState.avatarURL(forAccountIdHex: account.accountIdHex)
                )
                .frame(width: 32, height: 32)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
                .overlay {
                    Circle().stroke(Color(uiColor: .secondarySystemGroupedBackground), lineWidth: 2)
                }
            }

            if accounts.count > 3 {
                Text("+\(accounts.count - 3)")
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .frame(width: 32, height: 32)
                    .background(Color(uiColor: .systemGray5), in: Circle())
                    .overlay {
                        Circle().stroke(Color(uiColor: .secondarySystemGroupedBackground), lineWidth: 2)
                    }
            }
        }
        .accessibilityHidden(true)
    }
}

enum QuantumSafePalette {
    /// Adaptive high-contrast green (>= 4.5:1 on light backgrounds and pills; systemGreen on dark).
    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? .systemGreen
            : UIColor(red: 0.08, green: 0.48, blue: 0.20, alpha: 1.0)
    })

    static let badgeFill = Color.green.opacity(0.14)
}

nonisolated enum QuantumChatReadinessPresentation {
    /// Post-quantum MLS ciphersuites actively operated by MDK (`0x0020`).
    /// Retired secondary suites (`0x0021`, `0x0022`) are excluded.
    private static let operatedQuantumSafeCiphersuites: Set<UInt16> = [0x0020]

    static func isPostQuantumCiphersuite(_ ciphersuite: UInt16) -> Bool {
        operatedQuantumSafeCiphersuites.contains(ciphersuite)
    }

    static func isReady(for status: DeviceSecurityStatusFfi) -> Bool {
        status.keyPackageSlots.contains { slot in
            isPostQuantumCiphersuite(slot.ciphersuite)
                && slot.published
                && hasNonEmptyKey(slot.accountPqKeyHashHex)
        }
    }

    private static func hasNonEmptyKey(_ hashHex: String?) -> Bool {
        guard let hashHex else { return false }
        return !hashHex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

private struct QuantumChatReadyTooltip: View {
    @ScaledMetric(relativeTo: .footnote) private var textWidth: CGFloat = 190

    var body: some View {
        Text("This device is ready for quantum-safe encrypted chats.")
            .font(.footnote.weight(.medium))
            .foregroundStyle(.primary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: min(textWidth, 280))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .presentationCompactAdaptation(.popover)
    }
}

nonisolated enum MarmotKitBuildLabel {
    static func text(tag: String, sha: String) -> String {
        let isSourceBuild = sha.hasSuffix("-dirty")
        let shortHash = sha
            .replacingOccurrences(of: "-dirty", with: "")
            .prefix(8)

        if !isSourceBuild, let version = version(from: tag) {
            return "MarmotKit v\(version) (\(shortHash))"
        }
        return "MarmotKit (\(shortHash))"
    }

    private static func version(from tag: String) -> Substring? {
        let prefix = "marmotkit-v"
        guard tag.hasPrefix(prefix) else { return nil }
        let version = tag.dropFirst(prefix.count)
        return version.isEmpty ? nil : version
    }
}
