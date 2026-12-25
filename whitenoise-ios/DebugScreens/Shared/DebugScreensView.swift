#if DEBUG
import SwiftUI

/// Settings → Developer Tools → Debug Screens. Its text is for the team only, so it is `verbatim`
/// and stays out of the string catalog.
struct DebugScreensView: View {
    var body: some View {
        List(DebugParts.all) { part in
            Section {
                ForEach(part.states) { state in
                    DebugStateRow(state: state)
                }
            } header: {
                Text(verbatim: part.title).wnSectionHeader()
            }
        }
        .overlay {
            if DebugParts.all.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text(verbatim: "Nothing Added Yet")
                    } icon: {
                        Image(systemName: "rectangle.stack")
                    }
                } description: {
                    Text(verbatim: "The README in the DebugScreens folder explains how to add a part.")
                }
            }
        }
        .navigationTitle(Text(verbatim: "Debug Screens"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct DebugStateRow: View {
    let state: DebugState

    var body: some View {
        NavigationLink {
            state.screen()
        } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text(verbatim: state.name)
                    Text(verbatim: state.note)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                WNCopyButton(value: state.name, accessibilityTitle: "Copy Name") { copied in
                    WNCopyIcon(copied: copied)
                        .frame(width: WNInputMetrics.accessoryTarget, height: WNInputMetrics.accessoryTarget)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .tint(.primary)
            }
        }
    }
}
#endif
