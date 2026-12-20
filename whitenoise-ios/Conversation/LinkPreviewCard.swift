import SwiftUI

extension EnvironmentValues {
    @Entry var timelinePreviewSearch: ConversationSearchModel?
}

struct LinkPreviewCard: View {
    let key: LinkPreviewLoader.Key
    let isFromMe: Bool
    let onOpen: () -> Void

    @Environment(\.timelineRowVisibility) private var rowVisibility
    private var isTimelineRowVisible: Bool { rowVisibility?.isVisible ?? true }
    @Environment(\.timelinePreviewSearch) private var previewSearch
    @State private var metadata: LinkPreviewMetadata?
    @State private var image: UIImage?
    @State private var imageFailed = false

    init(key: LinkPreviewLoader.Key, isFromMe: Bool, onOpen: @escaping () -> Void) {
        self.key = key
        self.isFromMe = isFromMe
        self.onOpen = onOpen
        let cached = LinkPreviewLoader.cachedMetadata(for: key)
        _metadata = State(initialValue: cached)
        _image = State(initialValue: cached?.imageURL.flatMap { LinkPreviewLoader.cachedImage(for: key.image($0)) })
    }

    var body: some View {
        VStack(spacing: 0) {
            if let metadata {
                Button(action: onOpen) {
                    LinkPreviewCardContent(
                        title: metadata.title,
                        summary: metadata.summary,
                        host: LinkPreviewCardContent.host(for: key.url),
                        image: image,
                        showsImageSlot: metadata.imageURL != nil && !imageFailed,
                        isFromMe: isFromMe
                    )
                }
                .buttonStyle(.plain)
                .padding(.horizontal, MessageBubbleReplyLayout.cardOuterInset)
                .padding(.top, MessageBubbleReplyLayout.cardOuterInset)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            } else {
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .onChange(of: metadata) { _, _ in previewSearch?.refreshAfterSearchableContentChange() }
        .task(id: isTimelineRowVisible) {
            guard isTimelineRowVisible else { return }
            await load()
        }
    }

    private func load() async {
        if metadata == nil {
            guard let loaded = try? await LinkPreviewLoader.metadata(for: key) else { return }
            metadata = loaded
        }
        guard image == nil, !imageFailed, let imageURL = metadata?.imageURL else { return }
        do {
            image = try await LinkPreviewLoader.image(for: key.image(imageURL))
        } catch {
            if !(error is CancellationError), !Task.isCancelled { imageFailed = true }
        }
    }
}

#Preview {
    LinkPreviewCard(
        key: .init(accountID: "preview", url: URL(string: "https://example.com/article")!),
        isFromMe: false
    ) {}
}
