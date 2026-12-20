import SwiftUI
import UIKit

extension EnvironmentValues {
    /// The conversation's custom emoji image store; nil outside a conversation.
    @Entry var customEmojiStore: ConversationCustomEmojiStore? = nil
    /// Inline custom emoji for the message body being rendered.
    @Entry var customEmojiInline: CustomEmojiInlineContext = .none
}

/// The resolved shortcodes of one message body and the images loaded so far.
/// A resolvable shortcode without an image renders as its literal text.
struct CustomEmojiInlineContext: Equatable {
    var resolvable: Set<CustomEmojiShortcode> = []
    var images: [CustomEmojiShortcode: UIImage] = [:]
    var baselineOffset: CGFloat = 0

    static let none = Self()

    var isEmpty: Bool { resolvable.isEmpty }
}

/// Inline emoji metrics. The image tracks the body text size, so it scales
/// with Dynamic Type through the caller's `@ScaledMetric`.
nonisolated enum CustomEmojiInlineMetrics {
    static let bodyPointSize: CGFloat = 20
    static let bodyBaselineOffset: CGFloat = -4

    static func pixelSize(pointSize: CGFloat, scale: CGFloat) -> Int {
        max(1, Int(ceil(max(1, pointSize) * max(1, scale))))
    }
}

enum CustomEmojiTextComposer {
    /// `attributed` with each resolvable `:shortcode:` replaced by its image.
    /// The image carries the shortcode name as its accessibility label, so
    /// VoiceOver reads the name in place of the picture.
    static func text(_ attributed: AttributedString, context: CustomEmojiInlineContext) -> Text {
        guard !context.isEmpty else { return Text(attributed) }
        let segments = CustomEmojiText.segments(of: attributed, resolvable: context.resolvable)
        guard segments.count > 1 || segments.first.map(isEmoji) == true else { return Text(attributed) }
        var interpolation = LocalizedStringKey.StringInterpolation(
            literalCapacity: 0,
            interpolationCount: segments.count
        )
        for segment in segments {
            switch segment {
            case .text(let run):
                interpolation.appendInterpolation(Text(run))
            case .emoji(let shortcode, let original):
                if let image = context.images[shortcode], let cgImage = image.cgImage {
                    interpolation.appendInterpolation(
                        Text(Image(cgImage, scale: image.scale, orientation: .up,
                                   label: Text(verbatim: CustomEmojiBuiltins.spokenName(shortcode))))
                            .baselineOffset(context.baselineOffset)
                    )
                } else {
                    interpolation.appendInterpolation(Text(original))
                }
            }
        }
        return Text(LocalizedStringKey(stringInterpolation: interpolation), tableName: "CustomEmojiInlineText")
    }

    nonisolated private static func isEmoji(_ segment: CustomEmojiText.AttributedSegment) -> Bool {
        if case .emoji = segment { return true }
        return false
    }
}

/// Loads a message row's inline emoji images while the row is visible.
struct CustomEmojiInlineLoader: ViewModifier {
    @Environment(\.customEmojiStore) private var store
    @Environment(\.allowsAutomaticMediaLoads) private var allowsAutomaticMediaLoads
    @Environment(\.timelineRowVisibility) private var rowVisibility
    private var isVisible: Bool { rowVisibility?.isVisible ?? true }
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .body) private var pointSize = CustomEmojiInlineMetrics.bodyPointSize
    @ScaledMetric(relativeTo: .body) private var baselineOffset = CustomEmojiInlineMetrics.bodyBaselineOffset

    let resolution: CustomEmojiRowResolution
    /// A standalone emoji's fixed size; nil tracks the body text size.
    var fixedPointSize: CGFloat? = nil
    /// Images keyed by scope, row-scoped attachment id and pixel size. Only
    /// keys for the current scope are shown, so an account switch, runtime
    /// restart or chat change withholds old images immediately.
    @State private var images: [CustomEmojiImageKey: UIImage] = [:]

    private struct TaskID: Equatable {
        let scope: CustomEmojiScope?
        let itemIDs: [String]
        let isVisible: Bool
        let pixelSize: Int
        let policyRevision: String
    }

    func body(content: Content) -> some View {
        let scope = store?.currentScope
        let size = pixelSize
        return content
            .environment(\.customEmojiInline, context(scope: scope, pixelSize: size))
            .task(id: TaskID(
                scope: scope,
                itemIDs: resolution.inline.values.map(\.id).sorted(),
                isVisible: isVisible,
                pixelSize: size,
                policyRevision: MediaAutoDownloadStore.shared.attachmentPolicyRevision(allowingAutomaticLoads: allowsAutomaticMediaLoads)
            )) {
                images = images.filter { $0.key.scope == scope }
                guard isVisible, let store, scope != nil, !resolution.inline.isEmpty else { return }
                let revision = MediaAutoDownloadStore.shared.attachmentPolicyRevision(allowingAutomaticLoads: allowsAutomaticMediaLoads)
                let unique = Dictionary(resolution.inline.values.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for (_, item) in unique.sorted(by: { $0.key < $1.key }) {
                    guard !Task.isCancelled else { return }
                    let loaded = await store.inlineImage(for: item, pixelSize: size,
                        scale: displayScale, policyRevision: revision)
                    guard !Task.isCancelled else { return }
                    guard let loaded, loaded.key.scope == store.currentScope else { continue }
                    images[loaded.key] = loaded.image
                }
            }
    }

    private var pixelSize: Int {
        CustomEmojiInlineMetrics.pixelSize(pointSize: fixedPointSize ?? pointSize, scale: displayScale)
    }

    private func context(scope: CustomEmojiScope?, pixelSize: Int) -> CustomEmojiInlineContext {
        guard !resolution.isEmpty else { return .none }
        return CustomEmojiInlineContext(
            resolvable: resolution.shortcodes,
            images: CustomEmojiInlinePresentation.images(for: resolution, loaded: images, scope: scope, pixelSize: pixelSize) {
                CustomEmojiBuiltinImages.image(for: $0, pixelSize: pixelSize, scale: displayScale)
            },
            baselineOffset: fixedPointSize == nil ? baselineOffset : 0
        )
    }
}

/// A message that is one custom emoji: its image alone at sticker size, or
/// `fallback` (the ordinary bubble) until the image loads or if it can't.
/// Reads the images of an enclosing `CustomEmojiInlineLoader`.
struct StandaloneCustomEmoji<Fallback: View>: View {
    @Environment(\.customEmojiInline) private var customEmoji
    let shortcode: CustomEmojiShortcode
    let side: CGFloat
    /// Built-ins are pixel art, so they scale up without smoothing.
    let isPixelArt: Bool
    let fallback: Fallback

    init(shortcode: CustomEmojiShortcode, side: CGFloat, isPixelArt: Bool, @ViewBuilder fallback: () -> Fallback) {
        self.shortcode = shortcode
        self.side = side
        self.isPixelArt = isPixelArt
        self.fallback = fallback()
    }

    var body: some View {
        if let image = customEmoji.images[shortcode] {
            Image(uiImage: image)
                .resizable()
                .interpolation(isPixelArt ? .none : .high)
                .scaledToFit()
                .frame(width: side, height: side)
                .accessibilityLabel(Text(verbatim: isPixelArt ? CustomEmojiBuiltins.spokenName(shortcode) : shortcode.name))
        } else {
            fallback
        }
    }
}

/// A reaction's label. A `:shortcode:` reaction shows its image once the
/// reaction event's own attachment loads, and its sanitized text until then
/// or if it can't. VoiceOver reads the shortcode name either way.
struct CustomEmojiReactionLabel: View {
    static let defaultPointSize: CGFloat = 18

    let emoji: String
    /// The reaction event whose image to show. Nil (an optimistic reaction
    /// with no event yet) has no image of its own.
    var reactionMessageIdHex: String?
    private let pointSize: CGFloat
    private let maximumPointSize: CGFloat

    init(emoji: String, reactionMessageIdHex: String? = nil, pointSize: CGFloat = Self.defaultPointSize,
         maximumPointSize: CGFloat = .infinity) {
        self.emoji = emoji
        self.reactionMessageIdHex = reactionMessageIdHex
        self.pointSize = pointSize
        self.maximumPointSize = maximumPointSize
    }

    var body: some View {
        if let shortcode = CustomEmojiShortcode(reactionContent: emoji) {
            CustomEmojiShortcodeReactionLabel(
                emoji: emoji,
                shortcode: shortcode,
                reactionMessageIdHex: reactionMessageIdHex,
                pointSize: pointSize,
                maximumPointSize: maximumPointSize
            )
        } else {
            let sanitized = ContentSanitizer.reactionEmoji(emoji)
            Text(sanitized)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: sanitized))
        }
    }
}

private struct CustomEmojiShortcodeReactionLabel: View {
    @Environment(\.customEmojiStore) private var store
    @Environment(\.allowsAutomaticMediaLoads) private var allowsAutomaticMediaLoads
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .body) private var pointSize = CustomEmojiReactionLabel.defaultPointSize

    private let maximumPointSize: CGFloat

    let emoji: String
    let shortcode: CustomEmojiShortcode
    let reactionMessageIdHex: String?

    @State private var loaded: (id: ArtworkID, image: UIImage)?
    /// The load that found no image of the reaction's own; only then may a
    /// built-in stand in, so it never paints over an image still loading.
    @State private var noArtwork: ArtworkID?

    private struct ArtworkID: Equatable {
        let scope: CustomEmojiScope?
        let emoji: String
        let reactionMessageIdHex: String?
        let pixelSize: Int
    }

    private struct LoadID: Equatable {
        let artwork: ArtworkID
        let policyRevision: String
    }

    init(
        emoji: String,
        shortcode: CustomEmojiShortcode,
        reactionMessageIdHex: String?,
        pointSize: CGFloat,
        maximumPointSize: CGFloat
    ) {
        self.maximumPointSize = maximumPointSize
        _pointSize = ScaledMetric(wrappedValue: pointSize, relativeTo: .body)
        self.emoji = emoji
        self.shortcode = shortcode
        self.reactionMessageIdHex = reactionMessageIdHex
    }

    var body: some View {
        let scope = store?.currentScope
        let artworkSize = min(pointSize, maximumPointSize)
        let size = CustomEmojiInlineMetrics.pixelSize(pointSize: artworkSize, scale: displayScale)
        let artworkID = ArtworkID(scope: scope, emoji: emoji, reactionMessageIdHex: reactionMessageIdHex, pixelSize: size)
        let loadID = LoadID(artwork: artworkID, policyRevision: MediaAutoDownloadStore.shared.attachmentPolicyRevision(allowingAutomaticLoads: allowsAutomaticMediaLoads))
        Group {
            if let loaded, loaded.id == artworkID {
                Image(uiImage: loaded.image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: artworkSize, height: artworkSize)
            } else if scope == nil || noArtwork == artworkID,
                      let builtin = CustomEmojiBuiltinImages.image(for: shortcode, pixelSize: size, scale: displayScale) {
                Image(uiImage: builtin)
                    .resizable()
                    .scaledToFit()
                    .frame(width: artworkSize, height: artworkSize)
            } else {
                Text(ContentSanitizer.reactionEmoji(emoji))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: CustomEmojiBuiltins.spokenName(shortcode)))
        .task(id: loadID) {
            guard let store, scope != nil else { return }
            let result = await store.reactionImage(
                emoji: emoji,
                reactionMessageIdHex: reactionMessageIdHex,
                pixelSize: size,
                scale: displayScale,
                policyRevision: loadID.policyRevision
            )
            guard !Task.isCancelled, store.currentScope == scope else { return }
            switch result {
            case .image(let key, let image) where key.scope == store.currentScope:
                loaded = (artworkID, image)
                noArtwork = nil
            case .noArtwork:
                loaded = nil
                noArtwork = artworkID
            case .image:
                loaded = nil
                noArtwork = nil
            case nil:
                // A transient lookup failure says nothing new about this reaction.
                break
            }
        }
    }
}

#Preview("Inline custom emoji") {
    let party = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).image { context in
        UIColor.systemOrange.setFill()
        context.cgContext.fillEllipse(in: CGRect(x: 0, y: 0, width: 20, height: 20))
    }
    let wave = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).image { context in
        UIColor.systemTeal.setFill()
        context.cgContext.fill(CGRect(x: 2, y: 2, width: 16, height: 16))
    }
    let partyCode = CustomEmojiShortcode("party")!
    let waveCode = CustomEmojiShortcode("wave")!
    let loading = CustomEmojiShortcode("loading")!
    let context = CustomEmojiInlineContext(
        resolvable: [partyCode, waveCode, loading],
        images: [partyCode: party, waveCode: wave],
        baselineOffset: CustomEmojiInlineMetrics.bodyBaselineOffset
    )
    return VStack(alignment: .leading, spacing: 12) {
        CustomEmojiTextComposer.text(AttributedString("Hi :party: everyone :wave: and :loading: and :unknown:"), context: context)
        CustomEmojiTextComposer.text(AttributedString("مرحبا :party: بالجميع"), context: context)
            .environment(\.layoutDirection, .rightToLeft)
        CustomEmojiTextComposer.text(AttributedString("Large :party:"), context: context)
            .font(.title)
    }
    .font(.body)
    .padding()
}
