import Foundation

/// OAuth credentials must never follow a redirect to a different endpoint.
final class ChatGPTNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
struct ChatGPTTransport: Sendable {
    let session: URLSession
    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 45
        configuration.timeoutIntervalForResource = 60
        session = URLSession(configuration: configuration, delegate: ChatGPTNoRedirect(), delegateQueue: nil)
    }
    init(session: URLSession) { self.session = session }
    func data(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            if data.count < 2_000_000,
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = ChatGPTConnectionError.serverError(object["error"]) { throw error }
            throw ChatGPTConnectionError.http((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        guard data.count < 2_000_000 else { throw ChatGPTConnectionError.invalidAuthorization }
        return data
    }
    func form(_ values: [String: String], url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        request.httpBody = Data(values.sorted(by: { $0.key < $1.key }).map {
            $0.key.addingPercentEncoding(withAllowedCharacters: allowed)! + "=" + $0.value.addingPercentEncoding(withAllowedCharacters: allowed)!
        }.joined(separator: "&").utf8)
        return try await data(request)
    }
    func discovery() async throws -> ChatGPTDiscovery {
        let data = try await data(URLRequest(url: URL(string: "https://auth.openai.com/.well-known/openid-configuration")!))
        let metadata = try JSONDecoder().decode(ChatGPTDiscovery.self, from: data)
        try metadata.validate()
        return metadata
    }
    func identity(_ token: String, clientID: String, nonce: String?) async throws -> ChatGPTIdentity {
        let metadata = try await discovery()
        let data = try await data(URLRequest(url: URL(string: metadata.jwks_uri)!))
        return try ChatGPTJWT.verify(token, keys: JSONDecoder().decode(ChatGPTJWKSet.self, from: data), clientID: clientID, nonce: nonce)
    }
}
