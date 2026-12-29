import MarmotKit
import SwiftUI

/// The device-wide proxy setting, from Welcome before the first connection
/// and later from Settings. Cancel keeps what was saved.
struct ProxySettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model: ProxySettingsModel
    @FocusState private var focusedField: Field?
    @State private var confirmsDirect = false

    private enum Field: Hashable { case address, username, password }

    /// Told what MDK answered when Save stored the setting, before the sheet
    /// closes.
    private let onSaved: (NetworkPolicySaveFfi) -> Void

    init(model: ProxySettingsModel, onSaved: @escaping (NetworkPolicySaveFfi) -> Void = { _ in }) {
        _model = State(initialValue: model)
        self.onSaved = onSaved
    }

    var body: some View {
        ScrollViewReader { scroller in
            Form {
                if model.loadState == .loading {
                    Section {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    content
                }
            }
            .onChange(of: model.saveFailure) { _, failure in
                guard let failure else { return }
                withAnimation { scroller.scrollTo(Self.noticeID, anchor: .top) }
                AccessibilityNotification.Announcement(ProxySettingsPresentation.saveFailureMessage(failure)).post()
            }
        }
        .localizedNavigationTitle("Proxy")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { close() }
                    .disabled(model.isSaving)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    focusedField = nil
                    if model.savingConnectsDirectlyUnasked {
                        confirmsDirect = true
                    } else {
                        save()
                    }
                } label: {
                    Text("Save")
                        .opacity(model.isSaving ? 0 : 1)
                        .overlay { if model.isSaving { ProgressView() } }
                }
                .wnPrimaryButtonStyle()
                .disabled(!model.canSave)
                .accessibilityIdentifier("proxy.save")
                .confirmationDialog("Connect Directly?", isPresented: $confirmsDirect, titleVisibility: .visible) {
                    Button("Connect Directly") { save() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("The saved proxy setting couldn’t be read, so Off is selected. Relays and media servers will see your IP address.")
                }
            }
        }
        .interactiveDismissDisabled(model.isSaving)
        .task { await model.load() }
    }

    private func save() {
        Task {
            guard await model.save() else { return }
            if let saved = model.savedResult { onSaved(saved) }
            close()
        }
    }

    private static let noticeID = "proxy.notice"

    @ViewBuilder
    private var content: some View {
        if let failure = model.saveFailure {
            Section {
                Label(ProxySettingsPresentation.saveFailureMessage(failure), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
            }
            .id(Self.noticeID)
        } else if model.loadState == .savedUnreadable {
            Section {
                Label("Couldn’t read the saved proxy setting. Saving replaces it.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
            }
            .id(Self.noticeID)
        } else if model.loadState == .busy {
            Section {
                Label("White Noise is busy, so the saved proxy setting couldn’t be read. Close Proxy and open it again in a moment.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
            }
            .id(Self.noticeID)
        }

        if model.routeInUseDiffers, let live = model.live {
            Section {
                LabeledContent("In Use Now", value: ProxySettingsPresentation.kindTitle(NetworkChoice(status: live).kind))
            } footer: {
                Text(model.hasChanges
                     ? "After you save, close and reopen White Noise to use this setting."
                     : "Close and reopen White Noise to use the saved setting.")
            }
        }

        Section {
            Picker("Connection", selection: binding(\.kind, model.setKind)) {
                ForEach([NetworkChoice.Kind.direct, .tor, .socks5], id: \.self) { kind in
                    Text(verbatim: ProxySettingsPresentation.kindTitle(kind)).tag(kind)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            .disabled(model.isSaving)
            .accessibilityIdentifier("proxy.kind")
        } header: {
            Text("Connection")
        } footer: {
            Text(verbatim: ProxySettingsPresentation.kindFooter(model.draft.kind))
        }

        if model.draft.kind != .direct {
            addressSection
            loginSection
            checkSection
            Section {} footer: {
                Text("Apple delivers push notifications outside the proxy and can see when they arrive. Apple services and links that open in Safari don’t use the proxy either.")
            }
        }
    }

    private var addressSection: some View {
        Section {
            TextField(text: binding(\.endpoint, model.setEndpoint), prompt: Text(verbatim: "192.168.1.20:9050")) {
                Text("Address")
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.numbersAndPunctuation)
            .textContentType(.none)
            .submitLabel(.done)
            .focused($focusedField, equals: .address)
            .disabled(model.isSaving)
            .accessibilityIdentifier("proxy.address")
        } header: {
            Text("Address")
        } footer: {
            if focusedField != .address, let message = visibleProblem(in: [.invalidAddress]) {
                errorFooter(message)
            } else {
                Text("The proxy must accept connections from this device.")
            }
        }
    }

    private var loginSection: some View {
        Section {
            WNToggle(isOn: binding(\.usesLogin, model.setUsesLogin)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Login")
                    Text(verbatim: ProxySettingsPresentation.loginExplanation(model.draft.kind))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(model.isSaving)
            .accessibilityIdentifier("proxy.login")
            if model.draft.usesLogin {
                LabeledContent("Username") {
                    TextField(text: binding(\.username, model.setUsername), prompt: loginPrompt) { Text("Username") }
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        // Not `.username`: iOS would offer to keep the login in Passwords.
                        .textContentType(.none)
                        .submitLabel(.next)
                        .focused($focusedField, equals: .username)
                        .onSubmit { focusedField = .password }
                        .accessibilityIdentifier("proxy.username")
                }
                .disabled(model.isSaving)
                LabeledContent("Password") {
                    SecureField(text: binding(\.password, model.setPassword), prompt: loginPrompt) { Text("Password") }
                        .multilineTextAlignment(.trailing)
                        // Not `.password`: MDK seals the only copy, so iOS mustn't
                        // offer to save one in Passwords.
                        .textContentType(.oneTimeCode)
                        .submitLabel(.done)
                        .focused($focusedField, equals: .password)
                        .accessibilityIdentifier("proxy.password")
                }
                .disabled(model.isSaving)
            }
        } footer: {
            if focusedField != .username, focusedField != .password,
               let message = visibleProblem(in: [.incompleteLogin, .loginTooLong, .loginHasInvalidCharacters]) {
                errorFooter(message)
            } else if model.draft.problem == .savedLoginNeedsReentry {
                Text("To test or change the proxy, enter the username and password again; White Noise can’t show them. To save without a login, turn off Login.")
            }
        }
    }

    private var checkSection: some View {
        Section {
            Button {
                focusedField = nil
                Task {
                    // Announce only while the draft is still the one tested.
                    guard let outcome = await model.check(), model.currentCheck == outcome else { return }
                    let draft = model.draft
                    let message = [
                        ProxySettingsPresentation.checkMessage(outcome, draft: draft),
                        ProxySettingsPresentation.localNetworkHint(outcome, draft: draft),
                    ].compactMap { $0 }.joined(separator: " ")
                    AccessibilityNotification.Announcement(message).post()
                }
            } label: {
                HStack {
                    Text("Test Connection")
                    Spacer()
                    if model.isChecking {
                        ProgressView()
                    }
                }
            }
            .disabled(!model.canCheck)
            .accessibilityIdentifier("proxy.test")

            if let outcome = model.currentCheck {
                ProxyCheckResultRow(outcome: outcome, draft: model.draft)
            }
        } footer: {
            Text(verbatim: ProxySettingsPresentation.checkFooter(model.draft.kind))
        }
    }

    /// Empties the login fields before the sheet goes: iOS offers to save a
    /// password it finds in a disappearing secure field, and MDK keeps the
    /// only copy.
    private func close() {
        focusedField = nil
        model.forgetTypedLogin()
        Task { @MainActor in
            await Task.yield()
            dismiss()
        }
    }

    /// A saved login stays hidden; its empty fields say it exists.
    private var loginPrompt: Text {
        model.hasStoredLogin && model.draft.savedLoginNeedsReentry ? Text("Saved") : Text("Required")
    }

    /// Edits go through the model, which drops a typed login once its field
    /// is hidden.
    private func binding<Value>(
        _ keyPath: KeyPath<NetworkChoice, Value>,
        _ set: @escaping (Value) -> Void
    ) -> Binding<Value> {
        Binding(get: { model.draft[keyPath: keyPath] }, set: set)
    }

    private func visibleProblem(in problems: Set<NetworkChoice.Problem>) -> String? {
        guard let problem = model.draft.problem, problems.contains(problem) else { return nil }
        return ProxySettingsPresentation.problemMessage(problem, draft: model.draft)
    }

    private func errorFooter(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle.fill")
            .foregroundStyle(.red)
            .accessibilityElement(children: .combine)
    }
}

private struct ProxyCheckResultRow: View {
    let outcome: NetworkCheckOutcomeFfi
    let draft: NetworkChoice

    var body: some View {
        let tone = ProxySettingsPresentation.checkTone(outcome, kind: draft.kind)
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: ProxySettingsPresentation.checkMessage(outcome, draft: draft))
                    .font(.callout)
                if let hint = ProxySettingsPresentation.localNetworkHint(outcome, draft: draft) {
                    Text(verbatim: hint)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
            switch tone {
            case .success:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.primary)
            case .warning:
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .failure:
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("proxy.check-result")
    }
}
