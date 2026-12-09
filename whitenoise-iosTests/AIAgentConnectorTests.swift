import Foundation
import Testing
@testable import whitenoise_ios

struct AIAgentConnectorTests {
    @Test func listsSupportedConnectorsInOrder() {
        #expect(AIAgentConnector.allCases == [.codex, .claude, .opencode, .cursor, .goose, .pi, .hermes, .openclaw])
    }

    @Test func unifiedSetupPromptFollowsD191AndD194Rules() {
        let npub = "npub1testconnector"
        let prompt = AIAgentConnector.setupPrompt(npub: npub)
        #expect(prompt.contains(npub))
        #expect(prompt.contains("https://raw.githubusercontent.com/marmot-protocol/marmot-agents/canary/INSTALL.md"))
        #expect(prompt.contains("change nothing on this computer until I approve your plan"))
        #expect(prompt.contains("never show or share a secret key, API key or sign-in token"))
        #expect(AIAgentConnector.documentationURL.absoluteString.contains("marmot-protocol/marmot-agents"))
        for connector in AIAgentConnector.allCases {
            #expect(connector.prompt(npub: npub) == prompt)
            #expect(!connector.name.isEmpty)
            #expect(!connector.subtitle.isEmpty)
        }
    }
}
