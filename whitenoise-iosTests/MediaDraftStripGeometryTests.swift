import SwiftUI
import Testing
import UIKit
@testable import whitenoise_ios

/// The composer strip used to size each tile from the photo's own aspect ratio,
/// so a portrait collapsed to a sliver next to a panorama. These lock the tile
/// to one footprint regardless of what the picker hands us.
@MainActor
struct MediaDraftStripGeometryTests {
    @Test func everyVisualDraftRendersTheSameTileWhateverTheSourceShape() {
        let panorama = renderedStrip([draft(dim: "4000x500", thumbnail: CGSize(width: 400, height: 50))])
        let portrait = renderedStrip([draft(dim: "400x1200", thumbnail: CGSize(width: 40, height: 120))])
        let square = renderedStrip([draft(dim: "800x800", thumbnail: CGSize(width: 80, height: 80))])

        #expect(panorama == portrait)
        #expect(portrait == square)
    }

    @Test func aDraftWithoutDimensionsOrAThumbnailStillRendersTheSameTile() {
        let known = renderedStrip([draft(dim: "1600x900", thumbnail: CGSize(width: 160, height: 90))])
        let unknown = renderedStrip([draft(dim: nil, thumbnail: nil)])

        #expect(known == unknown)
    }

    @Test func aStripOfMixedShapesGrowsByOneTileWidthPerDraft() {
        let one = renderedStrip([draft(dim: "4000x500", thumbnail: nil)])
        let three = renderedStrip([
            draft(dim: "4000x500", thumbnail: nil),
            draft(dim: "400x1200", thumbnail: nil),
            draft(dim: "800x800", thumbnail: nil),
        ])

        let perDraft = ComposerMediaDraftLayout.previewSize.width + ComposerMediaDraftLayout.itemSpacing
        #expect(three.width == one.width + (perDraft * 2))
        #expect(three.height == one.height)
    }

    @Test func theLoadingTileHoldsThePlaceOfThePhotoThatReplacesIt() {
        let photo = draft(dim: "800x800", thumbnail: nil)
        #expect(renderedStrip([], showsLoadingTile: true) == renderedStrip([photo]))
        #expect(renderedStrip([photo], showsLoadingTile: true) == renderedStrip([photo, photo]))
    }

    /// With more photos than fit, the end of the strip is off screen.
    @Test func theLoadingTileIsScrolledIntoView() async throws {
        let photos = (0..<6).map { _ in draft(dim: "800x800", thumbnail: nil) }
        let host = UIHostingController(rootView: strip(photos))
        let frame = CGRect(x: 0, y: 0, width: 390, height: 200)
        try await withHostedWindow(host, frame: frame) { window in
            let scrollView = try #require(descendants(window).compactMap { $0 as? UIScrollView }.first)
            #expect(scrollView.contentSize.width > scrollView.bounds.width)

            host.rootView = strip(photos, showsLoadingTile: true)
            try await eventually {
                window.layoutIfNeeded()
                return scrollView.bounds.maxX >= scrollView.contentSize.width - ComposerMediaDraftLayout.shelfPadding
            }
        }
    }

    private func descendants(_ view: UIView) -> [UIView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private func draft(dim: String?, thumbnail: CGSize?) -> MediaDraftAttachment {
        MediaDraftAttachment(
            fileName: "photo.jpg",
            mediaType: "image/jpeg",
            data: Data([0xFF, 0xD8]),
            dim: dim,
            thumbnail: thumbnail.map { size in
                UIGraphicsImageRenderer(size: size).image { context in
                    UIColor.systemTeal.setFill()
                    context.fill(CGRect(origin: .zero, size: size))
                }
            }
        )
    }

    private func strip(_ attachments: [MediaDraftAttachment], showsLoadingTile: Bool = false) -> MediaDraftStrip {
        MediaDraftStrip(
            attachments: attachments,
            showsLoadingTile: showsLoadingTile,
            onRemove: { _ in },
            onPreviewVisual: { _ in }
        )
    }

    private func renderedStrip(_ attachments: [MediaDraftAttachment], showsLoadingTile: Bool = false) -> CGSize {
        let renderer = ImageRenderer(content: strip(attachments, showsLoadingTile: showsLoadingTile))
        renderer.scale = 1
        return renderer.uiImage?.size ?? .zero
    }
}
