import Foundation

/// OpenAI Audio Transcriptions API (whisper-1 by default; can use gpt-4o-transcribe).
/// Endpoint: POST https://api.openai.com/v1/audio/transcriptions
///
/// Pricing notes (as of late 2025):
///   - whisper-1:        $0.006 / minute
///   - gpt-4o-transcribe: $0.006 / minute (audio token billing in practice; close enough)
///   - gpt-4o-mini-transcribe: $0.003 / minute
/// Override via init if needed.
public final class OpenAIEngine: ASREngine, @unchecked Sendable {
    public let name = "openai"

    private let apiKey: String
    private let model: String
    private let language: String?
    private let pricePerMinuteUSD: Double

    public init(apiKey: String,
                model: String = "whisper-1",
                language: String? = "zh",
                pricePerMinuteUSD: Double = 0.006) {
        self.apiKey = apiKey
        self.model = model
        self.language = language
        self.pricePerMinuteUSD = pricePerMinuteUSD
    }

    public func transcribe(wav: URL) async throws -> EngineResult {
        let wavData = try Data(contentsOf: wav)
        let durationSeconds = (try? WavLoader.load(wav).durationSeconds) ?? 0

        let url = URL(string: "https://api.openai.com/v1/audio/transcriptions")!
        let boundary = "ASREval-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 120

        var body = Data()
        body.appendField(boundary: boundary, name: "model", value: model)
        if let language {
            body.appendField(boundary: boundary, name: "language", value: language)
        }
        body.appendField(boundary: boundary, name: "response_format", value: "json")
        body.appendFile(boundary: boundary, name: "file",
                        filename: wav.lastPathComponent,
                        mimeType: "audio/wav",
                        data: wavData)
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body

        let stopwatch = Stopwatch()
        let (data, response) = try await URLSession.shared.data(for: request)
        let totalMS = stopwatch.elapsedMS()

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let bodyStr = String(data: data, encoding: .utf8) ?? "(non-utf8)"
            throw NSError(domain: "OpenAIEngine", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(bodyStr.prefix(500))"
            ])
        }

        struct Resp: Decodable { let text: String }
        let parsed = try JSONDecoder().decode(Resp.self, from: data)

        let cost = pricePerMinuteUSD * (durationSeconds / 60.0)

        return EngineResult(
            text: parsed.text.trimmingCharacters(in: .whitespacesAndNewlines),
            firstTokenLatencyMS: nil,
            totalLatencyMS: totalMS,
            costUSD: cost
        )
    }
}

// MARK: - Multipart helpers (shared by ElevenLabsEngine + OpenAIEngine)

extension Data {
    mutating func appendField(boundary: String, name: String, value: String) {
        append("--\(boundary)\r\n".data(using: .utf8)!)
        append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
        append("\(value)\r\n".data(using: .utf8)!)
    }

    mutating func appendFile(boundary: String, name: String, filename: String, mimeType: String, data fileData: Data) {
        append("--\(boundary)\r\n".data(using: .utf8)!)
        append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
        append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
        append(fileData)
        append("\r\n".data(using: .utf8)!)
    }
}
