import XCTest
import Foundation
import Security
@testable import ResAICore

final class ChatGPTConnectionTests: XCTestCase {
    func testCallbackBindsStatePortPathAndIssuedClient() throws {
        let attempt = try ChatGPTAuthorization(redirect: "http://127.0.0.1:1234/auth/callback", clientID: "oaiapp_original")
        let base = "http://127.0.0.1:1234/auth/callback?state=\(attempt.state)&code=test-code"
        XCTAssertEqual(try attempt.callback(URL(string: base)!).clientID, "oaiapp_original")
        for invalid in [base + "&client_id=oaiapp_other", base + "&state=duplicate", base.replacingOccurrences(of: "1234", with: "1235"), base.replacingOccurrences(of: "/auth/callback", with: "/callback"), base.replacingOccurrences(of: attempt.state, with: "forged")] {
            XCTAssertThrowsError(try attempt.callback(URL(string: invalid)!))
        }
        XCTAssertThrowsError(try attempt.callback(URL(string: base + "&error=access_denied")!))
    }
    func testInitialRegistrationRequiresIssuedIDAndReturningFlowOmitsAgentName() throws {
        let fresh = try ChatGPTAuthorization(redirect: "http://127.0.0.1:1234/auth/callback", clientID: nil)
        let base = "http://127.0.0.1:1234/auth/callback?state=\(fresh.state)&code=test-code"
        XCTAssertThrowsError(try fresh.callback(URL(string: base)!))
        XCTAssertThrowsError(try fresh.callback(URL(string: base + "&client_id=dynamic_agent_client")!))
        XCTAssertEqual(try fresh.callback(URL(string: base + "&client_id=oaiapp_new")!).clientID, "oaiapp_new")
        let items = URLComponents(url: fresh.url(hostID: "urn:uuid:test", idToken: nil), resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(items.first { $0.name == "agent_name_hint" }?.value, "ResponseAi")
        XCTAssertEqual(items.first { $0.name == "code_challenge_method" }?.value, "S256")
        XCTAssertNotEqual(items.first { $0.name == "code_challenge" }?.value, fresh.verifier)
        let returning = try ChatGPTAuthorization(redirect: fresh.redirect, clientID: "oaiapp_new")
        let returningItems = URLComponents(url: returning.url(hostID: "urn:uuid:test", idToken: "test-id", requestConsent: true), resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertNil(returningItems.first { $0.name == "agent_name_hint" })
        XCTAssertEqual(returningItems.first { $0.name == "id_token_hint" }?.value, "test-id")
        XCTAssertEqual(returningItems.first { $0.name == "prompt" }?.value, "consent")
        XCTAssertNotEqual(fresh.nonce, returning.nonce)
        XCTAssertNotEqual(fresh.state, returning.state)
    }
    func testIDTokenRequiresRealSignatureAndBoundClaims() throws {
        let fixture = try SignedTokenFixture()
        let claims = fixture.claims
        let token = try fixture.sign(claims)
        XCTAssertEqual(try ChatGPTJWT.verify(token, keys: fixture.keys, clientID: "oaiapp_test", nonce: "test-nonce").subject, "test-subject")
        for (field, value) in [("iss", "https://attacker.invalid" as Any), ("aud", "oaiapp_other"), ("exp", 1), ("nonce", "wrong"), ("sub", "")] {
            var altered = claims; altered[field] = value
            XCTAssertThrowsError(try ChatGPTJWT.verify(fixture.sign(altered), keys: fixture.keys, clientID: "oaiapp_test", nonce: "test-nonce"))
        }
        let parts = token.split(separator: ".").map(String.init)
        var forgedClaims = claims; forgedClaims["sub"] = "forged"
        let forged = parts[0] + "." + ChatGPTJWT.encodeURL(try JSONSerialization.data(withJSONObject: forgedClaims)) + "." + parts[2]
        XCTAssertThrowsError(try ChatGPTJWT.verify(forged, keys: fixture.keys, clientID: "oaiapp_test", nonce: "test-nonce"))
        let none = ChatGPTJWT.encodeURL(Data(#"{"alg":"none","kid":"test-key"}"#.utf8)) + "." + parts[1] + "."
        XCTAssertThrowsError(try ChatGPTJWT.verify(none, keys: fixture.keys, clientID: "oaiapp_test", nonce: "test-nonce"))
    }
    func testMultipleAudienceRequiresAuthorizedParty() throws {
        let fixture = try SignedTokenFixture()
        var claims = fixture.claims
        claims["aud"] = ["oaiapp_test", "other"]
        XCTAssertThrowsError(try ChatGPTJWT.verify(fixture.sign(claims), keys: fixture.keys, clientID: "oaiapp_test", nonce: "test-nonce"))
        claims["azp"] = "oaiapp_test"
        XCTAssertNoThrow(try ChatGPTJWT.verify(fixture.sign(claims), keys: fixture.keys, clientID: "oaiapp_test", nonce: "test-nonce"))
    }
    func testTokenResponseRequiresDirectScopeAndPreservesRotatingRefresh() throws {
        var response = ChatGPTTokenResponse(access_token: "test-access", token_type: "Bearer", expires_in: 300, refresh_token: "test-refresh", id_token: "test-id", scope: "openid offline_access resource.invoke")
        XCTAssertThrowsError(try response.tokens())
        response.scope = "openid offline_access resource.invoke chatgpt.tokens.use.direct"
        let first = try response.tokens()
        response.refresh_token = "rotated-test-refresh"; response.id_token = nil; response.scope = nil
        let next = try response.tokens(previous: first)
        XCTAssertEqual(next.refresh, "rotated-test-refresh")
        XCTAssertEqual(next.scopes, first.scopes)
        response.token_type = "MAC"
        XCTAssertThrowsError(try response.tokens(previous: first))
    }
    func testDiscoveryRejectsUntrustedEndpoints() {
        XCTAssertThrowsError(try ChatGPTDiscovery(issuer: "https://attacker.invalid", jwks_uri: "https://auth.openai.com/jwks", revocation_endpoint: "https://auth.openai.com/revoke").validate())
        XCTAssertThrowsError(try ChatGPTDiscovery(issuer: "https://auth.openai.com", jwks_uri: "https://attacker.invalid/jwks", revocation_endpoint: "https://auth.openai.com/revoke").validate())
        XCTAssertFalse(ChatGPTDiscovery.trusted("http://auth.openai.com/revoke"))
    }
    func testModelSelectionUsesAccountCatalogAndStableSmallModel() throws {
        let large = ChatGPTModel(slug: "gpt-6.1-sol", display_name: "Sol", visibility: "list")
        let small = ChatGPTModel(slug: "gpt-5.4-mini", display_name: "Mini", visibility: "list")
        XCTAssertEqual(try ChatGPTModelSelection.select([large, small]), small)
        XCTAssertThrowsError(try ChatGPTModelSelection.select([ChatGPTModel(slug: "gpt-5.4-mini", display_name: "Hidden", visibility: "hidden")]))
        XCTAssertThrowsError(try ChatGPTModelSelection.select([ChatGPTModel(slug: "gpt-audio", display_name: "Audio", visibility: "list")]))
    }
    func testPreviewRequestOnlySendsTextAndRespectsContext() throws {
        let builder = DictationCleanupPromptBuilder()
        let app = AppInfo(name: "Test", bundleIdentifier: nil, processIdentifier: nil)
        let noContext = DictationCleanupRequest(rawText: "テストです", appInfo: app)
        let withContext = DictationCleanupRequest(rawText: "テストです", appInfo: app, contextLines: ["文脈固有テキスト"])
        let body = ChatGPTDictationCleaner.body(model: "test-model", instructions: builder.systemInstruction(), prompt: builder.userPrompt(for: noContext))
        XCTAssertEqual(Set(body.keys), ["model", "instructions", "input", "store", "stream"])
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual(body["stream"] as? Bool, true)
        let encoded = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        XCTAssertFalse(encoded.contains("input_audio"))
        XCTAssertFalse(encoded.contains("文脈固有テキスト"))
        XCTAssertTrue(builder.userPrompt(for: withContext).contains("文脈固有テキスト"))
    }
    func testSSERequiresCompletedAndValidatesFinalOutput() throws {
        var stream = ChatGPTResponseStream()
        try feed(["type": "response.output_text.delta", "delta": "テストです。"], into: &stream)
        XCTAssertThrowsError(try stream.finish())
        try feed(completion("テストです。"), into: &stream)
        XCTAssertEqual(try stream.finish(), "テストです。")
        var mismatched = ChatGPTResponseStream()
        try feed(["type": "response.output_text.delta", "delta": "途中の文"], into: &mismatched)
        XCTAssertThrowsError(try feed(completion("違う文"), into: &mismatched))
    }
    func testSSEHandlesMultilineFramesAndInterruptedTerminalFrame() throws {
        var stream = ChatGPTResponseStream()
        let text = String(decoding: try JSONSerialization.data(withJSONObject: completion("整えました。"), options: .prettyPrinted), as: UTF8.self)
        for line in text.components(separatedBy: "\n") { try stream.consume("data: " + line) }
        XCTAssertEqual(try stream.finish(), "整えました。")
        var done = ChatGPTResponseStream()
        try done.consume("data: [DONE]")
        XCTAssertThrowsError(try done.consume(""))
    }
    func testSSESurfacesUsageFailureAfterDeltaAndRejectsIncomplete() throws {
        var stream = ChatGPTResponseStream()
        try feed(["type": "response.output_text.delta", "delta": "部分的な文"], into: &stream)
        XCTAssertThrowsError(try feed(["type": "response.failed", "response": ["error": ["code": "subscription_sharing_usage_limit_exceeded"]]], into: &stream)) {
            XCTAssertEqual($0 as? ChatGPTConnectionError, .usageLimited)
        }
        var incomplete = ChatGPTResponseStream()
        XCTAssertThrowsError(try feed(["type": "response.incomplete"], into: &incomplete))
        var refusal = ChatGPTResponseStream()
        var refused = completion("拒否")
        refused["response"] = ["id": "test-response", "status": "completed", "output": [["type": "message", "role": "assistant", "status": "completed", "content": [["type": "refusal", "refusal": "拒否"]]]]]
        XCTAssertThrowsError(try feed(refused, into: &refusal))
    }
    func testSSEByteFramingPreservesBlankLinesAndSplitJapaneseUTF8() throws {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: completion("日本語を整えます。")), as: UTF8.self)
        let wire = ": heartbeat\r\n\r\ndata: " + json + "\r\n\r\n"
        var decoder = ChatGPTSSEDecoder()
        for byte in wire.utf8 { try decoder.consume(byte) }
        XCTAssertTrue(decoder.completed)
        XCTAssertEqual(try decoder.finish(), "日本語を整えます。")
    }
    func testChatGPTRouteWinsWithoutFallbackOnMissingOrFailedConnection() async throws {
        XCTAssertEqual(DictationCleanupRoute.select(hasClaudeKey: true, chatGPTSelected: true, proxyConfigured: true, hasGeminiKey: true), .chatGPT)
        let forbidden = ForbiddenCleaner()
        let router = DictationCleanupRouter(config: VertexAIConfig(projectID: "test-only"), claudeCleaner: forbidden, chatGPTSelected: true, proxyCleaner: forbidden, geminiCleaner: forbidden)
        let request = DictationCleanupRequest(rawText: "テスト", appInfo: AppInfo(name: "Test", bundleIdentifier: nil, processIdentifier: nil))
        do { _ = try await router.cleanup(request, timeout: 1); XCTFail("Missing ChatGPT must fail") }
        catch DictationCleanupError.notConfigured { }
        let failing = DictationCleanupRouter(config: VertexAIConfig(projectID: "test-only"), claudeCleaner: forbidden, chatGPTSelected: true, chatGPTCleaner: FailingCleaner(), proxyCleaner: forbidden, geminiCleaner: forbidden)
        do { _ = try await failing.cleanup(request, timeout: 1); XCTFail("Must retain failure") }
        catch ChatGPTConnectionError.disconnected { }
    }
    private func completion(_ text: String) -> [String: Any] {
        ["type": "response.completed", "response": ["id": "test-response", "status": "completed", "output": [["type": "message", "role": "assistant", "status": "completed", "content": [["type": "output_text", "text": text]]]]]]
    }
    private func feed(_ event: [String: Any], into stream: inout ChatGPTResponseStream) throws {
        try stream.consume("data: " + String(decoding: JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        try stream.consume("")
    }
}
private struct ForbiddenCleaner: DictationCleaning {
    func cleanup(_ request: DictationCleanupRequest, timeout: TimeInterval) async throws -> String {
        XCTFail("Another provider must never be called")
        throw ChatGPTConnectionError.invalidAuthorization
    }
}
private struct FailingCleaner: DictationCleaning {
    func cleanup(_ request: DictationCleanupRequest, timeout: TimeInterval) async throws -> String { throw ChatGPTConnectionError.disconnected }
}
private struct SignedTokenFixture {
    let privateKey: SecKey
    let keys: ChatGPTJWKSet
    let claims: [String: Any] = ["iss": "https://auth.openai.com", "aud": "oaiapp_test", "sub": "test-subject", "email": "test@example.invalid", "nonce": "test-nonce", "exp": Date().addingTimeInterval(3600).timeIntervalSince1970]
    init() throws {
        // Generate a disposable test key without asking securityd/Keychain for key creation.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func openssl(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw ChatGPTConnectionError.invalidIdentity }
        }
        let pem = folder.appendingPathComponent("synthetic-test.key").path
        let privateDER = folder.appendingPathComponent("synthetic-test.der")
        try openssl(["genrsa", "-out", pem, "2048"])
        try openssl(["rsa", "-in", pem, "-outform", "DER", "-out", privateDER.path])
        privateKey = try XCTUnwrap(SecKeyCreateWithData(Data(contentsOf: privateDER) as CFData,
            [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary, nil))
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(privateKey))
        let der = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, nil)) as Data
        var cursor = 0
        func element() -> Data {
            cursor += 1
            var length = Int(der[cursor]); cursor += 1
            if length & 128 != 0 {
                let count = length & 127; length = 0
                for _ in 0..<count { length = length * 256 + Int(der[cursor]); cursor += 1 }
            }
            let body = der[cursor..<(cursor + length)]; cursor += length
            return Data(body)
        }
        _ = element() // outer SEQUENCE; then enter its content
        cursor = 1
        let firstLength = Int(der[cursor]); cursor += 1
        if firstLength & 128 != 0 { cursor += firstLength & 127 }
        var modulus = element(); if modulus.first == 0 { modulus.removeFirst() }
        let exponent = element()
        keys = ChatGPTJWKSet(keys: [.init(kty: "RSA", kid: "test-key", n: ChatGPTJWT.encodeURL(modulus), e: ChatGPTJWT.encodeURL(exponent), alg: "RS256", use: "sig")])
    }
    func sign(_ claims: [String: Any]) throws -> String {
        let header = ChatGPTJWT.encodeURL(Data(#"{"alg":"RS256","kid":"test-key"}"#.utf8))
        let message = header + "." + ChatGPTJWT.encodeURL(try JSONSerialization.data(withJSONObject: claims, options: .sortedKeys))
        let signature = try XCTUnwrap(SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, Data(message.utf8) as CFData, nil)) as Data
        return message + "." + ChatGPTJWT.encodeURL(signature)
    }
}
