import XCTest
import Foundation
@testable import ResAICore

@MainActor
final class ChatGPTSessionTests: XCTestCase {
    override func tearDown() { ChatGPTSessionStub.reset(); super.tearDown() }

    func testConcurrentRefreshRotatesOnceAndPersistsAtomically() async throws {
        let (accounts, storage) = try makeAccounts(expired: true)
        async let first = accounts.lease()
        async let second = accounts.lease()
        let (a, b) = try await (first, second)
        XCTAssertEqual(a.access, "updated-test-access")
        XCTAssertEqual(a.access, b.access)
        XCTAssertEqual(ChatGPTSessionStub.tokenRequests, 1)
        let vault = try savedVault(storage)
        XCTAssertEqual(vault.registrations.first?.tokens?.refresh, "updated-test-refresh")
        XCTAssertEqual(vault.registrations.first?.tokens?.access, "updated-test-access")
    }
    func testDisconnectRetainsHostAndAccountMappingButClearsAllTokens() async throws {
        let (accounts, storage) = try makeAccounts(expired: false)
        let before = try savedVault(storage)
        let lease = try await accounts.lease()
        try await accounts.disconnect()
        let after = try savedVault(storage)
        XCTAssertEqual(after.hostID, before.hostID)
        XCTAssertEqual(after.selectedID, "oaiapp_test")
        XCTAssertEqual(after.registrations.first?.subject, "test-subject")
        XCTAssertNil(after.registrations.first?.tokens)
        XCTAssertFalse(try accounts.snapshot().connected)
        XCTAssertThrowsError(try accounts.validateLease(lease.epoch))
        XCTAssertEqual(ChatGPTSessionStub.revocationRequests, 1)
        do { _ = try await accounts.lease(); XCTFail("Disconnected account must not return credentials") }
        catch ChatGPTConnectionError.disconnected { }
    }
    func testInvalidRefreshClearsCredentialsButTransientFailureDoesNot() async throws {
        let (accounts, storage) = try makeAccounts(expired: true)
        ChatGPTSessionStub.setTokenError(status: 400, code: "invalid_grant")
        do { _ = try await accounts.lease(); XCTFail("Expected failed refresh") }
        catch ChatGPTConnectionError.expiredSession { }
        XCTAssertNil(try savedVault(storage).registrations.first?.tokens)
        ChatGPTSessionStub.reset()
        let (temporaryFailure, temporaryStorage) = try makeAccounts(expired: true)
        ChatGPTSessionStub.setTokenError(status: 503, code: "temporary")
        do { _ = try await temporaryFailure.lease(); XCTFail("Expected transient failure") }
        catch ChatGPTConnectionError.http(503) { }
        XCTAssertNotNil(try savedVault(temporaryStorage).registrations.first?.tokens)
    }
    func testUsagePauseAndSwitchInvalidateOldLease() async throws {
        let (accounts, _) = try makeAccounts(expired: false)
        let first = try await accounts.lease()
        accounts.pauseUsage(epoch: first.epoch)
        do { _ = try await accounts.lease(); XCTFail("Usage pause must prevent requests") }
        catch ChatGPTConnectionError.usageLimited { }
        accounts.retryUsage()
        let retried = try await accounts.lease()
        XCTAssertEqual(retried.access, "original-test-access")
        try await accounts.select("oaiapp_test")
        XCTAssertThrowsError(try accounts.validateLease(first.epoch))
        accounts.pauseUsage(epoch: first.epoch)
        _ = try await accounts.lease() // stale failures must not pause a new selection
    }
    func testDisconnectDuringRefreshNeverRestoresCredentials() async throws {
        let (accounts, storage) = try makeAccounts(expired: true)
        ChatGPTSessionStub.delayTokens(seconds: 0.1)
        let refreshing = Task { try await accounts.lease() }
        for _ in 0..<100 {
            if ChatGPTSessionStub.tokenRequests > 0 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(ChatGPTSessionStub.tokenRequests, 1)
        try await accounts.disconnect()
        _ = await refreshing.result
        XCTAssertNil(try savedVault(storage).registrations.first?.tokens)
        XCTAssertFalse(try accounts.snapshot().connected)
    }
    func testUnconfirmedRevocationClearsLocalTokensAndReportsIt() async throws {
        let (accounts, storage) = try makeAccounts(expired: false)
        ChatGPTSessionStub.failRevocation()
        do { try await accounts.disconnect(); XCTFail("Must report remote revocation uncertainty") }
        catch ChatGPTConnectionError.remoteRevocationUnconfirmed { }
        XCTAssertNil(try savedVault(storage).registrations.first?.tokens)
        XCTAssertEqual(ChatGPTSessionStub.revocationRequests, 2)
    }
    func testActualCleanerReadsCatalogAndCompletedSSEWithPreviewBody() async throws {
        let (accounts, _) = try makeAccounts(expired: false)
        let request = DictationCleanupRequest(rawText: "えっと、テストです。", appInfo: AppInfo(name: "Test", bundleIdentifier: nil, processIdentifier: nil))
        let result = try await ChatGPTDictationCleaner(accounts: accounts).cleanupWithModel(request, timeout: 3)
        XCTAssertEqual(result.text, "テストです。")
        XCTAssertEqual(result.model, "Test Mini")
        let body = try XCTUnwrap(ChatGPTSessionStub.inferenceBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "gpt-5.4-mini")
        XCTAssertEqual(json["stream"] as? Bool, true)
        XCTAssertEqual(json["store"] as? Bool, false)
        XCTAssertEqual(Set(json.keys), ["model", "instructions", "input", "store", "stream"])
    }
    func testFreshStoragePersistsHostOnceWithoutCreatingConnection() throws {
        let storage = InMemorySecretStore()
        let accounts = ChatGPTAccountStore(secretStore: storage)
        XCTAssertFalse(try accounts.snapshot().connected)
        let first = try savedVault(storage)
        XCTAssertTrue(first.hostID.hasPrefix("urn:uuid:"))
        let restarted = ChatGPTAccountStore(secretStore: storage)
        _ = try restarted.snapshot()
        XCTAssertEqual(try savedVault(storage).hostID, first.hostID)
    }
    private func savedVault(_ storage: InMemorySecretStore) throws -> ChatGPTVault {
        try JSONDecoder().decode(ChatGPTVault.self, from: Data(XCTUnwrap(storage.string(for: "chatgpt.siwc.v1")).utf8))
    }
    private func makeAccounts(expired: Bool) throws -> (ChatGPTAccountStore, InMemorySecretStore) {
        ChatGPTSessionStub.reset()
        var vault = ChatGPTVault()
        vault.selectedID = "oaiapp_test"
        vault.registrations = [ChatGPTRegistration(clientID: "oaiapp_test", subject: "test-subject", email: "test@example.invalid", tokens: ChatGPTTokens(access: "original-test-access", refresh: "original-test-refresh", id: "previously-verified-test-id", scopes: ["openid", "offline_access", "resource.invoke", "chatgpt.tokens.use.direct"], expires: Date().addingTimeInterval(expired ? -1 : 3600)))]
        let storage = InMemorySecretStore(["chatgpt.siwc.v1": String(decoding: try JSONEncoder().encode(vault), as: UTF8.self)])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChatGPTSessionStub.self]
        let session = URLSession(configuration: config, delegate: ChatGPTNoRedirect(), delegateQueue: nil)
        return (ChatGPTAccountStore(secretStore: storage, transport: ChatGPTTransport(session: session)), storage)
    }
}

private final class ChatGPTSessionStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var tokenCount = 0
    nonisolated(unsafe) private static var revokeCount = 0
    nonisolated(unsafe) private static var _inferenceBody: Data?
    static var inferenceBody: Data? { lock.withLock { _inferenceBody } }
    nonisolated(unsafe) private static var tokenDelay: TimeInterval = 0
    nonisolated(unsafe) private static var revokeStatus = 200
    private let stoppedLock = NSLock()
    private var stopped = false
    nonisolated(unsafe) private static var tokenError: (Int, String)?
    static var tokenRequests: Int { lock.withLock { tokenCount } }
    static var revocationRequests: Int { lock.withLock { revokeCount } }
    static func reset() { lock.withLock { tokenCount = 0; revokeCount = 0; tokenError = nil; tokenDelay = 0; revokeStatus = 200; _inferenceBody = nil } }
    static func setTokenError(status: Int, code: String) { lock.withLock { tokenError = (status, code) } }
    static func delayTokens(seconds: TimeInterval) { lock.withLock { tokenDelay = seconds } }
    static func failRevocation() { lock.withLock { revokeStatus = 503 } }
    override class func canInit(with request: URLRequest) -> Bool { ["auth.openai.com", "api.openai.com"].contains(request.url?.host ?? "") }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        var status = 200
        var body = Data()
        var contentType = "application/json"
        if url.path == "/v1/models" {
            body = Data(#"{"models":[{"slug":"gpt-6.1-sol","display_name":"Test Sol","visibility":"list"},{"slug":"gpt-5.4-mini","display_name":"Test Mini","visibility":"list"}]}"#.utf8)
        } else if url.path == "/v1/responses" {
            var requestBody = request.httpBody
            if requestBody == nil, let input = request.httpBodyStream {
                input.open()
                defer { input.close() }
                var collected = Data()
                var buffer = [UInt8](repeating: 0, count: 1024)
                while input.hasBytesAvailable {
                    let count = input.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    collected.append(contentsOf: buffer.prefix(count))
                }
                requestBody = collected
            }
            Self.lock.withLock { Self._inferenceBody = requestBody }
            contentType = "text/event-stream"
            let delta = #"{"type":"response.output_text.delta","delta":"テストです。"}"#
            let completed = #"{"type":"response.completed","response":{"id":"test-response","status":"completed","output":[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"テストです。"}]}]}}"#
            body = Data(("data: " + delta + "\r\n\r\ndata: " + completed + "\r\n\r\n").utf8)
        } else if url.path == "/.well-known/openid-configuration" {
            body = Data(#"{"issuer":"https://auth.openai.com","jwks_uri":"https://auth.openai.com/jwks","revocation_endpoint":"https://auth.openai.com/revoke"}"#.utf8)
        } else if url.path == "/revoke" {
            status = Self.lock.withLock { Self.revokeCount += 1; return Self.revokeStatus }
        } else {
            let error = Self.lock.withLock { Self.tokenCount += 1; return Self.tokenError }
            if let error {
                status = error.0
                body = Data("{\"error\":\"\(error.1)\"}".utf8)
            } else {
                body = Data(#"{"access_token":"updated-test-access","token_type":"Bearer","expires_in":3600,"refresh_token":"updated-test-refresh"}"#.utf8)
            }
        }
        let responseType = contentType
        let responseStatus = status
        let responseBody = body
        let delay = Self.lock.withLock { url.path.contains("/token") ? Self.tokenDelay : 0 }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            guard !stoppedLock.withLock({ stopped }) else { return }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: responseStatus, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": responseType])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { stoppedLock.withLock { stopped = true } }
}
