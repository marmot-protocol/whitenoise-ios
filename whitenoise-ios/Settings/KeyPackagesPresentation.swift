import Foundation
import MarmotKit

struct KeyPackagesPresentation {
    enum KeyPackageKind: Equatable, Sendable {
        case postQuantum
        case classical
    }

    struct CurrentPackage {
        let identifier: String
        let publishedAt: UInt64?
        let bytes: UInt64?
    }

    struct CurrentSlot: Identifiable, Equatable, Sendable {
        let ciphersuite: UInt16
        let kind: KeyPackageKind
        let slotID: String?
        let eventID: String?
        let published: Bool
        let replacementPending: Bool
        let publishedAt: UInt64?
        let bytes: UInt64?
        let pqKeyHashHex: String?
        let sourceRelays: [String]

        var id: UInt16 { ciphersuite }

        var ciphersuiteSummary: String {
            switch ciphersuite {
            case 0x0020: "0x0020 · X-Wing + ML-DSA-44"
            case 0x0001: "0x0001 · X25519 + Ed25519"
            default: String(format: "0x%04x", ciphersuite)
            }
        }
    }

    /// Post-quantum KeyPackages carry ML-KEM / ML-DSA material (~16 KB), while
    /// classical 0x0001 packages are ~0.5–2 KB. Used only when a historical or
    /// other-device relay event isn't matched to one of this device's slots.
    private static let postQuantumByteThreshold: UInt64 = 4_096

    var current: CurrentPackage?
    var currentSlots: [CurrentSlot] = []
    var otherRelayPackages: [AccountKeyPackageFfi] = []
    private var slotKindByEventID: [String: KeyPackageKind] = [:]
    private var slotKindBySlotID: [String: KeyPackageKind] = [:]
    private var currentEventIDs: Set<String> = []

    static func ownershipLabel(_ state: AccountKeyPackageLocalStateFfi) -> String {
        switch state {
        case .notLocal: L10n.string("Observed on relays")
        case .current: L10n.string("Current on this device")
        case .pendingReplacement: L10n.string("Pending replacement on this device")
        case .retainedPrivateMaterial: L10n.string("Retained on this device")
        case .otherOwned: L10n.string("Owned by this device")
        }
    }

    static func kind(forCiphersuite ciphersuite: UInt16) -> KeyPackageKind {
        QuantumChatReadinessPresentation.isPostQuantumCiphersuite(ciphersuite) ? .postQuantum : .classical
    }

    func classifyKind(eventIdHex: String, keyPackageId: String, bytes: UInt64) -> KeyPackageKind {
        if let kind = slotKindByEventID[eventIdHex.lowercased()] {
            return kind
        }
        if !keyPackageId.isEmpty, let kind = slotKindBySlotID[keyPackageId.lowercased()] {
            return kind
        }
        return bytes >= Self.postQuantumByteThreshold ? .postQuantum : .classical
    }

    func isCurrentEvent(_ event: AccountKeyPackageRelayEventFfi) -> Bool {
        event.isCurrent || currentEventIDs.contains(event.eventIdHex.lowercased())
    }

    init() {}

    init(
        inventory: [AccountKeyPackageInventoryEntryFfi],
        status: KeyPackageMaintenanceStatusFfi? = nil,
        securityStatus: DeviceSecurityStatusFfi? = nil
    ) {
        let current = inventory.first { $0.localState == .current }?.record
        self.init(
            packages: inventory.map(\.record),
            currentReference: current?.keyPackageRefHex ?? status?.currentKeyPackageRefHex,
            currentEventID: current?.eventIdHex ?? status?.authoredEventIdHex,
            publishedAt: current?.publishedAt ?? status?.authoredEventCreatedAt,
            securityStatus: securityStatus
        )
    }

    init(packages: [AccountKeyPackageFfi], status: KeyPackageMaintenanceStatusFfi?) {
        self.init(
            packages: packages,
            currentReference: status?.currentKeyPackageRefHex,
            currentEventID: status?.authoredEventIdHex,
            publishedAt: status?.authoredEventCreatedAt,
            securityStatus: nil
        )
    }

    init(
        packages: [AccountKeyPackageFfi],
        currentReference: String?,
        currentEventID: String?,
        publishedAt: UInt64? = nil,
        securityStatus: DeviceSecurityStatusFfi? = nil
    ) {
        let reference = currentReference.flatMap { $0.isEmpty ? nil : $0 }
        let eventID = currentEventID.flatMap { $0.isEmpty ? nil : $0 }
        let sorted = packages.sorted {
            if $0.publishedAt != $1.publishedAt { return $0.publishedAt > $1.publishedAt }
            return $0.eventIdHex < $1.eventIdHex
        }
        if let reference {
            // The lifecycle identifies current material; relay timestamps cannot elect it.
            let record = sorted.first {
                $0.keyPackageRefHex == reference && (eventID == nil || $0.eventIdHex == eventID)
            }
            current = CurrentPackage(
                identifier: eventID ?? record?.eventIdHex ?? reference,
                publishedAt: publishedAt ?? record?.publishedAt,
                bytes: record?.keyPackageBytes
            )
            if let currentEvent = eventID ?? record?.eventIdHex {
                currentEventIDs.insert(currentEvent.lowercased())
            }
        }

        if let securityStatus {
            let slots = securityStatus.keyPackageSlots.map { slot -> CurrentSlot in
                let kind = Self.kind(forCiphersuite: slot.ciphersuite)
                let slotEvent = slot.eventIdHex.flatMap { $0.isEmpty ? nil : $0 }
                let slotID = slot.slotIdHex.flatMap { $0.isEmpty ? nil : $0 }
                let matchingRecord: AccountKeyPackageFfi? = if let slotEvent {
                    sorted.first { $0.eventIdHex.caseInsensitiveCompare(slotEvent) == .orderedSame }
                } else if slot.published, let slotID {
                    sorted.first { $0.keyPackageId.caseInsensitiveCompare(slotID) == .orderedSame }
                } else {
                    nil
                }
                let resolvedEventID = slotEvent ?? matchingRecord?.eventIdHex
                if let resolvedEventID {
                    let normalized = resolvedEventID.lowercased()
                    slotKindByEventID[normalized] = kind
                    currentEventIDs.insert(normalized)
                }
                if let slotID {
                    slotKindBySlotID[slotID.lowercased()] = kind
                }
                return CurrentSlot(
                    ciphersuite: slot.ciphersuite,
                    kind: kind,
                    slotID: slotID,
                    eventID: resolvedEventID,
                    published: slot.published,
                    replacementPending: slot.replacementPending,
                    publishedAt: slot.publishedAt ?? matchingRecord?.publishedAt,
                    bytes: matchingRecord?.keyPackageBytes,
                    pqKeyHashHex: slot.accountPqKeyHashHex.flatMap { $0.isEmpty ? nil : $0 },
                    sourceRelays: matchingRecord?.sourceRelays ?? []
                )
            }
            // Show quantum-safe slots first, then classical.
            currentSlots = slots.sorted { lhs, rhs in
                if lhs.kind != rhs.kind { return lhs.kind == .postQuantum }
                return lhs.ciphersuite < rhs.ciphersuite
            }
        }

        var seenEvents = Set<String>()
        otherRelayPackages = sorted.filter { package in
            let normalizedEvent = package.eventIdHex.lowercased()
            guard package.relay,
                  package.keyPackageRefHex != reference,
                  !currentEventIDs.contains(normalizedEvent)
            else { return false }
            return seenEvents.insert(normalizedEvent).inserted
        }
    }
}
