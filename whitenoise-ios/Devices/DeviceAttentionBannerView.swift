import SwiftUI

/// The one device item the Chats list shows above the chats.
struct DeviceAttentionBannerView: View {
    let banner: DeviceAttentionBanner
    let onOpenDevices: () -> Void
    var onShowChatSyncInfo: () -> Void = {}

    @Environment(AppState.self) private var appState

    private var store: DeviceLinkStore { appState.deviceLinks }

    var body: some View {
        switch banner {
        case .compromiseWarning:
            card(
                systemImage: "exclamationmark.shield.fill", tint: .red,
                title: Text("Someone else may have your private key"),
                message: Text("Someone published from your profile where your devices didn’t.")
            ) {
                Button("Review", action: onOpenDevices)
            }
        case .repeatedLinkRequests:
            card(
                systemImage: "exclamationmark.shield.fill", tint: .red,
                title: Text("Repeated link requests: someone may have your key"),
                message: Text("Only approve a link request if you started it yourself.")
            ) {
                Button("Review", action: onOpenDevices)
            }
        case .linkRequest(let promptID):
            card(
                systemImage: "laptopcomputer.and.iphone", tint: .accentColor,
                title: Text("A device wants to link"),
                message: Text("Compare the emoji on both devices before linking it.")
            ) {
                Button("Review") { store.present(.approve(promptID: promptID)) }
            }
        case .otherProfileLinkRequest(let request):
            card(
                systemImage: "laptopcomputer.and.iphone", tint: .accentColor,
                title: Text(verbatim: L10n.formatted(
                    "A device wants to link %@.", appState.displayName(forAccountIdHex: request.accountIdHex)
                )),
                message: Text("Review switches to that profile to compare the emoji.")
            ) {
                Button("Review") {
                    Task { await store.reviewOtherProfileRequest(request, using: appState) }
                }
            }
        case .linkingThisDevice:
            card(
                systemImage: "hourglass", tint: .accentColor,
                title: Text("Linking this device"),
                message: Text("Continue on your other device.")
            ) {
                Button("Show") { store.present(.linkThisDevice) }
            }
        case .unrecognizedSignIns(let count):
            card(
                systemImage: "laptopcomputer.and.iphone", tint: .secondary,
                title: Text(verbatim: count == 1
                    ? L10n.string("New sign-in to review")
                    : L10n.plural("%lld new sign-ins to review", Int64(count))),
                message: Text("A device you haven’t linked signed in to your account. Check whether it’s yours.")
            ) {
                Button("Review", action: onOpenDevices)
            }
        case .syncingChats(let progress):
            card(
                systemImage: "arrow.triangle.2.circlepath", tint: .accentColor,
                title: Text(verbatim: LinkedDevicePresentation.chatProgressText(
                    done: progress.done, total: progress.total, onNewDevice: progress.onNewDevice
                )),
                message: syncingChatsMessage(progress),
                showsMoreInfo: progress.onNewDevice
            ) {
                if !progress.onNewDevice {
                    Button("Devices", action: onOpenDevices)
                }
            }
        case .postLinkChatsNotice(let closedChats):
            card(
                systemImage: "laptopcomputer.and.iphone", tint: .accentColor,
                title: Text("Missing older chats?"),
                message: postLinkNoticeMessage(closedChats: closedChats),
                showsMoreInfo: true
            ) {
                dismissPostLinkNoticeButton
            }
        }
    }

    private func postLinkNoticeMessage(closedChats: UInt32) -> Text {
        if closedChats > 0 {
            return Text(verbatim: L10n.plural(
                "%lld chats on your other device aren’t ready for linked devices yet. They’ll turn on automatically once everyone updates.",
                Int64(closedChats)
            ))
        }
        return Text("Older chats stay on your other device until everyone updates White Noise, then turn on automatically.")
    }

    private var dismissPostLinkNoticeButton: some View {
        Button {
            store.dismissPostLinkChatsNotice()
        } label: {
            Image(systemName: "xmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.top, -10)
        .padding(.trailing, -10)
        .padding(.leading, -10)
        .accessibilityLabel(Text("Dismiss"))
    }

    private func syncingChatsMessage(_ progress: ChatSyncProgressBanner) -> Text {
        if progress.onNewDevice {
            if progress.closedChats > 0 {
                return Text(verbatim: L10n.plural(
                    "%lld chats on your other device aren’t ready for linked devices yet.",
                    Int64(progress.closedChats)
                ))
            }
            return Text("Only chats with linked devices turned on appear here.")
        }
        if progress.closedChats > 0 {
            return Text(verbatim: L10n.plural(
                "%lld chats can’t add your other devices.", Int64(progress.closedChats)
            ))
        }
        return Text("Keep White Noise open while your chats sync.")
    }

    private func card(
        systemImage: String,
        tint: Color,
        title: Text,
        message: Text,
        showsMoreInfo: Bool = false,
        @ViewBuilder actions: () -> some View
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    title
                        .font(.subheadline.weight(.semibold))
                    message
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if showsMoreInfo {
                    Button("More info", action: onShowChatSyncInfo)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tint)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            actions()
                .font(.footnote.weight(.semibold))
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}
