import Foundation
import Observation

@Observable
final class ToastState {
    private(set) var activeToast: Toast?

    @ObservationIgnored private var toastDismissTask: Task<Void, Never>?
    @ObservationIgnored private var expandedToastID: UUID?
    @ObservationIgnored private var queued: [QueuedToast] = []
    @ObservationIgnored private var activeEntry: QueuedToast?
    @ObservationIgnored private var isVisible = true
    @ObservationIgnored private let sleep: @MainActor (UInt64) async throws -> Void

    init(sleep: @escaping @MainActor (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) {
        self.sleep = sleep
    }

    struct DiscardedChange: Equatable {
        let groupID: String
        let commitID: String
    }

    private struct QueuedToast {
        let toast: Toast
        let accountID: String
        /// Nil for a notice with nothing to acknowledge.
        let change: DiscardedChange?
        let onSeen: @MainActor () -> Void
    }

    @MainActor
    func present(_ toast: Toast) {
        if let activeEntry {
            queued.insert(activeEntry, at: 0)
        }
        show(toast, entry: nil)
    }

    @MainActor
    func enqueue(
        _ toast: Toast,
        accountID: String,
        groupID: String,
        commitID: String,
        onSeen: @escaping @MainActor () -> Void
    ) {
        let change = DiscardedChange(groupID: groupID, commitID: commitID)
        enqueue(QueuedToast(toast: toast, accountID: accountID, change: change, onSeen: onSeen))
    }

    /// Shows a notice with nothing to acknowledge after the ones before it.
    @MainActor
    func enqueue(_ toast: Toast, accountID: String) {
        enqueue(QueuedToast(toast: toast, accountID: accountID, change: nil, onSeen: {}))
    }

    @MainActor
    private func enqueue(_ entry: QueuedToast) {
        queued.append(entry)
        if activeToast == nil { showNext() }
    }

    @MainActor
    @discardableResult
    func discardQueued(forAccount accountID: String) -> [DiscardedChange] {
        var discarded: [DiscardedChange] = []
        if let activeEntry, activeEntry.accountID == accountID, let change = activeEntry.change {
            discarded.append(change)
        }
        discarded += queued.filter { $0.accountID == accountID }.compactMap(\.change)
        queued.removeAll { $0.accountID == accountID }
        guard activeEntry?.accountID == accountID else { return discarded }
        toastDismissTask?.cancel()
        activeEntry = nil
        expandedToastID = nil
        activeToast = nil
        showNext()
        return discarded
    }

    @MainActor
    func discardAllQueued() {
        queued.removeAll()
        guard activeEntry != nil else { return }
        toastDismissTask?.cancel()
        activeEntry = nil
        expandedToastID = nil
        activeToast = nil
    }

    @MainActor
    private func show(_ toast: Toast, entry: QueuedToast?) {
        toastDismissTask?.cancel()
        activeToast = toast
        activeEntry = entry
        expandedToastID = nil
        scheduleDismissal(for: toast)
    }

    @MainActor
    private func showNext() {
        guard !queued.isEmpty else { return }
        let next = queued.removeFirst()
        show(next.toast, entry: next)
    }

    @MainActor
    private func finishActive() {
        let onSeen = activeEntry?.onSeen
        activeEntry = nil
        expandedToastID = nil
        activeToast = nil
        onSeen?()
        if activeToast == nil { showNext() }
    }

    @MainActor
    func setExpanded(_ isExpanded: Bool, for toastID: UUID) {
        guard activeToast?.id == toastID else { return }
        expandedToastID = isExpanded ? toastID : nil
        toastDismissTask?.cancel()
        if !isExpanded, let activeToast {
            scheduleDismissal(for: activeToast)
        }
    }

    @MainActor
    func setVisible(_ isVisible: Bool) {
        guard isVisible != self.isVisible else { return }
        self.isVisible = isVisible
        toastDismissTask?.cancel()
        if isVisible, expandedToastID == nil, let activeToast {
            scheduleDismissal(for: activeToast)
        }
    }

    @MainActor
    private func scheduleDismissal(for toast: Toast) {
        guard isVisible else { return }
        let id = toast.id
        let sleep = sleep
        toastDismissTask = Task { [weak self] in
            try? await sleep(Self.sleepNanoseconds(forDuration: toast.duration))
            await MainActor.run {
                guard !Task.isCancelled,
                      let self,
                      self.activeToast?.id == id else { return }
                self.finishActive()
            }
        }
    }

    @MainActor
    func dismiss() {
        toastDismissTask?.cancel()
        finishActive()
    }

    deinit {
        toastDismissTask?.cancel()
    }

    static func sleepNanoseconds(forDuration duration: TimeInterval) -> UInt64 {
        guard !duration.isNaN, duration > 0 else { return 0 }
        guard duration.isFinite else { return UInt64.max }
        let nanoseconds = duration * 1_000_000_000
        guard nanoseconds.isFinite,
              nanoseconds < TimeInterval(UInt64.max)
        else { return UInt64.max }
        return UInt64(nanoseconds)
    }
}
