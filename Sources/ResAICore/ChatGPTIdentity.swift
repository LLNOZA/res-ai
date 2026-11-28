import Foundation
import CryptoKit
import Security

public enum ChatGPTConnectionError: Error, LocalizedError, Sendable, Equatable {
    case invalidAuthorization, invalidIdentity, missingPermission, disconnected, cancelled
    case http(Int), invalidStream, unavailableModel, remoteRevocationUnconfirmed
    case expiredSession, invalidClient, usageLimited, usageUnavailable, ineligible, unsupportedCapability
    public var errorDescription: String? {
        switch self {
        case .expiredSession: "ChatGPTのセッションが失効しました。再接続してください。"
        case .invalidClient: "ChatGPTの登録情報を確認できません。登録設定の確認が必要です。"
        case .usageLimited: "このアプリのChatGPTプラン利用が制限されています。https://chatgpt.com/settings/usage で確認し、接続テストで再試行してください。"
        case .usageUnavailable: "ChatGPTプランの利用状況を確認できません。時間を置いて再試行してください。"
        case .ineligible: "このユーザー・ワークスペース・ポリシーではChatGPTプランを利用できません。"
        case .unsupportedCapability: "このChatGPT接続で整え用の機能またはモデルが利用できません。"
        case .invalidAuthorization: "ChatGPT認証応答を検証できません。再接続してください。"
        case .invalidIdentity: "ChatGPTの本人確認を検証できません。再接続してください。"
        case .missingPermission: "ChatGPTプラン利用の許可がありません。再接続して許可してください。"
        case .disconnected: "ChatGPTに接続していません。再接続してください。"
        case .cancelled: "ChatGPT接続をキャンセルしました。"
        case .http(let status):
            if status == 403 { "ChatGPT接続が許可・ポリシー・地域条件で制限されています（HTTP 403）。接続設定を確認してください。" }
            else if status == 401 { "ChatGPTの認証またはプラン利用許可を確認できません（HTTP 401）。再接続してください。" }
            else { "ChatGPT接続エラー（HTTP \(status)）。時間を置いて再試行してください。" }
        case .invalidStream: "ChatGPTの整えが完了しませんでした。生テキストを保持します。"
        case .unavailableModel: "このChatGPTアカウントで利用できる整え用モデルがありません。"
        case .remoteRevocationUnconfirmed: "端末では切断済みです。遠隔失効は未確認のため、ChatGPT設定でもアプリを切断してください。"
        }
    }
}

extension ChatGPTConnectionError {
    static func serverError(_ value: Any?) -> ChatGPTConnectionError? {
        let code = (value as? String) ?? (value as? [String: Any])?["code"] as? String
        switch code {
        case "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused": return .expiredSession
        case "invalid_client": return .invalidClient
        case "subscription_sharing_usage_limit_exceeded": return .usageLimited
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable": return .usageUnavailable
        case "subscription_sharing_user_not_eligible": return .ineligible
        case "subscription_sharing_unsupported_capability", "subscription_sharing_route_not_supported": return .unsupportedCapability
        default: return nil
        }
    }
}

struct ChatGPTDiscovery: Decodable, Sendable {
    let issuer: String
    let jwks_uri: String
    let revocation_endpoint: String
    func validate() throws {
        guard issuer == "https://auth.openai.com", Self.trusted(jwks_uri), Self.trusted(revocation_endpoint) else {
            throw ChatGPTConnectionError.invalidIdentity
        }
    }
    static func trusted(_ value: String) -> Bool {
        guard let url = URL(string: value) else { return false }
        return url.scheme == "https" && url.host == "auth.openai.com" && url.user == nil && url.password == nil
    }
}

struct ChatGPTJWKSet: Decodable, Sendable {
    struct Key: Codable, Sendable {
        var kty: String; var kid: String; var n: String?; var e: String?; var alg: String?; var use: String?
    }
    var keys: [Key]
}

struct ChatGPTIdentity: Equatable, Sendable {
    var subject: String
    var email: String?
}

enum ChatGPTJWT {
    static func decodeURL(_ value: String) -> Data? {
        let base = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4))
    }
    static func encodeURL(_ value: Data) -> String {
        value.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw ChatGPTConnectionError.invalidAuthorization
        }
        return encodeURL(Data(bytes))
    }
    static func der(_ tag: UInt8, _ payload: Data) -> Data {
        var length = payload.count
        var lengthBytes = [UInt8]()
        repeat { lengthBytes.insert(UInt8(length & 255), at: 0); length >>= 8 } while length > 0
        let encodedLength = payload.count < 128 ? [UInt8(payload.count)] : [0x80 | UInt8(lengthBytes.count)] + lengthBytes
        return Data([tag] + encodedLength) + payload
    }
    static func integer(_ value: Data) -> Data {
        var bytes = value
        while bytes.count > 1 && bytes.first == 0 { bytes.removeFirst() }
        if let first = bytes.first, first & 0x80 != 0 { bytes.insert(0, at: 0) }
        return der(0x02, bytes)
    }
    static func verify(_ token: String, keys: ChatGPTJWKSet, clientID: String, nonce: String?, now: Date = Date()) throws -> ChatGPTIdentity {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let headerData = decodeURL(parts[0]), let payload = decodeURL(parts[1]), let signature = decodeURL(parts[2]),
              let header = try JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              header["alg"] as? String == "RS256", let kid = header["kid"] as? String,
              let jwk = keys.keys.first(where: { $0.kid == kid && $0.kty == "RSA" && ($0.alg == nil || $0.alg == "RS256") && ($0.use == nil || $0.use == "sig") }),
              let n = jwk.n.flatMap(decodeURL), n.count >= 256, let e = jwk.e.flatMap(decodeURL), !e.isEmpty,
              let key = SecKeyCreateWithData(der(0x30, integer(n) + integer(e)) as CFData,
                [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary, nil),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data((parts[0] + "." + parts[1]).utf8) as CFData, signature as CFData, nil),
              let claims = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            throw ChatGPTConnectionError.invalidIdentity
        }
        return try validateClaims(claims, clientID: clientID, nonce: nonce, now: now)
    }
    static func validateClaims(_ claims: [String: Any], clientID: String, nonce: String?, now: Date) throws -> ChatGPTIdentity {
        let audiences = (claims["aud"] as? [String]) ?? (claims["aud"] as? String).map { [$0] } ?? []
        guard claims["iss"] as? String == "https://auth.openai.com", audiences.contains(clientID),
              audiences.count <= 1 || claims["azp"] as? String == clientID,
              let expiry = claims["exp"] as? Double, expiry > now.timeIntervalSince1970,
              let subject = claims["sub"] as? String, !subject.isEmpty,
              nonce == nil || claims["nonce"] as? String == nonce,
              (claims["nbf"] as? Double ?? 0) <= now.timeIntervalSince1970 + 30 else {
            throw ChatGPTConnectionError.invalidIdentity
        }
        return ChatGPTIdentity(subject: subject, email: claims["email"] as? String)
    }
}

struct ChatGPTAuthorization: Sendable {
    let state: String
    let nonce: String
    let verifier: String
    let redirect: String
    let clientID: String?
    init(redirect: String, clientID: String?) throws {
        self.redirect = redirect; self.clientID = clientID
        state = try ChatGPTJWT.random(); nonce = try ChatGPTJWT.random(); verifier = try ChatGPTJWT.random()
    }
    func url(hostID: String, idToken: String?, requestConsent: Bool = false) -> URL {
        var items = ["response_type": "code", "client_id": clientID ?? "dynamic_agent_client",
                     "redirect_uri": redirect, "scope": "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct",
                     "resource": "https://api.openai.com/v1", "state": state, "nonce": nonce,
                     "ext_agent_host_id": hostID, "code_challenge_method": "S256",
                     "code_challenge": ChatGPTJWT.encodeURL(Data(SHA256.hash(data: Data(verifier.utf8))))]
        if requestConsent { items["prompt"] = "consent" }
        if clientID == nil { items["agent_name_hint"] = "ResponseAi" }
        if let idToken, clientID != nil { items["id_token_hint"] = idToken }
        var url = URLComponents(string: "https://auth.openai.com/api/accounts/authorize")!
        url.queryItems = items.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
        return url.url!
    }
    func callback(_ url: URL) throws -> (code: String, clientID: String) {
        guard let expected = URL(string: redirect), url.scheme == expected.scheme, url.host == expected.host,
              url.port == expected.port, url.path == expected.path, url.user == nil, url.password == nil, url.fragment == nil, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ChatGPTConnectionError.invalidAuthorization
        }
        var values = [String: String]()
        for item in components.queryItems ?? [] {
            guard values[item.name] == nil, let value = item.value else { throw ChatGPTConnectionError.invalidAuthorization }
            values[item.name] = value
        }
        guard values["state"] == state else { throw ChatGPTConnectionError.invalidAuthorization }
        guard values["error"] == nil else { throw ChatGPTConnectionError.cancelled }
        let issued = values["client_id"] ?? clientID
        guard let issued, !issued.isEmpty, issued != "dynamic_agent_client", clientID == nil || issued == clientID,
              let code = values["code"], !code.isEmpty else { throw ChatGPTConnectionError.invalidAuthorization }
        return (code, issued)
    }
}
