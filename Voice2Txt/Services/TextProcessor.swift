import Foundation

private struct TimeoutError: Error {}

final class TextProcessor {
    private static let keychainServices: [String: String] = [
        "openrouter": "openrouter-api-key",
        "google": "google-ai-api-key",
        "groq": "groq-api-key",
    ]

    private static let baseURLs: [String: String] = [
        "openrouter": "https://openrouter.ai/api/v1",
        "google": "https://generativelanguage.googleapis.com/v1beta/openai",
        "groq": "https://api.groq.com/openai/v1",
    ]

    static let defaultSystemPrompt = """
        语音转文字后处理。直接输出修正文本，禁止任何解释或前缀。

        规则（按优先级）：
        1. 去口语杂质：删掉"嗯""那个""就是说"等填充词；修复重复（"我我我想"→"我想"）；执行口头修正（"周一不对周二"→"周二"）
        2. 加标点：根据语义断句，加句号、逗号、问号、感叹号
        3. 纠同音错字：根据上下文修正明显的语音识别错误（"在松开"→"再松开"）
        4. 术语规范：Python、ChatGPT、iPhone、macOS 等大小写
        5. 口头标点转符号："逗号"→，"句号"→。"换行"→\\n

        禁止：添加原文没有的内容、改变语义、重组句子结构
        """

    /// Kimi K2 context window limit (characters). When input exceeds this, fallback to Llama.
    private static let kimiK2MaxInputChars = 4000

    private let llmClient = LLMClient()

    func process(rawText: String) async -> String {
        let aiEnabled = UserDefaults.standard.bool(forKey: "aiEnhancementEnabled")
        guard aiEnabled else { return rawText }

        let provider = UserDefaults.standard.string(forKey: "aiProvider") ?? "groq"
        let keychainService = Self.keychainServices[provider] ?? Self.keychainServices["openrouter"]!
        let baseURL = Self.baseURLs[provider] ?? Self.baseURLs["openrouter"]!

        guard let apiKey = KeychainService.shared.fetch(service: keychainService),
              !apiKey.isEmpty else {
            NSLog("[TextProcessor] No API key for provider \(provider), skipping AI enhancement")
            return rawText
        }

        var model = UserDefaults.standard.string(forKey: "aiModel") ?? "moonshotai/kimi-k2-instruct"

        // Kimi K2 context window protection: fallback for long inputs
        if model.contains("kimi-k2") && rawText.count > Self.kimiK2MaxInputChars {
            NSLog("[TextProcessor] Input too long for Kimi K2 (\(rawText.count) chars), falling back to Llama 3.3 70B")
            model = "llama-3.3-70b-versatile"
        }

        // Build system prompt: custom or default
        let customPrompt = UserDefaults.standard.string(forKey: "customSystemPrompt")
        var systemPrompt = (customPrompt?.isEmpty ?? true) ? Self.defaultSystemPrompt : customPrompt!

        // Append custom vocabulary if available
        let vocabString = UserDefaults.standard.string(forKey: "customVocabulary") ?? ""
        let vocabTerms = vocabString
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        if !vocabTerms.isEmpty {
            let termList = vocabTerms.joined(separator: "、")
            systemPrompt += "\n\n常用词汇（优先使用这些写法）：\(termList)"
        }

        do {
            let result = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    try await self.llmClient.complete(
                        systemPrompt: systemPrompt,
                        userText: rawText,
                        model: model,
                        apiKey: apiKey,
                        baseURL: baseURL
                    )
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: 8_000_000_000)
                    throw TimeoutError()
                }
                let first = try await group.next()!
                group.cancelAll()
                return first
            }
            NSLog("[TextProcessor] AI enhanced (\(provider)/\(model)): \(rawText) → \(result)")
            return result
        } catch is TimeoutError {
            NSLog("[TextProcessor] AI enhancement timed out after 8s, using raw text")
            return rawText
        } catch {
            NSLog("[TextProcessor] AI enhancement failed: \(error.localizedDescription), using raw text")
            return rawText
        }
    }

    /// Streaming version: yields accumulated text as each LLM token arrives.
    /// Falls back to single-shot if AI is disabled or no key configured.
    func processStream(rawText: String) -> AsyncStream<String> {
        AsyncStream { continuation in
            Task {
                let aiEnabled = UserDefaults.standard.bool(forKey: "aiEnhancementEnabled")
                guard aiEnabled else {
                    continuation.yield(rawText)
                    continuation.finish()
                    return
                }

                let provider = UserDefaults.standard.string(forKey: "aiProvider") ?? "groq"
                let keychainService = Self.keychainServices[provider] ?? Self.keychainServices["openrouter"]!
                let baseURL = Self.baseURLs[provider] ?? Self.baseURLs["openrouter"]!

                guard let apiKey = KeychainService.shared.fetch(service: keychainService),
                      !apiKey.isEmpty else {
                    continuation.yield(rawText)
                    continuation.finish()
                    return
                }

                var model = UserDefaults.standard.string(forKey: "aiModel") ?? "moonshotai/kimi-k2-instruct"
                if model.contains("kimi-k2") && rawText.count > Self.kimiK2MaxInputChars {
                    model = "llama-3.3-70b-versatile"
                }

                let customPrompt = UserDefaults.standard.string(forKey: "customSystemPrompt")
                var systemPrompt = (customPrompt?.isEmpty ?? true) ? Self.defaultSystemPrompt : customPrompt!

                let vocabString = UserDefaults.standard.string(forKey: "customVocabulary") ?? ""
                let vocabTerms = vocabString
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }

                if !vocabTerms.isEmpty {
                    let termList = vocabTerms.joined(separator: "、")
                    systemPrompt += "\n\n常用词汇（优先使用这些写法）：\(termList)"
                }

                var accumulated = ""
                do {
                    let stream = self.llmClient.completeStream(
                        systemPrompt: systemPrompt,
                        userText: rawText,
                        model: model,
                        apiKey: apiKey,
                        baseURL: baseURL
                    )
                    for try await token in stream {
                        accumulated += token
                        continuation.yield(accumulated.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    if accumulated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        continuation.yield(rawText)
                    }
                } catch {
                    NSLog("[TextProcessor] streaming AI failed: \(error.localizedDescription)")
                    continuation.yield(rawText)
                }
                continuation.finish()
            }
        }
    }
}
