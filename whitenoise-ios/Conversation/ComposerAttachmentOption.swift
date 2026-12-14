import SwiftUI

/// The destinations the composer's `+` button offers.
///
/// `available(cameraAvailable:gifsAvailable:pollsAvailable:customEmojiAvailable:stickersAvailable:)` is the whole
/// decision the menu makes, so it stays assertable without a view. Declaration
/// order is the presented order.
nonisolated enum ComposerAttachmentOption: String, CaseIterable, Hashable {
    case camera
    case photosAndVideos
    case files
    case gifs
    case stickers
    case customEmoji
    case location
    case contact
    case user
    case poll

    static func available(cameraAvailable: Bool, gifsAvailable: Bool, pollsAvailable: Bool = false,
                          customEmojiAvailable: Bool = false, stickersAvailable: Bool = false) -> [Self] {
        allCases.filter { option in
            switch option {
            case .camera: cameraAvailable
            case .gifs: gifsAvailable
            case .poll: pollsAvailable
            case .customEmoji: customEmojiAvailable
            case .stickers: stickersAvailable
            default: true
            }
        }
    }

    static func dropdownItems(
        cameraAvailable: Bool,
        gifsAvailable: Bool,
        pollsAvailable: Bool = false,
        customEmojiAvailable: Bool = false,
        stickersAvailable: Bool = false
    ) -> [WNDropdownItem<Self>] {
        available(cameraAvailable: cameraAvailable, gifsAvailable: gifsAvailable, pollsAvailable: pollsAvailable,
                  customEmojiAvailable: customEmojiAvailable, stickersAvailable: stickersAvailable)
            .map(\.dropdownItem)
    }

    var dropdownItem: WNDropdownItem<Self> {
        WNDropdownItem(id: self, title: title, systemImage: systemImage)
    }

    var title: LocalizedStringKey {
        switch self {
        case .camera: "Camera"
        case .photosAndVideos: "Photos and Videos"
        case .files: "Files"
        case .gifs: "GIFs"
        case .stickers: "Stickers"
        case .customEmoji: "Custom Emoji"
        case .location: "Location"
        case .contact: "Contact"
        case .user: "User"
        case .poll: "Poll"
        }
    }

    var systemImage: String {
        switch self {
        case .camera: "camera"
        case .photosAndVideos: "photo.on.rectangle.angled"
        case .files: "folder"
        case .gifs: "rectangle.stack.badge.play"
        case .stickers: "face.dashed"
        case .customEmoji: "face.smiling"
        case .location: "location"
        case .contact: "person.crop.circle"
        case .user: "person.text.rectangle"
        case .poll: "chart.bar.xaxis"
        }
    }
}
