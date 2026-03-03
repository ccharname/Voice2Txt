import Foundation

struct LLMClient {
    struct Response: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String
            }
            let message: Message
        }
        let choices: [Choice]
    }

    struct StreamChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                let content: String?
            }
            let delta: Delta
        }
        let choices: [Choice]
    }

    struct APIError: Decodable {
        struct ErrorBody: Decodable {
            let message: String
        }
        let error: ErrorBody
    }

    /// Streaming completion — lower TTFB, accumulates full response.
    func complete(
        systemPrompt: String,
        userText: String,
        model: String,
        apiKey: String,
        baseURL: String = "https://openrouter.ai/api/v1"
    ) async throws -> String {
        guard let url = URL(string: "\(baseURL)/chat/completions") else {
            throw LLMError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15

        let body: [String: Any] = [
            "model": model,
            "temperature": 0.2,
            "stream": true,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userText],
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, httpResponse) = try await URLSession.shared.bytes(for: request)

        if let resp = httpResponse as? HTTPURLResponse, !(200...299).contains(resp.statusCode) {
            // Collect error body
            var errorData = Data()
            for try await byte in bytes { errorData.append(byte) }
            if let apiError = try? JSONDecoder().decode(APIError.self, from: errorData) {
                throw LLMError.apiError(resp.statusCode, apiError.error.message)
            }
            throw LLMError.httpError(resp.statusCode)
        }

        var accumulated = ""
        for try await line in bytes.lines {
            guard line.hasPrefix("data: ") else { continue }
            let payload = String(line.dropFirst(6))
            if payload == "[DONE]" { break }

            guard let jsonData = payload.data(using: .utf8),
                  let chunk = try? JSONDecoder().decode(StreamChunk.self, from: jsonData),
                  let content = chunk.choices.first?.delta.content else {
                continue
            }
            accumulated += content
        }

        var result = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip <think>...</think> tags from reasoning models (e.g. Qwen3)
        if let range = result.range(of: #"<think>[\s\S]*?</think>"#, options: .regularExpression) {
            result = result.replacingCharacters(in: range, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !result.isEmpty else { throw LLMError.noContent }
        return result
    }

    /// Streaming completion — yields each token as it arrives.
    func completeStream(
        systemPrompt: String,
        userText: String,
        model: String,
        apiKey: String,
        baseURL: String = "https://openrouter.ai/api/v1"
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    guard let url = URL(string: "\(baseURL)/chat/completions") else {
                        continuation.finish(throwing: LLMError.invalidURL)
                        return
                    }

                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                    request.timeoutInterval = 15

                    let body: [String: Any] = [
                        "model": model,
                        "temperature": 0.2,
                        "stream": true,
                        "messages": [
                            ["role": "system", "content": systemPrompt],
                            ["role": "user", "content": userText],
                        ],
                    ]
                    request.httpBody = try JSONSerialization.data(withJSONObject: body)

                    let (bytes, httpResponse) = try await URLSession.shared.bytes(for: request)

                    if let resp = httpResponse as? HTTPURLResponse, !(200...299).contains(resp.statusCode) {
                        var errorData = Data()
                        for try await byte in bytes { errorData.append(byte) }
                        if let apiError = try? JSONDecoder().decode(APIError.self, from: errorData) {
                            continuation.finish(throwing: LLMError.apiError(resp.statusCode, apiError.error.message))
                        } else {
                            continuation.finish(throwing: LLMError.httpError(resp.statusCode))
                        }
                        return
                    }

                    var insideThink = false
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data: ") else { continue }
                        let payload = String(line.dropFirst(6))
                        if payload == "[DONE]" { break }

                        guard let jsonData = payload.data(using: .utf8),
                              let chunk = try? JSONDecoder().decode(StreamChunk.self, from: jsonData),
                              let content = chunk.choices.first?.delta.content else {
                            continue
                        }

                        // Skip <think>...</think> blocks from reasoning models
                        if content.contains("<think>") { insideThink = true }
                        if insideThink {
                            if content.contains("</think>") { insideThink = false }
                            continue
                        }

                        continuation.yield(content)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }
}

enum LLMError: LocalizedError {
    case invalidURL
    case httpError(Int)
    case apiError(Int, String)
    case noContent

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "无效的 API URL"
        case .httpError(let code): return "HTTP 错误 \(code)"
        case .apiError(let code, let msg): return "API 错误 \(code): \(msg)"
        case .noContent: return "API 返回为空"
        }
    }
}
