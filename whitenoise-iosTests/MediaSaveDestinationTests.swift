import Testing
@testable import whitenoise_ios

struct MediaSaveDestinationTests {
    @Test(arguments: [
        "image/jpeg", "image/jpg", "image/png", "image/heic", "image/heif", "image/gif", "image/webp",
        "image/tiff", "image/bmp", "image/avif", "IMAGE/PNG; charset=binary",
    ])
    func viewerImagesSaveAsPhotos(mimeType: String) {
        #expect(MediaAttachmentKind.classify(mediaType: mimeType) == .image)
        #expect(MediaSaveDestination.resource(forMIMEType: mimeType) == .photo)
    }

    @Test(arguments: ["video/mp4", "video/quicktime", "video/x-m4v", "video/webm", "Video/MP4"])
    func viewerVideosSaveAsVideos(mimeType: String) {
        #expect(MediaAttachmentKind.classify(mediaType: mimeType) == .video)
        #expect(MediaSaveDestination.resource(forMIMEType: mimeType) == .video)
    }

    @Test(arguments: ["image/svg+xml", "audio/mp4", "application/pdf", "text/plain", ""])
    func nonVisualTypesHaveNoPhotosDestination(mimeType: String) {
        #expect(MediaSaveDestination.resource(forMIMEType: mimeType) == nil)
    }
}
