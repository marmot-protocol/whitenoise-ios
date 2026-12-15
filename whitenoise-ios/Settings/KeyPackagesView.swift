import SwiftUI
import MarmotKit

/// Current device package and additional packages observed on this profile's relays.
struct KeyPackagesView: View {
    @Environment(AppState.self) private var appState
    @State private var model = KeyPackagesViewModel()

    var body: some View {
        Form {
            Section("Current Key Package") {
                if model.isLoading && !model.hasLoaded {
                    ProgressView("Loading key packages")
                } else if model.loadError != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Couldn't load this screen", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.secondary)
                        Button("Retry") {
                            Task { await model.reload(using: appState) }
                        }
                    }
                } else if !model.presentation.currentSlots.isEmpty {
                    ForEach(model.presentation.currentSlots) { slot in
                        currentSlotRow(slot)
                    }
                } else if model.maintenanceLoadError != nil {
                    Text("Unavailable").foregroundStyle(.secondary)
                    Button("Retry") { Task { await model.reload(using: appState) } }
                } else if let current = model.presentation.current {
                    packageDetails(
                        identifier: current.identifier,
                        publishedAt: current.publishedAt,
                        bytes: current.bytes
                    )
                } else {
                    Text("No current key package found for this device.")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Button {
                    Task { await model.publishNew(using: appState) }
                } label: {
                    if model.isPublishing {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Publishing…")
                        }
                    } else {
                        Label("Publish New Key Package", systemImage: "shippingbox.and.arrow.backward")
                    }
                }
                .disabled(model.isPublishing || !model.deletingEventIds.isEmpty || appState.activeAccountRef == nil)
            } footer: {
                Text("Publishes a new key package so this profile can receive group invitations.")
            }

            if model.loadError == nil && !model.presentation.otherRelayPackages.isEmpty {
                Section {
                    ForEach(model.presentation.otherRelayPackages, id: \.eventIdHex) { package in
                        otherPackageRow(package)
                    }
                } header: {
                    if model.maintenanceLoadError == nil {
                        Text("Other Key Packages on Relays")
                    } else {
                        Text("Key Packages")
                    }
                } footer: {
                    if model.maintenanceLoadError == nil {
                        Text("These packages were found on this profile’s relays and differ from this device’s current package.")
                    }
                }
            }
            Section("Relay Event History") {
                if let error = model.relayHistoryError {
                    Text(error).foregroundStyle(.secondary)
                } else {
                    ForEach(model.relayHistory, id: \.eventIdHex) { event in
                        relayHistoryRow(event)
                    }
                }
            }
        }
        .localizedNavigationTitle("Key Packages")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.isLoading && model.hasLoaded {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: appState.activeAccountRef) { await model.reload(using: appState) }
        .refreshable { await model.reload(using: appState, refresh: true) }
    }

    private func currentSlotRow(_ slot: KeyPackagesPresentation.CurrentSlot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                keyKindBadge(slot.kind)
                Spacer(minLength: 4)
                Text(slotStatusLabel(slot))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(slot.published ? QuantumSafePalette.accent : .secondary)
            }

            Text(verbatim: slot.ciphersuiteSummary)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)

            if let slotID = slot.slotID {
                labeledHexRow(label: "d-tag", value: slotID)
            }
            if let eventID = slot.eventID {
                labeledHexRow(label: L10n.string("Event"), value: eventID)
            }
            if let pqKey = slot.pqKeyHashHex {
                labeledHexRow(label: L10n.string("Quantum-Safe Key"), value: pqKey)
            }

            metadataLine(publishedAt: slot.publishedAt, bytes: slot.bytes)

            if !slot.sourceRelays.isEmpty {
                Text(Self.sanitizedRelays(slot.sourceRelays))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
    }

    private func relayHistoryRow(_ event: AccountKeyPackageRelayEventFfi) -> some View {
        let isCurrent = model.presentation.isCurrentEvent(event)
        let kind = model.presentation.classifyKind(
            eventIdHex: event.eventIdHex,
            keyPackageId: event.keyPackageId
        )
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                keyKindBadge(kind)
                Spacer(minLength: 4)
                Text(isCurrent ? L10n.string("Current") : L10n.string("Previous key"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isCurrent ? QuantumSafePalette.accent : .secondary)
            }
            if !event.keyPackageId.isEmpty {
                labeledHexRow(label: "d-tag", value: event.keyPackageId)
            }
            labeledHexRow(label: L10n.string("Event"), value: event.eventIdHex)
            metadataLine(publishedAt: event.createdAt, bytes: event.keyPackageBytes)
            if !event.sourceRelays.isEmpty {
                Text(Self.sanitizedRelays(event.sourceRelays))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func keyKindBadge(_ kind: KeyPackagesPresentation.KeyPackageKind) -> some View {
        switch kind {
        case .postQuantum:
            Label("Quantum-Safe", systemImage: "checkmark.shield.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(QuantumSafePalette.accent)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(QuantumSafePalette.badgeFill, in: Capsule())
        case .classical:
            Label("Classical", systemImage: "key")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color(.tertiarySystemFill), in: Capsule())
        case .unknown:
            Label(L10n.string("Unknown"), systemImage: "key")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color(.tertiarySystemFill), in: Capsule())
        }
    }

    private func slotStatusLabel(_ slot: KeyPackagesPresentation.CurrentSlot) -> String {
        if slot.replacementPending { return L10n.string("Updating…") }
        if slot.published { return L10n.string("Published") }
        return L10n.string("Not published")
    }

    private func labeledHexRow(label: String, value: String) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: "\(label):")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: shortHex(value))
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
        }
    }

    @ViewBuilder
    private func metadataLine(publishedAt: UInt64?, bytes: UInt64?) -> some View {
        let published = publishedAt.flatMap { Self.publishedDescription($0) }
        let size = (bytes ?? 0) > 0 ? bytes.map { Self.byteCount($0) } : nil
        if published != nil || size != nil {
            HStack(spacing: 6) {
                if let published {
                    Text(published)
                }
                if published != nil && size != nil {
                    Text(verbatim: "·")
                }
                if let size {
                    Text(size)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func packageDetails(identifier: String, publishedAt: UInt64?, bytes: UInt64?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(shortHex(identifier))
                .font(.body.monospaced())
            metadataLine(publishedAt: publishedAt, bytes: bytes)
        }
        .padding(.vertical, 4)
    }

    private func otherPackageRow(_ package: AccountKeyPackageFfi) -> some View {
        let isDeleting = model.deletingEventIds.contains(package.eventIdHex)
        let kind = model.presentation.classifyKind(
            eventIdHex: package.eventIdHex,
            keyPackageId: package.keyPackageId
        )
        let localState = model.inventory.first(where: { $0.record.eventIdHex == package.eventIdHex })?.localState
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                keyKindBadge(kind)
                Spacer(minLength: 4)
                if let localState {
                    Text(KeyPackagesPresentation.ownershipLabel(localState))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !package.keyPackageId.isEmpty {
                labeledHexRow(label: "d-tag", value: package.keyPackageId)
            }
            labeledHexRow(label: L10n.string("Event"), value: package.eventIdHex)
            metadataLine(publishedAt: package.publishedAt, bytes: package.keyPackageBytes)
            if !package.sourceRelays.isEmpty {
                Text(Self.sanitizedRelays(package.sourceRelays))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .opacity(isDeleting ? 0.5 : 1)
        .swipeActions(edge: .trailing) {
            WNSwipeActionButton(title: L10n.string("Delete"), systemImage: "trash.fill", tint: .red) {
                Task { await model.delete(package, using: appState) }
            }
            .disabled(isDeleting || model.isPublishing)
        }
    }

    // MARK: - Formatting

    private func shortHex(_ hex: String) -> String {
        let capped = String(hex.prefix(64))
        guard capped.count > 14 else { return capped }
        return "\(capped.prefix(8))…\(capped.suffix(6))"
    }

    /// `ts` is a relay-influenced timestamp (seconds since epoch). Anyone can
    /// publish anything to a relay, so clamp into the signed range before the
    /// `TimeInterval` conversion rather than trusting the raw value — matching
    /// the defensive `Int64(clamping:)` projection in
    /// `PrivacySecuritySettingsProjection`.
    static func publishedDescription(_ ts: UInt64) -> String? {
        guard ts > 0 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(Int64(clamping: ts)))
        return L10n.formatted("Published %@", date.formatted(.relative(presentation: .named)))
    }

    /// `bytes` is a relay-influenced size. `Int64(bytes)` traps on hostile
    /// values near `UInt64.max`; clamp at the display boundary instead, as
    /// `PrivacySecuritySettingsProjection.byteCount` already does.
    static func byteCount(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
    static func sanitizedRelays(_ relays: [String]) -> String {
        relays.prefix(4)
            .compactMap { ContentSanitizer.relayDisplayLine($0, maxLength: 120) }
            .joined(separator: ", ")
    }

}
