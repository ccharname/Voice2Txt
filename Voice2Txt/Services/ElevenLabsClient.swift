import Foundation

/// Client for ElevenLabs Speech-to-Text API.
/// Docs: POST https://api.elevenlabs.io/v1/speech-to-text
struct ElevenLabsClient {

    struct Response: Decodable {
        let text: String
    }

    /// Transcribe WAV audio data using ElevenLabs STT.
    /// - Parameters:
    ///   - wavData: Audio in WAV format (16-bit PCM mono).
    ///   - apiKey: ElevenLabs API key.
    ///   - languageCode: BCP-47 language code (e.g. "zh", "en").
    ///   - keyterms: Custom vocabulary terms (capped at 100 to avoid short-audio billing surprises).
    func transcribe(
        wavData: Data,
        apiKey: String,
        languageCode: String = "zh",
        keyterms: [String] = []
    ) async throws -> String {
        let url = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!

        let boundary = "Voice2Txt-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.timeoutInterval = 30

        var body = Data()

        // file field
        body.appendFormField(boundary: boundary, name: "file", filename: "audio.wav", mimeType: "audio/wav", data: wavData)

        // model_id field. Keyterm prompting is supported by Scribe v2.
        body.appendFormTextField(boundary: boundary, name: "model_id", value: "scribe_v2")

        // language_code field
        body.appendFormTextField(boundary: boundary, name: "language_code", value: languageCode)

        // keyterms (official limit is higher, but >100 changes billing behavior)
        let terms = Array(keyterms.lazy.map(Self.sanitizedKeyterm).compactMap { $0 }.prefix(100))
        if !terms.isEmpty {
            let jsonData = try JSONSerialization.data(withJSONObject: terms)
            let jsonArray = String(data: jsonData, encoding: .utf8) ?? "[]"
            body.appendFormTextField(boundary: boundary, name: "keyterms", value: jsonArray)
        }

        // Close boundary
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body

        NSLog("[ElevenLabs] uploading \(wavData.count) bytes, lang=\(languageCode), keyterms=\(terms.count)")

        let (data, httpResponse) = try await URLSession.shared.data(for: request)

        if let resp = httpResponse as? HTTPURLResponse, !(200...299).contains(resp.statusCode) {
            let errorBody = String(data: data, encoding: .utf8) ?? "unknown"
            NSLog("[ElevenLabs] API error \(resp.statusCode): \(errorBody)")
            throw ElevenLabsError.apiError(resp.statusCode, errorBody)
        }

        let response = try JSONDecoder().decode(Response.self, from: data)
        guard !response.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ElevenLabsError.noContent
        }

        NSLog("[ElevenLabs] transcribed: \(response.text)")
        return response.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func sanitizedKeyterm(_ raw: String) -> String? {
        let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, term.count < 50 else { return nil }

        let unsupported = CharacterSet(charactersIn: "<>{}[]\\")
        guard term.rangeOfCharacter(from: unsupported) == nil else { return nil }

        let wordCount = term.split { $0.isWhitespace }.count
        guard wordCount <= 5 else { return nil }

        return term
    }
}

// MARK: - Errors

enum ElevenLabsError: LocalizedError {
    case apiError(Int, String)
    case noContent

    var errorDescription: String? {
        switch self {
        case .apiError(let code, let msg): return "ElevenLabs 错误 \(code): \(msg)"
        case .noContent: return "ElevenLabs 未返回文字"
        }
    }
}

// MARK: - Multipart helpers

private extension Data {
    mutating func appendFormTextField(boundary: String, name: String, value: String) {
        append("--\(boundary)\r\n".data(using: .utf8)!)
        append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
        append("\(value)\r\n".data(using: .utf8)!)
    }

    mutating func appendFormField(boundary: String, name: String, filename: String, mimeType: String, data: Data) {
        append("--\(boundary)\r\n".data(using: .utf8)!)
        append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
        append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
        append(data)
        append("\r\n".data(using: .utf8)!)
    }
}
