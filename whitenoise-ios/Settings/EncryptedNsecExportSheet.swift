import SwiftUI

struct EncryptedNsecExportSheet: View {
    let isExporting: Bool
    let errorMessage: String?
    let onCancel: () -> Void
    let onExport: (String) -> Void

    @State private var password = ""
    @State private var confirmation = ""
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case password, confirmation }

    private var canExport: Bool {
        IdentityKeyExportPresentation.canExport(passphrase: password, confirmation: confirmation)
    }

    private var validationIssue: IdentityKeyExportPresentation.ValidationIssue? {
        IdentityKeyExportPresentation.validationIssue(passphrase: password, confirmation: confirmation)
    }

    private var strength: IdentityKeyExportPresentation.PassphraseStrength {
        IdentityKeyExportPresentation.strength(of: password)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Password", text: $password)
                        .textContentType(.newPassword)
                        .focused($focusedField, equals: .password)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .confirmation }
                        .wnGroupedCardRow(.first)
                    SecureField("Confirm Password", text: $confirmation)
                        .textContentType(.newPassword)
                        .focused($focusedField, equals: .confirmation)
                        .submitLabel(.done)
                        .onSubmit { focusedField = nil }
                        .wnGroupedCardRow(password.isEmpty ? .last : .middle)
                    if !password.isEmpty {
                        strengthMeterRow
                            .wnGroupedCardRow(.last)
                    }
                } footer: {
                    if let issue = validationIssue {
                        Label(issue.message, systemImage: "exclamationmark.circle.fill")
                            .foregroundStyle(.red)
                    } else {
                        Text("Use at least 12 characters. You’ll need this password to open the encrypted backup. White Noise never stores it.")
                    }
                }
                .disabled(isExporting)

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.callout)
                            .wnGroupedCardRow(.only)
                    }
                }
            }
            .localizedNavigationTitle("Encrypted Private Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                        .disabled(isExporting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        focusedField = nil
                        onExport(password)
                    } label: {
                        Text("Export")
                            .opacity(isExporting ? 0 : 1)
                            .overlay { if isExporting { ProgressView() } }
                    }
                    .wnPrimaryButtonStyle()
                    .disabled(isExporting || !canExport)
                }
            }
            .onAppear { focusedField = .password }
            .onDisappear {
                password = ""
                confirmation = ""
            }
        }
        .interactiveDismissDisabled(isExporting)
    }

    private var strengthColor: Color {
        switch strength {
        case .weak: .red
        case .fair: .orange
        case .strong: .green
        }
    }

    private var strengthMeterRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                ForEach(1...3, id: \.self) { level in
                    Capsule()
                        .fill(level <= strength.rawValue ? strengthColor : Color(.systemGray4))
                        .frame(height: 5)
                }
            }
            .accessibilityHidden(true)
            Text(strength.label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(strengthColor)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.string("Password strength"))
        .accessibilityValue(strength.label)
    }
}
