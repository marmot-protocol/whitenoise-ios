import Foundation
import Testing
@testable import whitenoise_ios

struct MediaAutoDownloadMatrixTests {
    @Test func mostRestrictiveNetworkWins() {
        let matrix = MediaAutoDownloadMatrix.defaultMatrix
        // Wi-Fi alone: video enabled by default.
        #expect(matrix.shouldAutoDownload(.video, activeNetworks: [.wifi]))
        // Wi-Fi that is also metered (hotspot / Low Data Mode): video is OFF
        // for metered, and the most restrictive condition wins.
        #expect(!matrix.shouldAutoDownload(.video, activeNetworks: [.wifi, .metered]))
        // Images are ON everywhere by default, so they survive the overlap.
        #expect(matrix.shouldAutoDownload(.image, activeNetworks: [.wifi, .metered]))
    }

    @Test func offlineOrUnknownNeverAutoDownloads() {
        let matrix = MediaAutoDownloadMatrix.defaultMatrix
        #expect(!matrix.shouldAutoDownload(.image, activeNetworks: []))
    }

    @Test func defaultsMatchTheReferenceLevels() {
        let matrix = MediaAutoDownloadMatrix.defaultMatrix
        #expect(matrix.level(for: .image) == .wifiAndCellular)
        #expect(matrix.level(for: .audio) == .wifiAndCellular)
        #expect(matrix.level(for: .video) == .wifiOnly)
        #expect(matrix.level(for: .document) == .wifiOnly)
    }

    @Test func levelsProjectOntoCanonicalNetworkSets() {
        var matrix = MediaAutoDownloadMatrix(enabled: [])
        matrix = matrix.setting(.video, to: .wifiAndCellular)
        #expect(matrix.isEnabled(.video, on: .wifi))
        #expect(matrix.isEnabled(.video, on: .mobile))
        #expect(matrix.isEnabled(.video, on: .metered))
        matrix = matrix.setting(.video, to: .wifiOnly)
        #expect(matrix.isEnabled(.video, on: .wifi))
        #expect(!matrix.isEnabled(.video, on: .mobile))
        #expect(!matrix.isEnabled(.video, on: .metered))
        matrix = matrix.setting(.video, to: .never)
        #expect(matrix.level(for: .video) == .never)
        // Setting one type never disturbs another's cells.
        #expect(matrix.setting(.image, to: .wifiAndCellular).level(for: .video) == .never)
    }

    @Test func legacyPerCellMatricesSnapToASensibleLevel() {
        // A matrix written by the earlier per-cell surface: mobile enabled
        // without metered still reads as everywhere; wifi-only cells read as
        // Wi-Fi; a stray metered-only cell reads as never.
        let legacy = MediaAutoDownloadMatrix.fromPreference("image:wifi,image:mobile,audio:wifi,video:metered")
        #expect(legacy?.level(for: .image) == .wifiAndCellular)
        #expect(legacy?.level(for: .audio) == .wifiOnly)
        #expect(legacy?.level(for: .video) == .never)
        #expect(legacy?.level(for: .document) == .never)
    }

    @Test @MainActor func mediaScopesAndContactChangesInvalidateVisibleAndHeldLoads() throws {
        let suite = "MediaPolicyTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let mode = LockdownModeStore(defaults: defaults, detect: { false }, onChange: {})
        let store = MediaAutoDownloadStore(defaults: defaults, lockdownMode: mode)
        let account = String(repeating: "a", count: 64)
        store.setActiveAccount(account)

        let initial = store.attachmentPolicyRevision
        mode.setAvatarScope(.contacts)
        let contactsOnly = store.attachmentPolicyRevision
        #expect(contactsOnly != initial)
        mode.setAttachmentScope(.contacts)
        let beforeContact = store.attachmentPolicyRevision
        let held = store.attachmentPolicyRevision(allowingAutomaticLoads: false)
        #expect(beforeContact != contactsOnly)
        mode.updateContacts([String(repeating: "b", count: 64)], forAccountIdHex: account)
        #expect(store.attachmentPolicyRevision != beforeContact)
        #expect(store.attachmentPolicyRevision(allowingAutomaticLoads: false) != held)
        #expect(store.attachmentPolicyRevision(allowingAutomaticLoads: false) != store.attachmentPolicyRevision)
    }

    @Test @MainActor func freshNativePermissionRestartsVisibleAutomaticLoads() {
        let suiteName = "media-permission-refresh-\(UUID())"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MediaAutoDownloadStore(defaults: defaults)
        let before = TimelineMediaTaskID(contentID: "audio", isVisible: true,
            policyRevision: store.attachmentPolicyRevision)
        store.didApplyAttachmentPermission()
        let after = TimelineMediaTaskID(contentID: "audio", isVisible: true,
            policyRevision: store.attachmentPolicyRevision)
        #expect(before != after)
        #expect(store.matrix == .defaultMatrix)
    }

    @Test @MainActor func matrixPreferenceIsScopedPerAccount() {
        let suiteName = "media-matrix-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MediaAutoDownloadStore(defaults: defaults)
        store.setActiveAccount("aaaa")
        let original = store.attachmentPolicyRevision
        store.setLevel(.never, for: .image)
        #expect(store.matrix.level(for: .image) == .never)
        let restricted = store.attachmentPolicyRevision
        #expect(restricted != original)

        // A different account starts from defaults; switching back restores
        // the first account's choice.
        store.setActiveAccount("bbbb")
        #expect(store.matrix.level(for: .image) == .wifiAndCellular)
        #expect(store.attachmentPolicyRevision != restricted)
        store.setActiveAccount("aaaa")
        #expect(store.matrix.level(for: .image) == .never)
    }

    @Test func preferenceRoundTripsAndIgnoresUnknownCells() {
        let matrix = MediaAutoDownloadMatrix.defaultMatrix
            .toggling(.document, on: .wifi, to: true)
            .toggling(.image, on: .metered, to: false)
        let restored = MediaAutoDownloadMatrix.fromPreference(matrix.toPreference())
        #expect(restored == matrix)
        // Unknown tokens (a future platform's rows) parse without error.
        let partial = MediaAutoDownloadMatrix.fromPreference("image:wifi,video:roaming,garbage")
        #expect(partial?.isEnabled(.image, on: .wifi) == true)
    }

    @Test func networkMatchingStacksConditions() {
        // Hotspot: Wi-Fi transport flagged expensive.
        #expect(MediaAutoDownloadNetwork.matching(
            usesWifi: true, usesCellular: false, isExpensive: true, isConstrained: false
        ) == [.wifi, .metered])
        // Ordinary cellular is mobile only — the system flags all cellular
        // as expensive, and stacking metered would erase the mobile row.
        #expect(MediaAutoDownloadNetwork.matching(
            usesWifi: false, usesCellular: true, isExpensive: true, isConstrained: false
        ) == [.mobile])
        // Low Data Mode stacks metered onto any transport.
        #expect(MediaAutoDownloadNetwork.matching(
            usesWifi: false, usesCellular: true, isExpensive: true, isConstrained: true
        ) == [.mobile, .metered])
        #expect(MediaAutoDownloadNetwork.matching(
            usesWifi: false, usesCellular: false, isExpensive: false, isConstrained: false
        ).isEmpty)
    }
}

struct MediaQualityTests {
    @Test func levelsCarryTheSharedKnobs() {
        #expect(MediaQuality.standard.imageMaxEdgePx == 2048)
        #expect(MediaQuality.high.imageMaxEdgePx == 4096)
        #expect(MediaQuality.standard.audioBitrateBps == 64_000)
        #expect(MediaQuality.high.audioBitrateBps == 96_000)
        #expect(MediaQuality.defaultQuality == .standard)
    }

    @Test func jpegLadderDescendsFromTheLevelCeilingToTheFloor() {
        for level in MediaQuality.allCases {
            let ladder = level.imageJPEGQualityLadder
            #expect(ladder.first == level.imageJPEGQuality)
            #expect(ladder.last == 0.52)
            #expect(ladder == ladder.sorted(by: >))
        }
    }

    @Test func storeRoundTripsAndDefaultsToStandard() {
        let suiteName = "media-quality-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        #expect(MediaQualityStore.quality(defaults: defaults) == .standard)
        MediaQualityStore.setQuality(.high, defaults: defaults)
        #expect(MediaQualityStore.quality(defaults: defaults) == .high)
        MediaQualityStore.setQuality(.standard, defaults: defaults)
        #expect(MediaQualityStore.quality(defaults: defaults) == .standard)
    }

    @Test(arguments: [("low", MediaQuality.standard), ("original", MediaQuality.high)])
    func readsLegacyQualityWithoutWritingUntilAnExplicitChoice(raw: String, expected: MediaQuality) {
        let suiteName = "media-quality-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(raw, forKey: MediaQualityStore.storageKey)

        #expect(MediaQualityStore.quality(defaults: defaults) == expected)
        #expect(defaults.string(forKey: MediaQualityStore.storageKey) == raw)
        #expect(MediaQualityStore.quality(defaults: defaults) == expected)

        let selected: MediaQuality = expected == .standard ? .high : .standard
        MediaQualityStore.setQuality(selected, defaults: defaults)
        #expect(MediaQualityStore.quality(defaults: defaults) == selected)
        #expect(defaults.string(forKey: MediaQualityStore.storageKey) == selected.rawValue)
    }
}

struct MediaVideoDimensionPolicyTests {
    @Test func rejectsNonFiniteZeroAndUnreasonableDimensions() {
        #expect(MediaVideoDimensionPolicy.integerDimension(.nan) == nil)
        #expect(MediaVideoDimensionPolicy.integerDimension(.infinity) == nil)
        #expect(MediaVideoDimensionPolicy.integerDimension(-.infinity) == nil)
        #expect(MediaVideoDimensionPolicy.integerDimension(0) == nil)
        #expect(MediaVideoDimensionPolicy.integerDimension(
            MediaVideoDimensionPolicy.maximumPixelDimension + 1
        ) == nil)
    }

    @Test func acceptsRotatedNegativeAndRoundsFiniteDimensions() {
        #expect(MediaVideoDimensionPolicy.integerDimension(-1_920.4) == 1_920)
        #expect(MediaVideoDimensionPolicy.integerDimension(1_080.6) == 1_081)
        #expect(MediaVideoDimensionPolicy.integerDimension(
            MediaVideoDimensionPolicy.maximumPixelDimension
        ) == Int(MediaVideoDimensionPolicy.maximumPixelDimension))
    }
}

struct MediaConnectivityStateTests {
    private func reading(
        _ generation: UInt64,
        satisfied: Bool,
        networks: Set<MediaAutoDownloadNetwork> = [.wifi]
    ) -> MediaConnectivityState.Reading {
        .init(generation: generation, satisfied: satisfied, networks: networks)
    }

    @Test func coldStartIsOfflineUntilTheFirstPath() {
        var state = MediaConnectivityState()
        #expect(!state.isOnline)
        #expect(state.activeNetworks.isEmpty)

        #expect(state.apply(reading(1, satisfied: true)) == .applied)
        #expect(state.isOnline)
        #expect(state.activeNetworks == [.wifi])
    }

    @Test func firstSatisfiedPathIsNotARestoredTransition() {
        var state = MediaConnectivityState()
        #expect(state.apply(reading(1, satisfied: true)) != .restored)
    }

    @Test func restoredFiresOncePerUnsatisfiedToSatisfiedTransition() {
        var state = MediaConnectivityState()
        #expect(state.apply(reading(1, satisfied: false)) == .applied)
        #expect(state.apply(reading(2, satisfied: true)) == .restored)
        #expect(state.apply(reading(3, satisfied: true, networks: [.mobile])) == .applied)
        #expect(state.apply(reading(4, satisfied: false)) == .applied)
        #expect(state.apply(reading(5, satisfied: true)) == .restored)
    }

    @MainActor
    @Test func aReadingThatChangesNothingLeavesTheDownloadPolicyAlone() throws {
        let suite = "MediaConnectivityStateTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var changes = 0
        let store = MediaAutoDownloadStore(defaults: defaults, onPolicyChange: { changes += 1 })
        // Above anything the real network monitor counts to.
        store.apply(reading(.max - 2, satisfied: true))
        store.apply(reading(.max - 1, satisfied: true))
        #expect(changes == 1)
        store.apply(reading(.max, satisfied: true, networks: [.mobile]))
        #expect(changes == 2)
    }

    @Test func aReadingThatChangesNothingIsOnlyRemembered() {
        var state = MediaConnectivityState()
        #expect(state.apply(reading(1, satisfied: true)) == .applied)
        #expect(state.apply(reading(3, satisfied: true)) == .unchanged)
        // Older than the reading that changed nothing.
        #expect(state.apply(reading(2, satisfied: false)) == .stale)
        #expect(state.apply(reading(4, satisfied: true, networks: [.mobile])) == .applied)
        #expect(state.apply(reading(5, satisfied: false)) == .applied)
        #expect(state.apply(reading(6, satisfied: true, networks: [.mobile])) == .restored)
    }

    @Test func unsatisfiedPathClearsActiveNetworks() {
        var state = MediaConnectivityState()
        _ = state.apply(reading(1, satisfied: true, networks: [.wifi]))
        _ = state.apply(reading(2, satisfied: false, networks: [.wifi]))
        #expect(!state.isOnline)
        #expect(state.activeNetworks.isEmpty)
    }

    @Test func reorderedHandoffKeepsTheNewestPath() {
        var state = MediaConnectivityState()
        _ = state.apply(reading(1, satisfied: false))
        #expect(state.apply(reading(3, satisfied: true, networks: [.mobile])) == .restored)
        #expect(state.apply(reading(2, satisfied: false)) == .stale)
        #expect(state.isOnline)
        #expect(state.activeNetworks == [.mobile])
    }

    @Test func staleSatisfiedPathAfterNewerOfflineDoesNotRestore() {
        var state = MediaConnectivityState()
        _ = state.apply(reading(1, satisfied: false))
        _ = state.apply(reading(3, satisfied: false))
        #expect(state.apply(reading(2, satisfied: true)) == .stale)
        #expect(!state.isOnline)
        #expect(state.apply(reading(4, satisfied: true)) == .restored)
    }

    @Test func duplicateGenerationIsStale() {
        var state = MediaConnectivityState()
        _ = state.apply(reading(1, satisfied: false))
        #expect(state.apply(reading(1, satisfied: true)) == .stale)
        #expect(!state.isOnline)
    }
}
