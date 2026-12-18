import SwiftUI

/// Data-and-storage preferences: outbound media quality and the per-type ×
/// per-network auto-download matrix. Semantics are shared with the Android
/// client so the same choices mean the same behavior on both platforms.
struct DataAndStorageView: View {
    @State private var quality = MediaQualityStore.quality()
    @State private var store = MediaAutoDownloadStore.shared
    @State private var lockdownMode = LockdownModeStore.shared
    @AccessibilityFocusState(for: .voiceOver) private var focusedAutoDownload: AutoDownloadFocus?

    private enum AutoDownloadFocus: Hashable {
        case media(MediaAutoDownloadType)
        case reset
    }

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    MediaAutoLoadScopePickerView(
                        title: L10n.string("Chat Attachments"),
                        footer: L10n.string("Choose whose photos, audio, videos, and files download automatically using the rules below. Media from others can always be downloaded by tapping it."),
                        selection: lockdownMode.attachmentScope,
                        onSelect: { lockdownMode.setAttachmentScope($0) }
                    )
                } label: {
                    LabeledContent(
                        "Chat Attachments",
                        value: MediaAutoLoadPresentation.scopeTitle(lockdownMode.attachmentScope)
                    )
                }

                ForEach(MediaAutoDownloadType.allCases, id: \.self) { type in
                    NavigationLink {
                        AutoDownloadLevelView(type: type, title: typeTitle(type), store: store)
                    } label: {
                        HStack {
                            Text(typeTitle(type))
                            Spacer()
                            Text(store.isRestrictedByLockdownMode
                                 ? L10n.string("Off")
                                 : Self.levelTitle(store.matrix.level(for: type)))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(store.isRestrictedByLockdownMode)
                    .accessibilityFocused($focusedAutoDownload, equals: .media(type))
                }
                if !store.isRestrictedByLockdownMode, store.matrix != .defaultMatrix {
                    Button {
                        if focusedAutoDownload == .reset {
                            focusedAutoDownload = .media(.image)
                        }
                        store.resetToDefaults()
                    } label: {
                        Text("Reset Auto-Download Settings")
                    }
                    .accessibilityFocused($focusedAutoDownload, equals: .reset)
                }
            } header: {
                Text("Auto-Download")
            } footer: {
                Text(autoDownloadFooterText)
            }

            Section {
                NavigationLink {
                    SentMediaQualityView(quality: $quality)
                } label: {
                    LabeledContent("Sent Media Quality", value: Self.qualityTitle(quality))
                }
            } header: {
                Text("Sent Media")
            } footer: {
                Text("Set the quality of photos and voice notes you send.")
            }

            Section {
                NavigationLink {
                    ManageStorageView()
                } label: {
                    Label("Manage Storage", systemImage: "internaldrive")
                }
                .accessibilityIdentifier("settings.manageStorage")
            } header: {
                Text("Storage")
            } footer: {
                Text("View storage used by this profile, change how long media is kept, or clear cached pictures.")
            }
        }
        .productScreen(.settings, section: .storage)
        .localizedNavigationTitle("Data & Storage")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var autoDownloadFooterText: String {
        switch lockdownMode.attachmentScope {
        case .off:
            if lockdownMode.isEnabled {
                return L10n.string("Automatic downloads default to Off while Lockdown Mode is on. Choose Contacts or Accepted Chats above, or tap media in a chat to download it.")
            }
            return L10n.string("Automatic downloads are turned off. Choose Contacts or Accepted Chats above, or tap media in a chat to download it.")
        case .contacts:
            return L10n.string("Applies to people you follow and accepted 1-on-1 chats. Media from others can be downloaded by tapping it.")
        case .acceptedChats:
            return L10n.string("Media that doesn’t download automatically can be downloaded by tapping it.")
        }
    }

    /// Shares choice labels with the picker; Wi-Fi Only also excludes metered connections.
    static func levelTitle(_ level: MediaAutoDownloadLevel) -> String {
        switch level {
        case .never: return L10n.string("Never")
        case .wifiOnly: return L10n.string("Wi-Fi Only")
        case .wifiAndCellular: return L10n.string("Wi-Fi and Cellular")
        }
    }

    /// Keeps the summary and picker labels aligned after the store normalizes legacy values.
    fileprivate static func qualityTitle(_ level: MediaQuality) -> String {
        switch level {
        case .standard: return L10n.string("Standard")
        case .high: return L10n.string("High")
        }
    }

    private func typeTitle(_ type: MediaAutoDownloadType) -> String {
        switch type {
        case .image: return L10n.string("Photos")
        case .audio: return L10n.string("Audio")
        case .video: return L10n.string("Videos")
        case .document: return L10n.string("Files")
        }
    }
}

private struct SentMediaQualityView: View {
    @Binding var quality: MediaQuality

    var body: some View {
        List {
            Section {
                qualityRow(.standard, subtitle: L10n.string("Smaller files, less data"))
                qualityRow(.high, subtitle: L10n.string("Higher quality, larger files"))
            } header: {
                Text("Photos and Voice Notes")
            } footer: {
                Text("Identifying photo metadata, including location, is removed at both quality levels. Videos are sent unchanged.")
            }
        }
        .localizedNavigationTitle("Sent Media Quality")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Saves immediately and keeps the picker open so the selected choice confirms the change.
    private func qualityRow(_ level: MediaQuality, subtitle: String) -> some View {
        Button {
            quality = level
            MediaQualityStore.setQuality(level)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(DataAndStorageView.qualityTitle(level))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if quality == level {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(quality == level ? .isSelected : [])
    }
}

/// Radio-style level picker for one media type: Never / Wi-Fi Only /
/// Wi-Fi and Cellular, checkmark on the current choice.
private struct AutoDownloadLevelView: View {
    let type: MediaAutoDownloadType
    let title: String
    let store: MediaAutoDownloadStore

    var body: some View {
        List {
            Section {
                ForEach(MediaAutoDownloadLevel.allCases, id: \.self) { level in
                    Button {
                        store.setLevel(level, for: type)
                    } label: {
                        HStack {
                            Text(DataAndStorageView.levelTitle(level))
                                .foregroundStyle(.primary)
                            Spacer()
                            if store.matrix.level(for: type) == level {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text(helperText)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var helperText: String {
        switch type {
        case .image:
            L10n.string("Choose when photos download automatically. Wi-Fi Only excludes personal hotspots and connections using Low Data Mode.")
        case .audio:
            L10n.string("Choose when audio, including voice notes, downloads automatically. Wi-Fi Only excludes personal hotspots and connections using Low Data Mode.")
        case .video:
            L10n.string("Choose when videos download automatically. Wi-Fi Only excludes personal hotspots and connections using Low Data Mode.")
        case .document:
            L10n.string("Choose when files download automatically. Wi-Fi Only excludes personal hotspots and connections using Low Data Mode.")
        }
    }
}
