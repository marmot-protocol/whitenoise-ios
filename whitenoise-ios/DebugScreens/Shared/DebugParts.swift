#if DEBUG
import SwiftUI

/// What Debug Screens lists: parts of the app, each made of states. A part lives in its own folder,
/// and `all` is the only line that knows every part.
enum DebugParts {
    static let all: [DebugPart] = []
}

struct DebugPart: Identifiable {
    let title: String
    let states: [DebugState]
    var id: String { title }
}

struct DebugState: Identifiable, Hashable {
    /// What screenshots and issues call it, such as "Sign In: wrong key", so every name is used once.
    let name: String
    /// When someone would see it.
    let note: String
    let screen: () -> AnyView
    var id: String { name }

    init<Content: View>(_ name: String, _ note: String, @ViewBuilder screen: @escaping () -> Content) {
        self.name = name
        self.note = note
        self.screen = { AnyView(screen()) }
    }

    static func == (left: Self, right: Self) -> Bool { left.name == right.name }
    func hash(into hasher: inout Hasher) { hasher.combine(name) }
}
#endif
