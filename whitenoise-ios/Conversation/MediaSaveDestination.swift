import Foundation

nonisolated enum MediaSaveDestination: Equatable, Sendable {
    case photo
    case video

    static func resource(forMIMEType mimeType: String) -> MediaSaveDestination? {
        switch MediaAttachmentKind.classify(mediaType: mimeType) {
        case .image: .photo
        case .video: .video
        case .audio, .document, .unsupported: nil
        }
    }
}

nonisolated enum MediaSaveFailure: Identifiable, Equatable {
    case photosAccessDenied
    case unsupported

    var id: Self { self }
}
