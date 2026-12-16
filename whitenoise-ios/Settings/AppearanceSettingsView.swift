import SwiftUI

struct AppearanceSettingsView: View {
    @Environment(AppAppearanceStore.self) private var appearance
    @State private var languageRawValue = AppLanguage.currentRawValue
    @State private var linkPreviewSettings = LinkPreviewSettingsStore.shared
    @State private var isPickingDoubleTapReaction = false

    var body: some View {
        Form {
            Section {
                Picker("Theme", selection: themeSelection) {
                    ForEach(AppearanceTheme.allCases) { theme in
                        Text(theme.displayName)
                            .tag(theme)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("Theme")
            } footer: {
                Text("Match your device’s appearance or choose light or dark.")
            }

            Section {
                Picker("Density", selection: densitySelection) {
                    ForEach(AppDensity.allCases) { density in
                        Text(density.displayName)
                            .tag(density)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("Density")
            } footer: {
                Text("Choose how closely chats and messages are spaced. Text size follows your device’s settings.")
            }

            Section {
                Picker("Language", selection: languageSelection) {
                    ForEach(AppLanguage.pickerChoices) { language in
                        if language == .system {
                            Text("System")
                                .tag(language.rawValue)
                        } else {
                            Text(language.displayName)
                                .tag(language.rawValue)
                        }
                    }
                }
                .pickerStyle(.navigationLink)
            } footer: {
                Text("Match your device’s language or choose another.")
            }

            Section {
                Button {
                    isPickingDoubleTapReaction = true
                } label: {
                    LabeledContent {
                        HStack(spacing: 8) {
                            Text(appearance.doubleTapReaction)
                                .font(.title2)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                    } label: {
                        Text("Double-Tap Reaction")
                            .foregroundStyle(.primary)
                    }
                }
                .accessibilityLabel(L10n.string("Double-Tap Reaction"))
                .accessibilityValue(appearance.doubleTapReaction)
                .accessibilityHint(L10n.string("Choose the emoji sent when you double-tap a message."))
                .accessibilityIdentifier("appearance.doubleTapReaction")
            } footer: {
                Text("Double-tap a message to react with this emoji.")
            }

            Section {
                WNToggle(
                    "Show Link Previews",
                    isOn: Binding(
                        get: { linkPreviewSettings.showsPreviews },
                        set: { linkPreviewSettings.setShowsPreviews($0) }
                    )
                )
                .disabled(linkPreviewSettings.isRestrictedByLockdownMode)
            } footer: {
                if linkPreviewSettings.isRestrictedByLockdownMode {
                    Text("Link previews are off while Lockdown Mode is on.")
                } else {
                    Text("Show link titles and images in chats. Loading previews shares your IP address with the linked website and image host.")
                }
            }

            if #available(iOS 26.0, *) {
                DictationSettingsSection()
            }
        }
        .localizedNavigationTitle("Appearance")
        .productScreen(.settings, section: .appearance)
        .onAppear {
            languageRawValue = AppLanguage.currentRawValue
        }
        .onReceive(NotificationCenter.default.publisher(for: AppLanguage.didChangeNotification)) { notification in
            languageRawValue = notification.userInfo?[AppLanguage.didChangeLanguageUserInfoKey] as? String
                ?? AppLanguage.currentRawValue
        }
        .sheet(isPresented: $isPickingDoubleTapReaction) {
            EmojiPickerSheet { emoji in
                appearance.setDoubleTapReaction(emoji)
            }
            .appAppearance()
        }
    }

    private var themeSelection: Binding<AppearanceTheme> {
        Binding {
            appearance.theme
        } set: { theme in
            appearance.setTheme(theme)
        }
    }

    private var densitySelection: Binding<AppDensity> {
        Binding {
            appearance.density
        } set: { density in
            appearance.setDensity(density)
        }
    }

    private var languageSelection: Binding<String> {
        Binding {
            languageRawValue
        } set: { newValue in
            AppLanguage.setCurrentRawValue(newValue)
            languageRawValue = AppLanguage.currentRawValue
        }
    }
}
