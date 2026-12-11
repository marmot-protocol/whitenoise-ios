import Observation

/// Unaccepted invites whose avatars and group image the user tapped to load.
/// Held for this launch only, per account, so a relaunch or another profile's
/// copy of the invite stays on initials until tapped again.
@MainActor @Observable
final class PendingInviteAvatarReveals {
    private var revealed: Set<Key> = []

    private struct Key: Hashable {
        let account: String
        let groupIdHex: String
    }

    func isRevealed(account: String?, groupIdHex: String) -> Bool {
        guard let account else { return false }
        return revealed.contains(Key(account: account, groupIdHex: groupIdHex))
    }

    func reveal(account: String?, groupIdHex: String) {
        guard let account else { return }
        revealed.insert(Key(account: account, groupIdHex: groupIdHex))
    }

    /// Whether a chat's avatars may load: always once accepted, and in an
    /// unaccepted invite only after the user asked.
    func showsAvatars(pendingInvite: Bool, account: String?, groupIdHex: String) -> Bool {
        !pendingInvite || isRevealed(account: account, groupIdHex: groupIdHex)
    }
}
