import XCTest
@testable import ResAICore
@testable import ResponseAi

@MainActor
final class ChatGPTVoiceRoutingTests: XCTestCase {
    func testLegacyPreferenceRemainsUntilExplicitChatGPTSelection() throws {
        let environment = AppEnvironment.isolated()
        defer { environment.discard() }
        let controller = makeController(environment: environment)
        XCTAssertFalse(controller.chatGPTSelected)
        XCTAssertEqual(controller.cleanupRoute, .claude)
        controller.chatGPTSelected = true
        XCTAssertEqual(controller.cleanupRoute, .chatGPT)
        XCTAssertTrue(environment.defaults.bool(forKey: "voice.chatGPTSelected"))
        controller.chatGPTSelected = false
        XCTAssertEqual(controller.cleanupRoute, .claude)
    }
    func testDisconnectedChatGPTTestNeedsNoMicOrAccessibilityAndNeverFallsBack() async throws {
        let environment = AppEnvironment.isolated()
        defer { environment.discard() }
        let controller = makeController(environment: environment)
        controller.chatGPTSelected = true
        controller.testCleanupConnection()
        for _ in 0..<200 {
            if !controller.chatGPTBusy { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(controller.chatGPTBusy)
        XCTAssertFalse(controller.isListening)
        XCTAssertEqual(controller.cleanupRoute, .chatGPT)
        XCTAssertEqual(controller.lastConnectionTestResult, ChatGPTConnectionError.disconnected.localizedDescription)
    }
    private func makeController(environment: AppEnvironment) -> VoiceInputController {
        VoiceInputController(reader: AccessibilityReader(), replacer: TextReplacer(),
            permissionManager: AccessibilityPermissionManager(
                accessibilityTrustCheck: { XCTFail("Connection tests must not check accessibility"); return false },
                accessibilityPromptRequest: { XCTFail("Connection tests must not prompt accessibility"); return false },
                inputMonitoringAccessCheck: { false }, inputMonitoringAccessRequest: { false }),
            claudeAPIKeyProvider: { "test-only-legacy-key" }, environment: environment)
    }
}
