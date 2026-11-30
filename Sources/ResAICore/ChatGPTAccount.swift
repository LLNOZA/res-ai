import Foundation

public struct ChatGPTAccountSummary: Identifiable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var connected: Bool
}
public struct ChatGPTConnectionSnapshot: Equatable, Sendable {
    public var accounts: [ChatGPTAccountSummary] = []
    public var selectedID: String?
    public var connected = false
    public var accountLabel: String? { accounts.first { $0.id == selectedID }?.label }
    public init() {}
}

struct ChatGPTTokens: Codable, Sendable {
    var access: String
    var refresh: String
    var id: String
    var scopes: [String]
    var expires: Date
}
struct ChatGPTRegistration: Codable, Sendable {
    var clientID: String
    var subject: String
    var email: String?
    var tokens: ChatGPTTokens?
}
struct ChatGPTVault: Codable {
    var hostID = "urn:uuid:" + UUID().uuidString.lowercased()
    var registrations: [ChatGPTRegistration] = []
    var selectedID: String?
    // Keep an issued registration across a failed exchange, without presenting it as verified.
    var pendingClientID: String?
    var needsConsent: Bool?
}
struct ChatGPTTokenResponse: Decodable, Sendable {
    var access_token: String
    var token_type: String
    var expires_in: Double
    var refresh_token: String?
    var id_token: String?
    var scope: String?
    func tokens(previous: ChatGPTTokens? = nil, now: Date = Date()) throws -> ChatGPTTokens {
        let scopes = scope.map { $0.split(separator: " ").map(String.init) } ?? previous?.scopes ?? []
        guard Set(["openid", "offline_access", "resource.invoke", "chatgpt.tokens.use.direct"]).isSubset(of: Set(scopes)) else {
            throw ChatGPTConnectionError.missingPermission
        }
        guard token_type.lowercased() == "bearer", !access_token.isEmpty, expires_in > 0, expires_in.isFinite,
              let refresh = refresh_token ?? previous?.refresh, !refresh.isEmpty,
              let id = id_token ?? previous?.id, !id.isEmpty else { throw ChatGPTConnectionError.invalidAuthorization }
        return ChatGPTTokens(access: access_token, refresh: refresh, id: id, scopes: scopes, expires: now.addingTimeInterval(expires_in))
    }
}

/// A single actor owns token rotation. Credentials and registration/account mappings live only in Keychain.
@MainActor
public final class ChatGPTAccountStore {
    private let store: any SecretStringStoring
    let transport: ChatGPTTransport
    private var usagePaused = false
    private let storageKey = "chatgpt.siwc.v1"
    private var vault = ChatGPTVault()
    private var loaded = false
    private var epoch: UInt64 = 0
    private var loginInProgress = false
    private var disconnecting = false
    private var listener: ChatGPTLoopback?
    private var refreshTask: Task<ChatGPTTokens, Error>?

    public init(secretStore: any SecretStringStoring = KeychainStore()) {
        store = secretStore; transport = ChatGPTTransport()
    }
    init(secretStore: any SecretStringStoring, transport: ChatGPTTransport) { store = secretStore; self.transport = transport }
    private func load() throws {
        guard !loaded else { return }
        if let data = try store.string(for: storageKey)?.data(using: .utf8) {
            vault = try JSONDecoder().decode(ChatGPTVault.self, from: data)
        }
        try save() // Persist the opaque host ID before the first authorization.
        loaded = true
    }
    private func save() throws {
        try store.setString(String(decoding: JSONEncoder().encode(vault), as: UTF8.self), for: storageKey)
    }
    public func snapshot() throws -> ChatGPTConnectionSnapshot {
        try load()
        var result = ChatGPTConnectionSnapshot()
        result.accounts = vault.registrations.map {
            ChatGPTAccountSummary(id: $0.clientID, label: ($0.email ?? "ChatGPTアカウント") + " · " + String($0.clientID.suffix(8)), connected: $0.tokens != nil)
        }
        result.selectedID = vault.selectedID
        result.connected = vault.registrations.first { $0.clientID == vault.selectedID }?.tokens != nil
        return result
    }
    public func select(_ clientID: String) async throws {
        try load()
        guard !loginInProgress, !disconnecting, vault.registrations.contains(where: { $0.clientID == clientID }) else { throw ChatGPTConnectionError.invalidAuthorization }
        epoch &+= 1
        refreshTask?.cancel(); refreshTask = nil
        usagePaused = false
        vault.selectedID = clientID
        try save()
        for task in await transport.session.allTasks { task.cancel() }
    }
    public func signIn(addAccount: Bool = false, openBrowser: @Sendable (URL) async -> Bool) async throws {
        try load()
        guard !loginInProgress, !disconnecting else { throw ChatGPTConnectionError.invalidAuthorization }
        loginInProgress = true
        refreshTask?.cancel(); refreshTask = nil
        epoch &+= 1
        let currentEpoch = epoch
        let registration = addAccount ? nil : vault.registrations.first { $0.clientID == vault.selectedID }
        let loopback = ChatGPTLoopback()
        listener = loopback
        defer { loginInProgress = false; listener = nil; loopback.cancel() }
        let redirect = try await loopback.start()
        let attempt = try ChatGPTAuthorization(redirect: redirect, clientID: registration?.clientID ?? vault.pendingClientID)
        loopback.expect(state: attempt.state)
        let waiting = Task { try await loopback.wait() }
        // The callback's state guard is installed before opening the system browser.
        guard await openBrowser(attempt.url(hostID: vault.hostID, idToken: registration?.tokens?.id, requestConsent: vault.needsConsent == true)) else {
            loopback.cancel(); _ = try? await waiting.value
            throw ChatGPTConnectionError.cancelled
        }
        let callback = try await withTaskCancellationHandler {
            try await waiting.value
        } onCancel: { Task { await loopback.cancel() } }
        try checkEpoch(currentEpoch)
        let reply: (code: String, clientID: String)
        do { reply = try attempt.callback(callback) }
        catch ChatGPTConnectionError.cancelled {
            vault.needsConsent = true; try save()
            throw ChatGPTConnectionError.cancelled
        }
        if registration == nil { vault.pendingClientID = reply.clientID; try save() }
        let data = try await transport.form(["grant_type": "authorization_code", "client_id": reply.clientID,
            "code": reply.code, "code_verifier": attempt.verifier, "redirect_uri": attempt.redirect,
            "resource": "https://api.openai.com/v1"], url: URL(string: "https://auth.openai.com/api/accounts/oauth/token")!)
        try checkEpoch(currentEpoch)
        let response = try JSONDecoder().decode(ChatGPTTokenResponse.self, from: data)
        let tokens: ChatGPTTokens
        do { tokens = try response.tokens() }
        catch ChatGPTConnectionError.missingPermission { vault.needsConsent = true; try save(); throw ChatGPTConnectionError.missingPermission }
        let identity = try await transport.identity(tokens.id, clientID: reply.clientID, nonce: attempt.nonce)
        try checkEpoch(currentEpoch)
        guard registration == nil || registration?.subject == identity.subject else { throw ChatGPTConnectionError.invalidIdentity }
        let record = ChatGPTRegistration(clientID: reply.clientID, subject: identity.subject, email: identity.email, tokens: tokens)
        var next = vault
        if let index = next.registrations.firstIndex(where: { $0.clientID == reply.clientID }) {
            guard next.registrations[index].subject == identity.subject else { throw ChatGPTConnectionError.invalidIdentity }
            next.registrations[index] = record
        } else { next.registrations.append(record) }
        next.selectedID = reply.clientID; next.pendingClientID = nil; next.needsConsent = nil
        // Do not activate a connection if its atomic credential save fails.
        try store.setString(String(decoding: JSONEncoder().encode(next), as: UTF8.self), for: storageKey)
        vault = next
        epoch &+= 1
        usagePaused = false
    }
    public func cancelSignIn() async {
        guard loginInProgress else { return }
        epoch &+= 1
        refreshTask?.cancel(); refreshTask = nil
        listener?.cancel()
    }
    public func disconnect() async throws {
        try load()
        guard !disconnecting else { throw ChatGPTConnectionError.disconnected }
        disconnecting = true
        defer { disconnecting = false }
        epoch &+= 1
        listener?.cancel()
        refreshTask?.cancel(); refreshTask = nil
        for task in await transport.session.allTasks { task.cancel() }
        guard let index = vault.registrations.firstIndex(where: { $0.clientID == vault.selectedID }) else { return }
        let record = vault.registrations[index]
        guard let tokens = record.tokens else { return }
        var confirmed = false
        for retry in 0..<2 {
            do {
                let metadata = try await transport.discovery()
                _ = try await transport.form(["token": tokens.refresh, "token_type_hint": "refresh_token", "client_id": record.clientID], url: URL(string: metadata.revocation_endpoint)!)
                confirmed = true; break
            } catch {
                if Task.isCancelled { break }
                if case ChatGPTConnectionError.http(let status) = error, status < 500 { break }
                if retry == 0 { try? await Task.sleep(for: .milliseconds(500)) }
            }
        }
        // Requests remain blocked throughout revocation. Clear local tokens even if remote revocation failed.
        vault.registrations[index].tokens = nil
        try save()
        if !confirmed { throw ChatGPTConnectionError.remoteRevocationUnconfirmed }
    }
    private func checkEpoch(_ value: UInt64) throws {
        guard epoch == value else { throw ChatGPTConnectionError.cancelled }
        try Task.checkCancellation()
    }
    func lease() async throws -> (access: String, epoch: UInt64) {
        try load()
        guard !disconnecting else { throw ChatGPTConnectionError.disconnected }
        guard !usagePaused else { throw ChatGPTConnectionError.usageLimited }
        guard let record = vault.registrations.first(where: { $0.clientID == vault.selectedID }), let tokens = record.tokens else {
            throw ChatGPTConnectionError.disconnected
        }
        let currentEpoch = epoch
        if tokens.expires > Date().addingTimeInterval(60) { return (tokens.access, currentEpoch) }
        if let refreshTask {
            let updated = try await refreshTask.value
            try checkEpoch(currentEpoch)
            return (updated.access, currentEpoch)
        }
        let task = Task { try await self.refresh(record: record, tokens: tokens, expectedEpoch: currentEpoch) }
        refreshTask = task
        defer { if epoch == currentEpoch { refreshTask = nil } }
        let updated = try await task.value
        try checkEpoch(currentEpoch)
        return (updated.access, currentEpoch)
    }
    private func refresh(record: ChatGPTRegistration, tokens: ChatGPTTokens, expectedEpoch: UInt64) async throws -> ChatGPTTokens {
        do {
            let data = try await transport.form(["grant_type": "refresh_token", "client_id": record.clientID,
                "refresh_token": tokens.refresh, "resource": "https://api.openai.com/v1"], url: URL(string: "https://auth.openai.com/api/accounts/oauth/token")!)
            let response = try JSONDecoder().decode(ChatGPTTokenResponse.self, from: data)
            let updated = try response.tokens(previous: tokens)
            if let id = response.id_token {
                let identity = try await transport.identity(id, clientID: record.clientID, nonce: nil)
                guard identity.subject == record.subject else { throw ChatGPTConnectionError.invalidIdentity }
            }
            try checkEpoch(expectedEpoch)
            guard let index = vault.registrations.firstIndex(where: { $0.clientID == record.clientID }) else { throw ChatGPTConnectionError.disconnected }
            var next = vault
            next.registrations[index].tokens = updated
            do {
                try store.setString(String(decoding: JSONEncoder().encode(next), as: UTF8.self), for: storageKey)
                vault = next
            } catch {
                vault.registrations[index].tokens = nil
                try? save()
                throw error
            }
            return updated
        } catch {
            // An invalid/denied refresh grant requires reauthorization; never try another provider.
            if epoch == expectedEpoch, let index = vault.registrations.firstIndex(where: { $0.clientID == record.clientID }),
               (error as? ChatGPTConnectionError).map({ if case .http(let code) = $0 { return code == 401 }; return $0 == .missingPermission || $0 == .expiredSession }) == true {
                vault.registrations[index].tokens = nil
                try? save()
            }
            throw error
        }
    }
    func pauseUsage(epoch value: UInt64) { if epoch == value { usagePaused = true } }
    public func retryUsage() { usagePaused = false }
    func validateLease(_ value: UInt64) throws {
        try checkEpoch(value)
        guard !disconnecting, vault.registrations.first(where: { $0.clientID == vault.selectedID })?.tokens != nil else {
            throw ChatGPTConnectionError.disconnected
        }
    }
}
