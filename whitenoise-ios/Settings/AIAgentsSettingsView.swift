import SwiftUI
import UIKit
import MarmotKit

struct AIAgentsSettingsView: View {
    @Environment(AppState.self) private var appState
    @State private var showSetupPrompt = false

    private var npub: String? {
        guard let account = appState.activeAccount else { return nil }
        return NostrProfileReference.npub(fromAccountIdHex: account.accountIdHex)
    }

    var body: some View {
        Form {
            Section {
                Text("White Noise works with AI agents. Your agent runs on your own machine or server as a separate Marmot account; you chat with it here like any contact, end-to-end encrypted.")
                    .foregroundStyle(.secondary)
            } header: {
                Text("About AI Agents")
            }

            Section {
                Text("Copy this setup prompt and paste it into your AI agent to connect it to White Noise. The prompt includes your npub (a public key, not a secret) and tells the agent to explain how it works and get your approval before changing anything. Only connect an agent you run and trust; your private key is never included.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { showSetupPrompt.toggle() }
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(L10n.string("Agent setup prompt"))
                                    .font(.headline)
                                Text(L10n.string("Works with Codex, Claude Code, OpenCode, Cursor, Goose, Pi, Hermes, and OpenClaw"))
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: showSetupPrompt ? "chevron.up" : "chevron.down")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showSetupPrompt
                        ? L10n.string("Hide setup prompt")
                        : L10n.string("Show setup prompt"))
                    .accessibilityIdentifier("aiAgents.setupPrompt.toggle")

                    WNCopyButton(
                        value: npub.map { AIAgentConnector.setupPrompt(npub: $0) } ?? "",
                        accessibilityTitle: L10n.string("Copy setup prompt")
                    ) { copied in
                        WNCopyIcon(copied: copied)
                            .frame(width: 44, height: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.borderless)
                    .tint(.primary)
                    .accessibilityIdentifier("aiAgents.setupPrompt.copy")
                }
                .disabled(npub == nil)
                .listRowSeparator(showSetupPrompt && npub != nil ? .hidden : .visible)

                if showSetupPrompt, let npub {
                    Text(AIAgentConnector.setupPrompt(npub: npub))
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                        .accessibilityIdentifier("aiAgents.setupPrompt.text")
                }
            } header: {
                Text("Setup Prompt")
            }

            Section {
                ForEach(AIAgentConnector.allCases) { connector in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(connector.name)
                            .font(.subheadline.weight(.medium))
                        Text(connector.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Supported Agents")
            }

            Section {
                Text(L10n.formatted(
                    "After the agent shares its npub, add it as a contact from %@ and start chatting. See the agent connector docs for full details.",
                    L10n.string("New Chat")
                ))
                .font(.footnote)
                .foregroundStyle(.secondary)

                if let npub {
                    LabeledContent("npub") {
                        WNCopyButton(value: npub, accessibilityTitle: L10n.formatted("Copy %@", L10n.string("npub"))) { copied in
                            HStack(spacing: 8) {
                                Text(npub)
                                    .font(.subheadline.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                WNCopyIcon(copied: copied)
                                    .font(.footnote)
                            }
                            .foregroundStyle(.secondary)
                            .frame(minHeight: 44)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.borderless)
                    }
                    .accessibilityIdentifier("aiAgents.copyNpub")
                } else {
                    Text("No active account.")
                        .foregroundStyle(.secondary)
                }

                Link(destination: AIAgentConnector.documentationURL) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Agent connector documentation")
                            Text("Install scripts, health checks, and troubleshooting")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right.square")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(.primary)
                }
                .accessibilityIdentifier("aiAgents.documentation")
            } header: {
                Text("Manual Setup")
            }
        }
        .localizedNavigationTitle("AI Agents")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("aiAgents.screen")
    }
}
