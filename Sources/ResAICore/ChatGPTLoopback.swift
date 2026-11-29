import Foundation
import Network

/// The only inbound interface is IPv4 loopback; scheme/host/path are stable across registrations.
@MainActor
final class ChatGPTLoopback {
    private var listener: NWListener?
    private var callback: CheckedContinuation<URL, Error>?
    private var ready: CheckedContinuation<String, Error>?
    private var result: Result<URL, Error>?
    private var connections = [NWConnection]()
    private let queue = DispatchQueue(label: "ai.res.resai.siwc.loopback")
    private var expectedState: String?
    private var timer: Task<Void, Never>?

    func start() async throws -> String {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    guard let port = self.listener?.port else { self.finish(.failure(ChatGPTConnectionError.invalidAuthorization)); return }
                    self.ready?.resume(returning: "http://127.0.0.1:\(port.rawValue)/auth/callback")
                    self.ready = nil
                case .failed, .cancelled:
                    self.finish(.failure(ChatGPTConnectionError.cancelled))
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, self.result == nil, self.connections.count < 8 else { connection.cancel(); return }
                self.connections.append(connection)
                connection.start(queue: self.queue)
                self.receive(connection, buffer: Data())
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            ready = continuation
            listener.start(queue: queue)
            timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(180))
                guard !Task.isCancelled else { return }
                self?.cancel()
            }
        }
    }

    func expect(state: String) { expectedState = state }
    func wait() async throws -> URL {
        if let result { return try result.get() }
        return try await withCheckedThrowingContinuation { callback = $0 }
    }
    func cancel() { finish(.failure(ChatGPTConnectionError.cancelled)) }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, self.result == nil else { connection.cancel(); return }
                var received = buffer
                if let data { received.append(data) }
                guard received.count <= 16_384 else { self.reject(connection); return }
                if let request = String(data: received, encoding: .utf8), request.contains("\r\n\r\n") {
                    let line = request.components(separatedBy: "\r\n").first ?? ""
                    let parts = line.split(separator: " ")
                    guard parts.count == 3, parts[0] == "GET", parts[1].hasPrefix("/auth/callback?"),
                          let port = self.listener?.port,
                          let url = URL(string: "http://127.0.0.1:\(port.rawValue)\(parts[1])"),
                          let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                          items.filter({ $0.name == "state" }).count == 1,
                          items.first(where: { $0.name == "state" })?.value == self.expectedState else {
                        self.reject(connection); return
                    }
                    let body = "ChatGPT認証を受け取りました。ResponseAiの設定画面で結果を確認してください。"
                    let response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                    self.connections.removeAll { $0 === connection }
                    self.finish(.success(url))
                } else if complete || error != nil { self.reject(connection) }
                else { self.receive(connection, buffer: received) }
            }
        }
    }
    private func reject(_ connection: NWConnection) {
        connections.removeAll { $0 === connection }
        connection.send(content: Data("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
    private func finish(_ result: Result<URL, Error>) {
        guard self.result == nil else { return }
        self.result = result
        if case .failure(let error) = result { ready?.resume(throwing: error); ready = nil }
        callback?.resume(with: result); callback = nil
        timer?.cancel(); timer = nil
        listener?.cancel(); listener = nil
        for connection in connections { connection.cancel() }
        connections.removeAll()
    }
}
