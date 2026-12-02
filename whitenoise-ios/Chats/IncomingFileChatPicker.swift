import MarmotKit
import SwiftUI

struct IncomingFileChatPicker: View {
    struct Destinations {
        let accountRef: String
        let items: [ChatsListViewModel.Item]
    }

    let readiness: String
    let loadDestinations: () async throws -> Destinations?
    let onSelect: (_ accountRef: String, _ groupIdHex: String) -> Void
    let onCancel: () -> Void

    @State private var accountRef = ""
    @State private var items: [ChatsListViewModel.Item] = []
    @State private var isLoading = true
    @State private var loadFailed = false

    static func destinations(from items: [ChatsListViewModel.Item]) -> [ChatsListViewModel.Item] {
        items.filter {
            !$0.belongsToLeft && $0.isActiveMember && !$0.row.pendingConfirmation
                && !$0.isDisbanding && !$0.isDisbanded
        }
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(L10n.string("Send To"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L10n.string("Cancel"), action: onCancel)
                    }
                }
        }
        .task(id: readiness) { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if loadFailed {
            ContentUnavailableView {
                Label(L10n.string("Couldn't load chats"), systemImage: "exclamationmark.triangle")
            } actions: {
                Button(L10n.string("Retry")) {
                    Task { await load() }
                }
            }
        } else if items.isEmpty {
            ContentUnavailableView(L10n.string("No chats yet"), systemImage: "bubble.left.and.bubble.right")
        } else {
            List(items) { item in
                Button {
                    onSelect(accountRef, item.id)
                } label: {
                    ChatRow(item: item)
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
        }
    }

    private func load() async {
        isLoading = true
        loadFailed = false
        do {
            guard let destinations = try await loadDestinations() else { return }
            accountRef = destinations.accountRef
            items = destinations.items
        } catch {
            if Task.isCancelled { return }
            loadFailed = true
        }
        isLoading = false
    }
}
