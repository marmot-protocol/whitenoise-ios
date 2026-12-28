import Testing
import Foundation
import Observation
import Synchronization
@testable import whitenoise_ios
@testable import MarmotKit

/// Profile fetch and projection-load queue bookkeeping. Tests that open a
/// Marmot runtime via `withTestClient` declare `.marmotRuntimeConcurrencyLimit`.
@MainActor
struct AppStateProfileQueueTests {
    private enum SimulatedRelayError: Error {
        case timedOut
    }

    private static func allowedClassifications(_ endpoints: [String]) -> [RelayEndpointClassificationFfi] {
        endpoints.map {
            RelayEndpointClassificationFfi(endpoint: $0, normalizedEndpoint: $0, policy: .allowed)
        }
    }

    @Test func foregroundMaintenancePausePreservesPendingProfileWork() async throws {
        let appState = AppState.test()
        let loading = hex("36")
        let refreshing = hex("37")
        appState.profileStore.queuedProfileProjectionLoadIDs = [loading]
        appState.profileStore.scheduledProfileProjectionLoadIDs = [loading]
        appState.profileStore.profileProjectionRefreshAfterLoadIDs = [loading]
        appState.profileStore.queuedProfileFetchIDs = [refreshing]
        appState.profileStore.scheduledProfileFetchIDs = [refreshing]

        _ = appState.pauseProfileFetchQueue()

        #expect(appState.profileStore.queuedProfileProjectionLoadIDs == [loading])
        #expect(appState.profileStore.scheduledProfileProjectionLoadIDs == [loading])
        #expect(appState.profileStore.profileProjectionRefreshAfterLoadIDs == [loading])
        #expect(appState.profileStore.queuedProfileFetchIDs == [refreshing])
        #expect(appState.profileStore.scheduledProfileFetchIDs == [refreshing])
        #expect(appState.profileStore.profileProjectionCacheNeedsReloadOnResume)
    }

    @Test func cancelProfileFetchQueuePreservesProfileProjectionLoadVersions() async throws {
        // Regression for #353 (corrected per adversarial review of PR #357):
        // `cancelProfileFetchQueue()` runs on every background suspension (via
        // `cancelForegroundMaintenance`). A direct `reloadProfileProjection`
        // caller can be suspended at its `await` holding an already-captured
        // version token. If this method reset the whole version map, a later
        // load for the same id would restart the per-id counter and re-issue a
        // token that COLLIDES with the suspended caller's captured value (ABA),
        // letting stale data pass the staleness guard. So it must clear the
        // sibling queues (bounded to in-flight work) while PRESERVING the
        // monotonic version map. Eviction happens instead via post-load pruning
        // and full sign-out — covered by the tests below.
        let appState = AppState.test()
        appState.profileStore.queuedProfileProjectionLoadIDs = [hex("44")]
        appState.profileStore.scheduledProfileProjectionLoadIDs = [hex("44"), hex("55")]
        appState.profileStore.profileProjectionRefreshAfterLoadIDs = [hex("55")]
        appState.profileStore.profileProjectionLoadVersions = [hex("44"): 3, hex("55"): 1]

        _ = appState.cancelProfileFetchQueue()

        // Sibling queues are cleared...
        #expect(appState.profileStore.queuedProfileProjectionLoadIDs.isEmpty)
        #expect(appState.profileStore.scheduledProfileProjectionLoadIDs.isEmpty)
        #expect(appState.profileStore.profileProjectionRefreshAfterLoadIDs.isEmpty)
        // ...but the monotonic version map survives, so a suspended direct
        // reload's captured token cannot be reused by a re-bump after resume.
        #expect(appState.profileStore.profileProjectionLoadVersions == [hex("44"): 3, hex("55"): 1])
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func negativeRefreshCooldownBackoffsAndStopsInfiniteRefetchForUnknownPeer() async throws {
        #expect(ProfileStore.negativeRefreshCooldown(forAttempt: 1) == .seconds(60))
        #expect(ProfileStore.negativeRefreshCooldown(forAttempt: 2) == .seconds(120))
        #expect(ProfileStore.negativeRefreshCooldown(forAttempt: 3) == .seconds(240))
        #expect(ProfileStore.negativeRefreshCooldown(forAttempt: 20) == .seconds(3_600))

        try await withTestClient { client in
            let appState = AppState.test(client: client)
            var currentNow = ContinuousClock.now
            let peer = hex("71")
            var refreshCalls = 0
            let store = ProfileStore(
                now: { currentNow },
                loadProjections: { _, requests in
                    Dictionary(uniqueKeysWithValues: requests.map { req in
                        (req.accountIdHex, ProfileDisplayProjection(profile: nil, projectedName: nil, localAccountLabel: nil))
                    })
                },
                relayTransport: ProfileStore.RelayRefreshTransport(
                    bootstrapRelays: { _, _ in ["wss://bootstrap.example"] },
                    classifyRelayEndpoints: { _, candidates in Self.allowedClassifications(candidates) },
                    cachedTargetRelays: { _, _ in [] },
                    refreshProfile: { _, _, _ in
                        refreshCalls += 1
                    },
                    refreshTargetRelays: { _, _, _ in [] }
                )
            )
            store.appState = appState
            store.profileProjectionCache[peer] = ProfileDisplayProjection(
                profile: nil,
                projectedName: nil,
                localAccountLabel: nil
            )

            // First visible read triggers one relay refresh attempt.
            #expect(store.knownDisplayName(forAccountIdHex: peer) == nil)
            try await eventually { refreshCalls == 1 && store.profileFetchQueueTask == nil }
            #expect(store.isInNegativeRefreshCooldown(forAccountIdHex: peer))
            #expect(store.negativeRefreshCooldowns[peer]?.failedAttempts == 1)

            // Repeated reads during the 60s cooldown must not re-enqueue the peer.
            for _ in 0..<5 {
                #expect(store.knownDisplayName(forAccountIdHex: peer) == nil)
            }
            #expect(store.queuedProfileFetchIDs.isEmpty)
            #expect(store.profileFetchQueueTask == nil)
            #expect(refreshCalls == 1)

            // Once cooldown expires, a read triggers attempt 2 with 120s backoff.
            currentNow = currentNow.advanced(by: .seconds(60))
            #expect(store.knownDisplayName(forAccountIdHex: peer) == nil)
            try await eventually { refreshCalls == 2 && store.profileFetchQueueTask == nil }
            #expect(store.negativeRefreshCooldowns[peer]?.failedAttempts == 2)

            // At +60s into the 120s backoff, it is still suppressed.
            currentNow = currentNow.advanced(by: .seconds(60))
            #expect(store.knownDisplayName(forAccountIdHex: peer) == nil)
            #expect(store.queuedProfileFetchIDs.isEmpty)
            #expect(refreshCalls == 2)

            // Seeding a discovered profile clears negative cooldown immediately.
            store.seedDiscoveredProfile(
                UserProfileMetadataFfi(
                    name: "Alice",
                    displayName: "Alice",
                    about: nil,
                    picture: nil,
                    banner: nil,
                    nip05: nil,
                    lud16: nil
                ),
                forAccountIdHex: peer
            )
            #expect(store.negativeRefreshCooldowns[peer] == nil)
            #expect(store.knownDisplayName(forAccountIdHex: peer) == "Alice")
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func partialRelayLookupFailureDoesNotTriggerNegativeRefreshCooldown() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            let peer = hex("81")
            let bootstrapRelay = "wss://bootstrap.example"
            let discoveredRelay = "wss://target.example"
            var requestedRoutes: [[String]] = []
            var failDiscovery = false
            let store = ProfileStore(
                loadProjections: { _, requests in
                    Dictionary(uniqueKeysWithValues: requests.map { req in
                        (req.accountIdHex, ProfileDisplayProjection(profile: nil, projectedName: nil, localAccountLabel: nil))
                    })
                },
                relayTransport: ProfileStore.RelayRefreshTransport(
                    bootstrapRelays: { _, _ in [bootstrapRelay] },
                    classifyRelayEndpoints: { _, candidates in Self.allowedClassifications(candidates) },
                    cachedTargetRelays: { _, _ in [] },
                    refreshProfile: { _, _, relays in
                        requestedRoutes.append(relays)
                        if relays.contains(discoveredRelay) {
                            throw SimulatedRelayError.timedOut
                        }
                    },
                    refreshTargetRelays: { _, _, _ in
                        if failDiscovery {
                            throw SimulatedRelayError.timedOut
                        }
                        return [discoveredRelay]
                    }
                )
            )
            store.appState = appState

            // Bootstrap lookup succeeds with no metadata, discovery finds a new
            // target relay, and the follow-up query to that target relay times out:
            // must be classified transient (no negative backoff).
            #expect(store.knownDisplayName(forAccountIdHex: peer) == nil)
            try await eventually { requestedRoutes.count == 2 && store.profileFetchQueueTask == nil }
            #expect(requestedRoutes == [[bootstrapRelay], [discoveredRelay, bootstrapRelay]])
            #expect(!store.isInNegativeRefreshCooldown(forAccountIdHex: peer))
            #expect(store.negativeRefreshCooldowns[peer] == nil)

            // Incomplete discovery after an empty bootstrap lookup must also
            // avoid negative backoff and remain immediately retryable.
            failDiscovery = true
            #expect(store.knownDisplayName(forAccountIdHex: peer) == nil)
            try await eventually { requestedRoutes.count == 3 && store.profileFetchQueueTask == nil }
            #expect(!store.isInNegativeRefreshCooldown(forAccountIdHex: peer))
            #expect(store.negativeRefreshCooldowns[peer] == nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func resumeMarksCachedProjectionsStaleLazilyWithoutEagerRequeueStorm() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            let store = ProfileStore(loadProjections: { _, requests in
                Dictionary(uniqueKeysWithValues: requests.map { req in
                    (
                        req.accountIdHex,
                        ProfileDisplayProjection(profile: nil, projectedName: "Refreshed \(req.accountIdHex.prefix(2))", localAccountLabel: nil)
                    )
                })
            })
            store.appState = appState

            let peers = (1...20).map { String(format: "%064x", $0) }
            for peer in peers {
                store.profileProjectionCache[peer] = ProfileDisplayProjection(
                    profile: nil,
                    projectedName: "Warm \(peer.prefix(2))",
                    localAccountLabel: nil
                )
            }

            let generationBeforeResume = appState.profileRefreshGeneration
            let target = peers[0]
            let targetInvalidations = Mutex(0)
            withObservationTracking {
                _ = store.cachedKnownDisplayName(forAccountIdHex: target)
            } onChange: {
                targetInvalidations.withLock { $0 += 1 }
            }
            _ = store.pauseProfileFetchQueue()
            store.resumeProfileFetchQueueIfNeeded()

            // Resuming must NOT eagerly enqueue all 20 cached peers, yet it
            // must bump `profileRefreshGeneration` once and invalidate per-ID
            // observers so currently visible views re-read and trigger lazy
            // hydration for only visible rows.
            #expect(appState.profileRefreshGeneration == generationBeforeResume + 1)
            #expect(targetInvalidations.withLock { $0 } == 1)
            #expect(store.queuedProfileProjectionLoadIDs.isEmpty)
            #expect(store.profileProjectionLoadTask == nil)
            #expect(store.staleProfileProjectionIDs.count == 20)

            // Reading one visible peer returns warm cached data immediately and
            // lazily queues a refresh for ONLY that peer.
            appState.setAppSceneActive(false)
            #expect(store.knownDisplayName(forAccountIdHex: target) == "Warm 00")
            #expect(store.queuedProfileProjectionLoadIDs == [target])
            #expect(store.staleProfileProjectionIDs.count == 19)
            _ = store.cancelProfileFetchQueue()
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func batchProjectionLoadNotifiesProfileRefreshGenerationOncePerBatch() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            let store = ProfileStore(loadProjections: { _, requests in
                Dictionary(uniqueKeysWithValues: requests.map { req in
                    (
                        req.accountIdHex,
                        ProfileDisplayProjection(
                            profile: nil,
                            projectedName: "Batch \(req.accountIdHex.suffix(2))",
                            localAccountLabel: nil
                        )
                    )
                })
            })
            store.appState = appState

            let peers = (1...12).map { String(format: "%064x", $0) }
            let generationBefore = appState.profileRefreshGeneration

            // Queue all 12 peers while inactive so they run together in a single batch.
            appState.setAppSceneActive(false)
            for peer in peers {
                store.warmProfileProjection(forAccountIdHex: peer)
            }
            #expect(store.queuedProfileProjectionLoadIDs.count == 12)

            appState.setAppSceneActive(true)
            store.resumeProfileFetchQueueIfNeeded()
            try await eventually {
                store.profileProjectionLoadTask == nil && store.profileProjectionCache.count == 12
            }

            // All 12 changed entries in one batch must emit a single generation bump.
            #expect(appState.profileRefreshGeneration == generationBefore + 1)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func nameOnlyProjectionSchedulesBoundedRefreshAndRecoversPictureWithoutRestart() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            var currentNow = ContinuousClock.now
            let peer = hex("91")
            var currentPicture: String?
            var refreshCalls = 0
            let store = ProfileStore(
                now: { currentNow },
                loadProjections: { _, requests in
                    Dictionary(uniqueKeysWithValues: requests.map { req in
                        (
                            req.accountIdHex,
                            ProfileDisplayProjection(
                                profile: UserProfileMetadataFfi(
                                    name: "Alice",
                                    displayName: "Alice",
                                    about: nil,
                                    picture: currentPicture,
                                    banner: nil,
                                    nip05: nil,
                                    lud16: nil
                                ),
                                projectedName: "Alice",
                                localAccountLabel: nil
                            )
                        )
                    })
                },
                relayTransport: ProfileStore.RelayRefreshTransport(
                    bootstrapRelays: { _, _ in ["wss://bootstrap.example"] },
                    classifyRelayEndpoints: { _, candidates in Self.allowedClassifications(candidates) },
                    cachedTargetRelays: { _, _ in [] },
                    refreshProfile: { _, _, _ in refreshCalls += 1 },
                    refreshTargetRelays: { _, _, _ in [] }
                )
            )
            store.appState = appState

            // Initial invite/direct-peer warming loads a name-only projection and
            // schedules a single deduplicated relay refresh even though hasRemoteIdentity is true.
            store.warmProfileProjection(forAccountIdHex: peer, refreshAfterLoad: true)
            _ = store.knownDisplayName(forAccountIdHex: peer)
            _ = store.avatarURL(forAccountIdHex: peer)
            try await eventually {
                store.profileProjectionLoadTask == nil
                    && store.profileFetchQueueTask == nil
                    && refreshCalls == 1
            }

            // A genuinely pictureless profile enters bounded backoff and does not
            // re-enqueue on repeated renders during cooldown.
            #expect(store.knownDisplayName(forAccountIdHex: peer) == "Alice")
            #expect(store.avatarURL(forAccountIdHex: peer) == nil)
            #expect(store.isInNegativeRefreshCooldown(forAccountIdHex: peer))
            for _ in 0..<5 {
                #expect(store.avatarURL(forAccountIdHex: peer) == nil)
            }
            #expect(store.queuedProfileFetchIDs.isEmpty)
            #expect(refreshCalls == 1)

            // Once cooldown expires and the contact publishes a picture, a visible
            // read recovers it without an account switch or restart.
            let generationBeforeRecovery = appState.profileRefreshGeneration
            currentPicture = "https://example.com/alice-v1.png"
            currentNow = currentNow.advanced(by: ProfileStore.initialNegativeRefreshCooldown)
            _ = store.avatarURL(forAccountIdHex: peer)
            try await eventually {
                store.profileFetchQueueTask == nil && refreshCalls == 2
            }

            #expect(store.avatarURL(forAccountIdHex: peer)?.absoluteString == "https://example.com/alice-v1.png")
            #expect(appState.profileRefreshGeneration > generationBeforeRecovery)
            #expect(!store.isInNegativeRefreshCooldown(forAccountIdHex: peer))
            #expect(store.isProfileFresh(forAccountIdHex: peer))
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func staleCompleteProfileRefreshesForChangedURLAndRemovalWhileRetainingValidPixelsOnTransientFailure() async throws {
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            var currentNow = ContinuousClock.now
            let peer = hex("92")
            var currentPicture: String? = "https://example.com/v1.png"
            var shouldFailRefresh = false
            var refreshCalls = 0
            let store = ProfileStore(
                now: { currentNow },
                loadProjections: { _, requests in
                    Dictionary(uniqueKeysWithValues: requests.map { req in
                        (
                            req.accountIdHex,
                            ProfileDisplayProjection(
                                profile: UserProfileMetadataFfi(
                                    name: "Bob",
                                    displayName: "Bob",
                                    about: nil,
                                    picture: currentPicture,
                                    banner: nil,
                                    nip05: nil,
                                    lud16: nil
                                ),
                                projectedName: "Bob",
                                localAccountLabel: nil
                            )
                        )
                    })
                },
                relayTransport: ProfileStore.RelayRefreshTransport(
                    bootstrapRelays: { _, _ in ["wss://bootstrap.example"] },
                    classifyRelayEndpoints: { _, candidates in Self.allowedClassifications(candidates) },
                    cachedTargetRelays: { _, _ in ["wss://target.example"] },
                    refreshProfile: { _, _, _ in
                        refreshCalls += 1
                        if shouldFailRefresh {
                            throw SimulatedRelayError.timedOut
                        }
                    },
                    refreshTargetRelays: { _, _, _ in
                        if shouldFailRefresh {
                            throw SimulatedRelayError.timedOut
                        }
                        return ["wss://target.example"]
                    }
                )
            )
            store.appState = appState

            // Initial load fetches once and marks the complete profile fresh.
            store.warmProfileProjection(forAccountIdHex: peer, refreshAfterLoad: true)
            try await eventually {
                store.profileProjectionLoadTask == nil
                    && store.profileFetchQueueTask == nil
                    && refreshCalls == 1
            }
            #expect(store.avatarURL(forAccountIdHex: peer)?.absoluteString == "https://example.com/v1.png")
            #expect(store.isProfileFresh(forAccountIdHex: peer))

            // Reads inside freshProfileTTL do not re-fetch.
            for _ in 0..<4 {
                #expect(store.avatarURL(forAccountIdHex: peer)?.absoluteString == "https://example.com/v1.png")
            }
            #expect(refreshCalls == 1)

            // After freshness expires, a transient failure retains the valid cached
            // avatar URL and does not enter negative backoff.
            currentNow = currentNow.advanced(by: ProfileStore.freshProfileTTL)
            shouldFailRefresh = true
            _ = store.avatarURL(forAccountIdHex: peer)
            try await eventually { store.profileFetchQueueTask == nil && refreshCalls == 2 }
            #expect(store.avatarURL(forAccountIdHex: peer)?.absoluteString == "https://example.com/v1.png")
            #expect(!store.isInNegativeRefreshCooldown(forAccountIdHex: peer))

            // When connectivity recovers with a changed URL, the projection updates.
            shouldFailRefresh = false
            currentPicture = "https://example.com/v2.png"
            let generationBeforeChange = appState.profileRefreshGeneration
            _ = store.avatarURL(forAccountIdHex: peer)
            try await eventually { store.profileFetchQueueTask == nil && refreshCalls == 3 }
            #expect(store.avatarURL(forAccountIdHex: peer)?.absoluteString == "https://example.com/v2.png")
            #expect(appState.profileRefreshGeneration > generationBeforeChange)

            // Deliberate picture removal clears avatarURL and transitions to bounded backoff.
            currentNow = currentNow.advanced(by: ProfileStore.freshProfileTTL)
            currentPicture = nil
            let generationBeforeRemoval = appState.profileRefreshGeneration
            _ = store.avatarURL(forAccountIdHex: peer)
            try await eventually { store.profileFetchQueueTask == nil && refreshCalls == 4 }
            #expect(store.avatarURL(forAccountIdHex: peer) == nil)
            #expect(appState.profileRefreshGeneration > generationBeforeRemoval)
            #expect(store.isInNegativeRefreshCooldown(forAccountIdHex: peer))
            #expect(!store.isProfileFresh(forAccountIdHex: peer))

            // Account removal and sign-out clear freshness tracking cleanly.
            store.freshProfileRefreshTimestamps[peer] = currentNow
            store.clearForAccountRemoval(accountIdHex: peer)
            #expect(store.freshProfileRefreshTimestamps[peer] == nil)
            store.freshProfileRefreshTimestamps[peer] = currentNow
            store.clearForSignOut()
            #expect(store.freshProfileRefreshTimestamps.isEmpty)
        }
    }

    @Test func perIDProfileSignalsIsolateUpdatesBetweenDistinctAccounts() throws {
        let suiteName = "ProfileSignalIsolation.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let appState = AppState.test()
        appState.profileStore.contactNicknameDefaults = defaults
        let peerA = hex("a1")
        let peerB = hex("b2")
        let localHex = hex("c3")

        let aInvalidations = Mutex(0)
        let bInvalidations = Mutex(0)
        withObservationTracking {
            _ = appState.cachedKnownDisplayName(forAccountIdHex: peerA)
            _ = appState.cachedProfile(forAccountIdHex: peerA)
        } onChange: {
            aInvalidations.withLock { $0 += 1 }
        }
        withObservationTracking {
            _ = appState.cachedKnownDisplayName(forAccountIdHex: peerB)
            _ = appState.cachedProfile(forAccountIdHex: peerB)
        } onChange: {
            bInvalidations.withLock { $0 += 1 }
        }

        let generationBefore = appState.profileRefreshGeneration
        appState.seedDiscoveredProfile(
            UserProfileMetadataFfi(
                name: nil,
                displayName: "Alice",
                about: nil,
                picture: nil,
                banner: nil,
                nip05: nil,
                lud16: nil
            ),
            forAccountIdHex: peerA
        )

        #expect(aInvalidations.withLock { $0 } == 1)
        #expect(bInvalidations.withLock { $0 } == 0)
        #expect(appState.profileRefreshGeneration == generationBefore + 1)
        #expect(appState.cachedKnownDisplayName(forAccountIdHex: peerA) == "Alice")

        // Local account label updates invalidate only the affected account.
        let localInvalidations = Mutex(0)
        withObservationTracking {
            _ = appState.cachedKnownDisplayName(forAccountIdHex: localHex)
        } onChange: {
            localInvalidations.withLock { $0 += 1 }
        }
        appState.accountStore.accounts = [accountSummary("My Profile", byte: "c3")]
        appState.updateProfileProjectionLocalAccountLabels()

        #expect(localInvalidations.withLock { $0 } == 1)
        #expect(bInvalidations.withLock { $0 } == 0)
        #expect(appState.cachedKnownDisplayName(forAccountIdHex: localHex) == "My Profile")

        // Removing one account invalidates only that account's signal.
        let removalInvalidations = Mutex(0)
        withObservationTracking {
            _ = appState.cachedKnownDisplayName(forAccountIdHex: localHex)
        } onChange: {
            removalInvalidations.withLock { $0 += 1 }
        }
        appState.profileStore.clearForAccountRemoval(accountIdHex: localHex)

        #expect(removalInvalidations.withLock { $0 } == 1)
        #expect(bInvalidations.withLock { $0 } == 0)
    }

    @Test func lateProfileObserversStillReceiveUpdatesAfterBrowsingThousandsOfPeers() {
        let store = ProfileStore()
        for index in 0..<3_000 {
            _ = store.cachedProfile(forAccountIdHex: String(format: "%064x", index))
        }

        let peer = hex("cf")
        let changed = Mutex(false)
        withObservationTracking {
            _ = store.cachedProfile(forAccountIdHex: peer)
        } onChange: {
            changed.withLock { $0 = true }
        }
        let profile = UserProfileMetadataFfi(
            name: nil, displayName: "Alice", about: nil, picture: nil, banner: nil, nip05: nil, lud16: nil
        )
        store.seedDiscoveredProfile(profile, forAccountIdHex: peer)
        #expect(changed.withLock { $0 })
        #expect(store.cachedProfile(forAccountIdHex: peer)?.displayName == "Alice")
    }

    @Test func perIDProfileSignalsInvalidateOnNicknamesAndSignOut() throws {
        let suiteName = "ProfileSignalNicknames.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let appState = AppState.test()
        appState.profileStore.contactNicknameDefaults = defaults
        let owner = accountSummary("me", byte: "aa")
        appState.accountStore.accounts = [owner]
        appState.activeAccountRef = owner.label

        let peerA = hex("ab")
        let peerB = hex("b2")

        // With zero nicknames (empty fast path), setting the first nickname for
        // peerA must still wake peerA's observer without waking peerB's.
        let mixedCasePeer = hex("Ab")
        let aFirstNickname = Mutex(0)
        let bFirstNickname = Mutex(0)
        withObservationTracking {
            _ = appState.contactNickname(forAccountIdHex: mixedCasePeer)
        } onChange: {
            aFirstNickname.withLock { $0 += 1 }
        }
        withObservationTracking {
            _ = appState.contactNickname(forAccountIdHex: peerB)
        } onChange: {
            bFirstNickname.withLock { $0 += 1 }
        }

        appState.setContactNickname("Bestie", forAccountIdHex: peerA)
        #expect(aFirstNickname.withLock { $0 } == 1)
        #expect(bFirstNickname.withLock { $0 } == 0)
        #expect(appState.contactNickname(forAccountIdHex: mixedCasePeer) == "Bestie")

        // Clearing peerA's nickname wakes peerA without waking peerB.
        let aClearNickname = Mutex(0)
        withObservationTracking {
            _ = appState.contactNickname(forAccountIdHex: peerA)
        } onChange: {
            aClearNickname.withLock { $0 += 1 }
        }
        appState.setContactNickname("", forAccountIdHex: peerA)
        #expect(aClearNickname.withLock { $0 } == 1)
        #expect(bFirstNickname.withLock { $0 } == 0)
        #expect(appState.contactNickname(forAccountIdHex: peerA) == nil)

        // Clearing all nicknames for an owner invalidates mounted observers.
        appState.setContactNickname("Friend", forAccountIdHex: peerA)
        let aBulkClear = Mutex(0)
        let bBulkClear = Mutex(0)
        withObservationTracking {
            _ = appState.contactNickname(forAccountIdHex: peerA)
        } onChange: {
            aBulkClear.withLock { $0 += 1 }
        }
        withObservationTracking {
            _ = appState.contactNickname(forAccountIdHex: peerB)
        } onChange: {
            bBulkClear.withLock { $0 += 1 }
        }
        appState.profileStore.clearContactNicknames(ownerAccountIdHex: owner.accountIdHex)
        #expect(aBulkClear.withLock { $0 } == 1)
        #expect(bBulkClear.withLock { $0 } == 1)

        // Full sign-out bumps every active signal before dropping it so mounted
        // views invalidate and re-subscribe cleanly.
        let signOutInvalidations = Mutex(0)
        withObservationTracking {
            _ = appState.cachedKnownDisplayName(forAccountIdHex: peerA)
        } onChange: {
            signOutInvalidations.withLock { $0 += 1 }
        }
        appState.profileStore.clearForSignOut()
        #expect(signOutInvalidations.withLock { $0 } == 1)

        let postSignOutInvalidations = Mutex(0)
        withObservationTracking {
            _ = appState.cachedKnownDisplayName(forAccountIdHex: peerA)
        } onChange: {
            postSignOutInvalidations.withLock { $0 += 1 }
        }
        appState.seedDiscoveredProfile(
            UserProfileMetadataFfi(
                name: nil,
                displayName: "After Sign Out",
                about: nil,
                picture: nil,
                banner: nil,
                nip05: nil,
                lud16: nil
            ),
            forAccountIdHex: peerA
        )
        #expect(postSignOutInvalidations.withLock { $0 } == 1)
    }
}
