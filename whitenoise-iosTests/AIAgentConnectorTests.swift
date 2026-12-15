import Foundation
import Testing
@testable import whitenoise_ios

struct AIAgentConnectorTests {
    @Test func listsSupportedConnectorsInOrder() {
        #expect(AIAgentConnector.allCases == [.codex, .claude, .opencode, .cursor, .goose, .pi, .hermes, .openclaw])
    }

    @Test func setupPromptEmbedsOwnerNpubAndConnectorsExposeMetadata() {
        let npub = "npub1testconnector"
        let prompt = AIAgentConnector.setupPrompt(npub: npub)
        #expect(prompt.contains(npub))
        #expect(AIAgentConnector.documentationURL.scheme == "https")
        for connector in AIAgentConnector.allCases {
            #expect(!connector.name.isEmpty)
            #expect(!connector.subtitle.isEmpty)
        }
    }
}
