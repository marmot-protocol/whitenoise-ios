import SwiftUI

/// The share sheet for an attachment. When the file is a risky kind, or its name
/// disagrees with the type the sender declared, it says so first and shares only
/// after Continue Anyway. The lease is released however the sheet closes.
struct AttachmentShareSheet: View {
    let file: AttachmentShareFile

    @Environment(\.dismiss) private var dismiss
    @State private var confirmed = false

    var body: some View {
        let effectiveWarning = file.applyingLockdownModePolicy(
            isLockdownModeEnabled: LockdownModeStore.shared.isEnabled
        ).warning
        // A ZStack, not a Group: a Group's modifiers apply to each child, so the
        // warning leaving for the share sheet would release the file mid-share.
        ZStack {
            if let warning = effectiveWarning, !confirmed {
                warningView(warning)
                    .presentationDetents([.medium, .large])
            } else {
                ActivityShareSheet(items: [file.url], onComplete: file.finish)
            }
        }
        .onDisappear(perform: file.finish)
    }

    private func warningView(_ warning: AttachmentHandoffWarning) -> some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: symbol(for: warning))
                    .font(.largeTitle)
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(title(for: warning))
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                if let name = ContentSanitizer.compactSingleLine(file.url.lastPathComponent, maxLength: 128) {
                    Text(verbatim: name)
                        .font(.callout.monospaced())
                        .multilineTextAlignment(.center)
                }
                Text(message(for: warning))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                VStack(spacing: 10) {
                    WNButton(title: "Continue anyway", emphasis: .destructive) { confirmed = true }
                    WNButton(title: "Cancel", emphasis: .secondary) { dismiss() }
                }
                .padding(.top, 8)
            }
            .padding(24)
        }
    }

    private func symbol(for warning: AttachmentHandoffWarning) -> String {
        switch warning {
        case .lockdownModePDF:
            "lock.shield.fill"
        case .riskyType, .typeMismatch, .contentMismatch:
            "exclamationmark.triangle.fill"
        }
    }

    private func title(for warning: AttachmentHandoffWarning) -> LocalizedStringKey {
        switch warning {
        case .lockdownModePDF:
            "PDF Preview Disabled in Lockdown Mode"
        case .riskyType, .typeMismatch, .contentMismatch:
            "Be Careful with This File"
        }
    }

    private func message(for warning: AttachmentHandoffWarning) -> String {
        switch warning {
        case .riskyType:
            L10n.string("Files like this can install software, run code or change settings when they’re opened. Continue only if you trust the sender and expected this file.")
        case .typeMismatch(let fileExtension):
            L10n.formatted("This file’s name ends in .%@, but the sender described it as a different kind of file. Other apps open files by their name, so it may not be what it seems. Continue only if you trust the sender.", fileExtension)
        case .contentMismatch:
            L10n.string("This file’s contents don’t match the type the sender declared. Continue only if you trust the sender.")
        case .lockdownModePDF:
            L10n.string("In-app PDF preview is disabled while Lockdown Mode is on. Continue only if you trust the sender and want to open or save this file in another app.")
        }
    }
}
