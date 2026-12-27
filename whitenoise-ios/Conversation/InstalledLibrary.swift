import Foundation
import Observation

/// The account and runtime that emoji sets and stickers are read under.
nonisolated struct LibraryScope: Hashable, Sendable {
    let accountRef: String
    let runtimeGeneration: Int
}

/// What the account has installed of one kind of public content: emoji sets or
/// sticker packs. Reads it once, refreshes it from relays once, and drops it
/// when the account or runtime changes.
@Observable
@MainActor
class InstalledLibrary<Contents> {
    private(set) var contents: Contents
    private(set) var installedCoordinates: Set<String> = []
    private(set) var hasLoadedInstalled = false
    private(set) var installedRevision = 0
    private(set) var isSyncing = false

    @ObservationIgnored private let empty: Contents
    @ObservationIgnored private let coordinates: @MainActor (Contents) -> [String]
    @ObservationIgnored private let read: @MainActor (_ accountRef: String) async throws -> Contents
    @ObservationIgnored private let refresh: @MainActor (_ accountRef: String) async throws -> Void
    @ObservationIgnored let scopeProvider: @MainActor () -> LibraryScope?
    @ObservationIgnored private var scope: LibraryScope?
    @ObservationIgnored private var loadingInstalled: Task<Void, Never>?
    /// A read failed, so the contents on screen may be stale.
    @ObservationIgnored private var needsReload = false
    @ObservationIgnored private(set) var syncedScope: LibraryScope?
    @ObservationIgnored private var syncing: (scope: LibraryScope, task: Task<Void, Error>)?

    /// `read` is local, `refresh` fetches from relays.
    init(scopeProvider: @escaping @MainActor () -> LibraryScope?, empty: Contents,
         coordinates: @escaping @MainActor (Contents) -> [String],
         read: @escaping @MainActor (_ accountRef: String) async throws -> Contents,
         refresh: @escaping @MainActor (_ accountRef: String) async throws -> Void) {
        self.scopeProvider = scopeProvider
        self.empty = empty
        self.coordinates = coordinates
        self.read = read
        self.refresh = refresh
        contents = empty
    }

    /// Whether the contents belong to the account in use. Read-only, so a view
    /// body can ask. Read observed state before it: this isn't observed, and a
    /// body that stopped here would miss the first load.
    var isCurrent: Bool { scopeProvider() == scope }

    func isInstalled(_ coordinate: String) -> Bool {
        let contains = installedCoordinates.contains(coordinate)
        return contains && isCurrent
    }

    /// Reads what is installed once per account and runtime.
    func loadInstalledIfNeeded() async {
        guard currentScope() != nil, !hasLoadedInstalled || needsReload else { return }
        if let loadingInstalled { return await loadingInstalled.value }
        let task = Task { await reloadInstalled() }
        loadingInstalled = task
        await task.value
        loadingInstalled = nil
    }

    /// A failed read keeps what is on screen, and the next load tries again.
    func reloadInstalled() async {
        guard let scope = currentScope() else { return }
        let read = try? await read(scope.accountRef)
        guard currentScope() == scope else { return }
        needsReload = read == nil
        guard let read else { return }
        contents = read
        installedCoordinates = Set(coordinates(read))
        hasLoadedInstalled = true
        installedRevision &+= 1
    }

    /// Refreshes discovery and what is installed from relays, once per account
    /// and runtime unless forced by pull to refresh. The contents on screen stay
    /// usable if it fails. A caller arriving while a sync runs waits for it and
    /// gets its outcome.
    func sync(force: Bool = false) async throws {
        guard let scope = currentScope() else { return }
        if let running = syncing, running.scope == scope {
            try await running.task.value
            if !force { return }
        }
        guard force || syncedScope != scope else { return }
        let task = Task { [refresh] in try await refresh(scope.accountRef) }
        syncing = (scope, task)
        isSyncing = true
        defer {
            if syncing?.task == task {
                syncing = nil
                isSyncing = false
            }
        }
        try await task.value
        guard currentScope() == scope else { return }
        syncedScope = scope
        await reloadInstalled()
    }

    /// Runs `operation` for the account in use, and throws away its result if the
    /// account or runtime has changed meanwhile.
    func inScope<Value>(_ operation: @MainActor (_ accountRef: String) async throws -> Value) async throws -> Value {
        guard let scope = currentScope() else { throw CancellationError() }
        let value = try await operation(scope.accountRef)
        guard currentScope() == scope else { throw CancellationError() }
        return value
    }

    /// The scope now. If it has changed, everything read under the old one goes.
    final func currentScope() -> LibraryScope? {
        let current = scopeProvider()
        if current != scope {
            scope = current
            contents = empty
            installedCoordinates = []
            hasLoadedInstalled = false
            installedRevision &+= 1
            needsReload = false
            loadingInstalled?.cancel()
            loadingInstalled = nil
            scopeDidChange()
        }
        return current
    }

    /// For what a subclass keeps besides.
    func scopeDidChange() {}
}
