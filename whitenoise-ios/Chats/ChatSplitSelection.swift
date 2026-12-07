import SwiftUI

/// Colors for sidebar rows (chat list and Settings). The selection grey uses the
/// same tone as the received bubble, under its own name so the two can change independently.
enum SidebarPalette {
    static let selectionBackground = Color(uiColor: .systemGray5)
    static let label = Color(uiColor: .label)
}

/// Chat list layout: a sidebar with the selected conversation beside it at
/// regular width, the single-stack layout otherwise.
enum ChatSplitLayout: Equatable {
    case stack
    case split
}

/// Pure decisions behind the chat list's selection. The selection itself is the
/// list's navigation path, read by both layouts, so these rules run on it.
enum ChatSplitSelection {
    /// Widest line for the composer and Settings in the regular-width detail column.
    /// Phones are narrower than this, so they are unaffected.
    static let readableContentWidth: CGFloat = 680

    static func layout(for sizeClass: UserInterfaceSizeClass?) -> ChatSplitLayout {
        sizeClass == .regular ? .split : .stack
    }

    /// A selection belongs to one account; a switch (or first activation) drops it.
    static func pathAfterAccountChange<T>(_ path: [T], from oldAccount: String?, to newAccount: String?) -> [T] {
        oldAccount == newAccount ? path : []
    }

    /// Removes a chat that was left or deleted, so the detail column does not show it.
    static func pathRemoving<T>(
        _ path: [T], groupIdHex: String, groupId: (T) -> String
    ) -> [T] {
        path.filter { groupId($0) != groupIdHex }
    }

    /// The stored chat to restore into the split detail, only for the account it was stored under.
    static func restoredGroupId(stored: String?, storedAccount: String?, activeAccount: String?) -> String? {
        guard let stored, !stored.isEmpty, storedAccount == activeAccount, activeAccount != nil else { return nil }
        return stored
    }

    /// Only local files can be attached. A link dragged from another app arrives as a URL too.
    static func droppedFileURLs(_ urls: [URL]) -> [URL] {
        urls.filter(\.isFileURL)
    }

    /// The neighbouring chat for Option-Up/Down. From no selection, Down picks the first and Up the last.
    static func adjacentGroupId(to current: String?, in ids: [String], offset: Int) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let current, let index = ids.firstIndex(of: current) else {
            return offset > 0 ? ids.first : ids.last
        }
        let target = index + offset
        return ids.indices.contains(target) ? ids[target] : nil
    }
}

extension EnvironmentValues {
    /// Set by the regular-width detail column. Lets a chat's back button clear the
    /// selection instead of calling `dismiss`, which has no stack to pop there.
    @Entry var chatDetailClose: (() -> Void)? = nil
}
