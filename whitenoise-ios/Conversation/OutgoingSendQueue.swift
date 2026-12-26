import Foundation

/// Orders local admissions so draft revisions and media submissions keep Send order.
/// MDK owns publication after acceptance; the next text send need not await relays.
///
/// Texts may overtake attachments: one slow upload would otherwise hold up the
/// conversation. So a text waits only for the texts before it, and the others
/// then see it before the photo. Attachments wait for everything before them,
/// so they keep their order and never overtake a text.
@MainActor
final class OutgoingSendQueue {
    private var texts: Task<Void, Never>?
    private var everything: Task<Void, Never>?

    /// Claims the next slot synchronously and returns the task that will run
    /// `operation` once every send it waits for has finished. The work is
    /// unstructured, so a caller that goes away mid-flight still gets its
    /// message published.
    @discardableResult
    func enqueue<Value: Sendable>(
        hasAttachments: Bool, _ operation: @escaping @MainActor () async -> Value
    ) -> Task<Value, Never> {
        let predecessor = hasAttachments ? everything : texts
        let earlier = everything
        let task = Task { @MainActor in
            // A failed predecessor releases its successor just like a
            // successful one; it only leaves a failed row behind it.
            await predecessor?.value
            return await operation()
        }
        if !hasAttachments { texts = Task { @MainActor in _ = await task.value } }
        everything = Task { @MainActor in
            await earlier?.value
            _ = await task.value
        }
        return task
    }
}
