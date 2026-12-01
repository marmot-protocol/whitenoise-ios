import Foundation
import Photos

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
    case notEnoughSpace
    case unsupported

    init(photosError error: Error) {
        switch (error as? PHPhotosError)?.code {
        case .notEnoughSpace: self = .notEnoughSpace
        case .accessUserDenied, .accessRestricted: self = .photosAccessDenied
        default: self = .unsupported
        }
    }

    var id: Self { self }
}
