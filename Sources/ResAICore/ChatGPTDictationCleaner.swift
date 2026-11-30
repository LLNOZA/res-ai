import Foundation

public struct ChatGPTModel: Decodable, Equatable, Sendable {
    public var slug: String
    public var display_name: String
    public var visibility: String
}
public enum ChatGPTModelSelection {
    /// Prefer stable small text models. If none is available, use the server's first visible text GPT model.
    public static func select(_ models: [ChatGPTModel]) throws -> ChatGPTModel {
        let visible = models.filter {
            $0.visibility == "list" && $0.slug.hasPrefix("gpt-") &&
            !["audio", "realtime", "image", "search", "latest"].contains(where: $0.slug.contains)
        }
        for slug in ["gpt-5.4-mini", "gpt-5-mini", "gpt-4.1-mini", "gpt-6.1-luna", "gpt-6.1-sol", "gpt-5.4", "gpt-5.2", "gpt-5", "gpt-4.1"] {
            if let model = visible.first(where: { $0.slug == slug }) { return model }
        }
        guard let model = visible.first else { throw ChatGPTConnectionError.unavailableModel }
        return model
    }
}

/// Parses full SSE frames (including multiline data). Partial text is never a successful result.
struct ChatGPTResponseStream {
    private var dataLines = [String]()
    private var frameSize = 0
    private var output = ""
    private(set) var completedText: String?
    private var responseID: String?
    mutating func consume(_ line: String) throws {
        guard completedText == nil else { throw ChatGPTConnectionError.invalidStream }
        if line.isEmpty {
            if !dataLines.isEmpty { try event(dataLines.joined(separator: "\n")) }
            dataLines.removeAll(); frameSize = 0
        } else if line.hasPrefix("data:") {
            var value = String(line.dropFirst(5))
            if value.first == " " { value.removeFirst() }
            frameSize += value.utf8.count
            guard frameSize < 1_000_000 else { throw ChatGPTConnectionError.invalidStream }
            dataLines.append(value)
        }
    }
    mutating func finish() throws -> String {
        if !dataLines.isEmpty { try event(dataLines.joined(separator: "\n")); dataLines.removeAll() }
        guard let completedText, !completedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ChatGPTConnectionError.invalidStream
        }
        return completedText
    }
    private mutating func event(_ data: String) throws {
        guard data != "[DONE]", let object = try JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any],
              let type = object["type"] as? String else { throw ChatGPTConnectionError.invalidStream }
        if type == "error" || type == "response.failed" || type == "response.incomplete" || type.contains("refusal") {
            let response = object["response"] as? [String: Any]
            if let error = ChatGPTConnectionError.serverError(response?["error"] ?? object["error"] ?? object) { throw error }
            throw ChatGPTConnectionError.invalidStream
        }
        if type == "response.created", let response = object["response"] as? [String: Any], let id = response["id"] as? String {
            guard responseID == nil else { throw ChatGPTConnectionError.invalidStream }
            responseID = id
        }
        if type == "response.output_text.delta" {
            guard let delta = object["delta"] as? String, output.utf8.count + delta.utf8.count < 1_000_000 else { throw ChatGPTConnectionError.invalidStream }
            output += delta
        }
        if type == "response.completed" {
            guard let response = object["response"] as? [String: Any], response["status"] as? String == "completed",
                  let id = response["id"] as? String, !id.isEmpty, responseID == nil || responseID == id,
                  response["error"] == nil || response["error"] is NSNull,
                  let items = response["output"] as? [[String: Any]] else { throw ChatGPTConnectionError.invalidStream }
            var final = ""
            for item in items {
                if item["type"] as? String == "reasoning" { continue }
                guard item["type"] as? String == "message", item["role"] as? String == "assistant",
                      item["status"] as? String == "completed", let content = item["content"] as? [[String: Any]] else {
                    throw ChatGPTConnectionError.invalidStream
                }
                for part in content {
                    guard part["type"] as? String == "output_text", let text = part["text"] as? String else {
                        throw ChatGPTConnectionError.invalidStream
                    }
                    final += text
                }
            }
            guard !final.isEmpty, output.isEmpty || output == final else { throw ChatGPTConnectionError.invalidStream }
            completedText = final
        }
    }
}

/// Byte framing preserves SSE's blank separator lines and UTF-8 split across network packets.
struct ChatGPTSSEDecoder {
    private var stream = ChatGPTResponseStream()
    private var line = Data()
    private var total = 0
    var completed: Bool { stream.completedText != nil }
    mutating func consume(_ byte: UInt8) throws {
        total += 1
        guard total < 2_000_000, line.count < 1_000_000 else { throw ChatGPTConnectionError.invalidStream }
        if byte == 10 {
            if line.last == 13 { line.removeLast() }
            guard let value = String(data: line, encoding: .utf8) else { throw ChatGPTConnectionError.invalidStream }
            try stream.consume(value)
            line.removeAll(keepingCapacity: true)
        } else { line.append(byte) }
    }
    mutating func finish() throws -> String {
        if !line.isEmpty {
            if line.last == 13 { line.removeLast() }
            guard let value = String(data: line, encoding: .utf8) else { throw ChatGPTConnectionError.invalidStream }
            try stream.consume(value)
        }
        return try stream.finish()
    }
}

public final class ChatGPTDictationCleaner: DictationCleaning, Sendable {
    private let accounts: ChatGPTAccountStore
    public init(accounts: ChatGPTAccountStore) { self.accounts = accounts }
    public func cleanup(_ request: DictationCleanupRequest, timeout: TimeInterval) async throws -> String {
        try await cleanupWithModel(request, timeout: timeout).text
    }
    public func cleanupWithModel(_ request: DictationCleanupRequest, timeout: TimeInterval) async throws -> (text: String, model: String) {
        let seconds = timeout.isFinite ? max(1, min(timeout, 120)) : 30
        return try await withThrowingTaskGroup(of: (text: String, model: String).self) { group in
            group.addTask { try await self.performCleanup(request, timeout: seconds) }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
    private func performCleanup(_ request: DictationCleanupRequest, timeout: TimeInterval) async throws -> (text: String, model: String) {
        let lease = try await accounts.lease()
        let transport = accounts.transport
        var catalog = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
        catalog.timeoutInterval = max(1, min(timeout, 120))
        catalog.setValue("Bearer \(lease.access)", forHTTPHeaderField: "Authorization")
        struct Catalog: Decodable { var models: [ChatGPTModel] }
        do {
            let model = try ChatGPTModelSelection.select(JSONDecoder().decode(Catalog.self, from: await transport.data(catalog)).models)
            try await accounts.validateLease(lease.epoch)
            let builder = DictationCleanupPromptBuilder()
            var inference = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!)
            inference.timeoutInterval = max(1, min(timeout, 120))
            inference.httpMethod = "POST"
            inference.setValue("Bearer \(lease.access)", forHTTPHeaderField: "Authorization")
            inference.setValue("application/json", forHTTPHeaderField: "Content-Type")
            inference.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            inference.httpBody = try JSONSerialization.data(withJSONObject: Self.body(model: model.slug, instructions: builder.systemInstruction(style: request.style), prompt: builder.userPrompt(for: request)))
            let (bytes, response) = try await transport.session.bytes(for: inference)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                var errorBody = Data()
                for try await byte in bytes {
                    guard errorBody.count < 65_536 else { break }
                    errorBody.append(byte)
                }
                bytes.task.cancel()
                if let object = try? JSONSerialization.jsonObject(with: errorBody) as? [String: Any],
                   let error = ChatGPTConnectionError.serverError(object["error"]) { throw error }
                throw ChatGPTConnectionError.http((response as? HTTPURLResponse)?.statusCode ?? 0)
            }
            guard http.value(forHTTPHeaderField: "Content-Type")?.lowercased().hasPrefix("text/event-stream") == true else {
                throw ChatGPTConnectionError.invalidStream
            }
            var stream = ChatGPTSSEDecoder()
            for try await byte in bytes {
                try Task.checkCancellation()
                try stream.consume(byte)
                if stream.completed { break }
            }
            let text = GeneratedReplySanitizer.sanitize(try stream.finish())
            try await accounts.validateLease(lease.epoch)
            if let reason = DictationCleanupOutputValidator.rejectionReason(text, rawText: request.rawText) {
                throw DictationCleanupError.rejectedOutput(reason: reason)
            }
            return (text, model.display_name)
        } catch ChatGPTConnectionError.usageLimited {
            await accounts.pauseUsage(epoch: lease.epoch)
            throw ChatGPTConnectionError.usageLimited
        }
    }
    static func body(model: String, instructions: String, prompt: String) -> [String: Any] {
        ["model": model, "instructions": instructions,
         "input": [["role": "user", "content": [["type": "input_text", "text": prompt]]]], "store": false, "stream": true]
    }
}
