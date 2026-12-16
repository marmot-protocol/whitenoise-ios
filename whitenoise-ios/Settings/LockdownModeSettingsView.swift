import SwiftUI

nonisolated enum MediaAutoLoadPresentation {
    static func scopeTitle(_ scope: MediaAutoLoadScope) -> String {
        switch scope {
        case .off: L10n.string("Off")
        case .contacts: L10n.string("Contacts")
        case .acceptedChats: L10n.string("Accepted Chats")
        }
    }

    static func scopeSubtitle(_ scope: MediaAutoLoadScope) -> String {
        switch scope {
        case .off:
            L10n.string("Tap to load manually")
        case .contacts:
            L10n.string("People you follow and accepted 1-on-1 chats")
        case .acceptedChats:
            L10n.string("Contacts, plus all accepted chats and groups")
        }
    }
}

/// Unified, always-editable media & external-content loading controls.
/// Defaults to Accepted Chats normally, and Off while iOS Lockdown Mode is active;
/// explicit user choices always persist and take effect immediately.
struct MediaContentLoadingSection: View {
    let lockdownMode: LockdownModeStore
    let linkPreviewSettings: LinkPreviewSettingsStore
    let remoteGIFStore: RemoteGIFLoadingStore

    private var hasAnyCustomScope: Bool {
        lockdownMode.hasCustomAvatarScope
            || lockdownMode.hasCustomAttachmentScope
            || linkPreviewSettings.hasCustomScope
            || remoteGIFStore.hasCustomScope
    }

    var body: some View {
        Section {
            if lockdownMode.isEnabled {
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(lockdownMode.systemIsEnabled
                             ? L10n.string("Lockdown Mode Is On")
                             : L10n.string("Lockdown Mode Is Simulated"))
                            .font(.headline)
                        Text("Defaults are set to Off while Lockdown Mode is on. Any setting you change below applies right away.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } icon: {
                    Image(systemName: "lock.shield")
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            NavigationLink {
                MediaAutoLoadScopePickerView(
                    title: L10n.string("Chat Avatars"),
                    footer: L10n.string("Choose whose profile photos download automatically and when profile and group pictures appear without a tap. Blocked profiles and unaccepted invitations stay hidden."),
                    selection: lockdownMode.avatarScope,
                    onSelect: { lockdownMode.setAvatarScope($0) }
                )
            } label: {
                LabeledContent(
                    "Chat Avatars",
                    value: MediaAutoLoadPresentation.scopeTitle(lockdownMode.avatarScope)
                )
            }
            .accessibilityIdentifier("privacy.avatarAutoLoadScope")

            NavigationLink {
                MediaAutoLoadScopePickerView(
                    title: L10n.string("Chat Attachments"),
                    footer: L10n.string("Choose whose photos, audio, videos, and files follow your Auto-Download settings in Data & Storage. Media from others can always be downloaded by tapping it."),
                    selection: lockdownMode.attachmentScope,
                    onSelect: { lockdownMode.setAttachmentScope($0) }
                )
            } label: {
                LabeledContent(
                    "Chat Attachments",
                    value: MediaAutoLoadPresentation.scopeTitle(lockdownMode.attachmentScope)
                )
            }
            .accessibilityIdentifier("privacy.attachmentAutoLoadScope")

            NavigationLink {
                MediaAutoLoadScopePickerView(
                    title: L10n.string("Link Previews"),
                    footer: L10n.string("Choose whose link previews load automatically in chats. Loading previews shares your IP address with the linked website and image host."),
                    selection: linkPreviewSettings.scope,
                    onSelect: { linkPreviewSettings.setScope($0) }
                )
            } label: {
                LabeledContent(
                    "Link Previews",
                    value: MediaAutoLoadPresentation.scopeTitle(linkPreviewSettings.scope)
                )
            }
            .accessibilityIdentifier("privacy.linkPreviewScope")

            NavigationLink {
                MediaAutoLoadScopePickerView(
                    title: L10n.string("Remote GIFs"),
                    footer: L10n.string("Choose whose remote GIFs load automatically in chats. Loading GIFs shares your IP address and the requested GIF with GIPHY. When off, tap a GIF to load it."),
                    selection: remoteGIFStore.scope,
                    onSelect: { remoteGIFStore.setScope($0) }
                )
            } label: {
                LabeledContent(
                    "Remote GIFs",
                    value: MediaAutoLoadPresentation.scopeTitle(remoteGIFStore.scope)
                )
            }
            .accessibilityIdentifier("privacy.remoteGIFScope")

            if hasAnyCustomScope {
                Button {
                    lockdownMode.resetMediaScopes()
                    linkPreviewSettings.resetToDefault()
                    remoteGIFStore.resetToDefault()
                } label: {
                    Text(lockdownMode.isEnabled
                         ? L10n.string("Reset to Lockdown Mode Defaults")
                         : L10n.string("Reset to Defaults"))
                }
                .accessibilityIdentifier("privacy.resetMediaDefaults")
            }
        } header: {
            Text("Media & External Content")
        } footer: {
            Text("Contacts include people you follow and accepted 1-on-1 chats. Pending invitations always wait for a tap. Loading link previews or remote GIFs shares your IP address with the linked website or GIPHY.")
        }
    }
}

struct MediaAutoLoadScopePickerView: View {
    let title: String
    let footer: String
    let selection: MediaAutoLoadScope
    let onSelect: (MediaAutoLoadScope) -> Void

    var body: some View {
        List {
            Section {
                ForEach(MediaAutoLoadScope.allCases, id: \.self) { scope in
                    Button {
                        onSelect(scope)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(MediaAutoLoadPresentation.scopeTitle(scope))
                                    .foregroundStyle(.primary)
                                Text(MediaAutoLoadPresentation.scopeSubtitle(scope))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if selection == scope {
                                Image(systemName: "checkmark")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection == scope ? .isSelected : [])
                }
            } footer: {
                Text(footer)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
