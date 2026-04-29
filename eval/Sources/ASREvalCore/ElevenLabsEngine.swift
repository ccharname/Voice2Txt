import Foundation

/// ElevenLabs Speech-to-Text (scribe_v1).
/// Endpoint: POST https://api.elevenlabs.io/v1/speech-to-text
///
/// Cost model: $0.40/hour of audio. (User-provided figure, current as of
/// ElevenLabs scribe_v1 retail pricing.) Computed per request from clip duration.
public final class ElevenLabsEngine: ASREngine, @unchecked Sendable {
    public let name = "elevenlabs"

    private let apiKey: String
    private let modelId: String
    private let languageCode: String
    private let pricePerHourUSD: Double

    public init(apiKey: String,
                modelId: String = "scribe_v1",
                languageCode: String = "zh",
                pricePerHourUSD: Double = 0.40) {
        self.apiKey = apiKey
        self.modelId = modelId
        self.languageCode = languageCode
        self.pricePerHourUSD = pricePerHourUSD
    }

    public func transcribe(wav: URL) async throws -> EngineResult {
        let wavData = try Data(contentsOf: wav)
        let durationSeconds = (try? WavLoader.load(wav).durationSeconds) ?? 0

        let url = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!
        let boundary = "ASREval-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.timeoutInterval = 60

        var body = Data()
        body.appendField(boundary: boundary, name: "model_id", value: modelId)
        body.appendField(boundary: boundary, name: "language_code", value: languageCode)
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
            throw NSError(domain: "ElevenLabsEngine", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(bodyStr.prefix(500))"
            ])
        }

        struct Resp: Decodable { let text: String }
        let parsed = try JSONDecoder().decode(Resp.self, from: data)

        let cost = pricePerHourUSD * (durationSeconds / 3600.0)

        return EngineResult(
            text: parsed.text.trimmingCharacters(in: .whitespacesAndNewlines),
            firstTokenLatencyMS: nil,
            totalLatencyMS: totalMS,
            costUSD: cost
        )
    }
}
