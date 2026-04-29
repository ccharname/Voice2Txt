import Foundation
import Speech
import AVFoundation

/// Apple Speech (SFSpeechRecognizer) batch transcription, on-device preferred.
public final class AppleSpeechEngine: ASREngine, @unchecked Sendable {
    public let name = "apple"

    private let locale: Locale

    public init(locale: Locale = Locale(identifier: "zh-Hans")) {
        self.locale = locale
    }

    public func transcribe(wav: URL) async throws -> EngineResult {
        // Authorize once. If denied, fail with a helpful error.
        try await ensureAuthorized()

        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            throw NSError(domain: "AppleSpeechEngine", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "SFSpeechRecognizer not available for locale \(locale.identifier)"
            ])
        }
        guard recognizer.isAvailable else {
            throw NSError(domain: "AppleSpeechEngine", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "SFSpeechRecognizer is unavailable right now"
            ])
        }

        let request = SFSpeechURLRecognitionRequest(url: wav)
        request.shouldReportPartialResults = false
        // Prefer on-device for offline determinism + latency comparability.
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        if #available(macOS 13, *) {
            request.addsPunctuation = true
        }

        let stopwatch = Stopwatch()

        let text: String = try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            let task = recognizer.recognitionTask(with: request) { result, error in
                if resumed { return }
                if let error {
                    resumed = true
                    continuation.resume(throwing: error)
                    return
                }
                if let result, result.isFinal {
                    resumed = true
                    continuation.resume(returning: result.bestTranscription.formattedString)
                }
            }
            // 60s safety timeout; clips are 5–15s so this should never fire.
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
                if resumed { return }
                resumed = true
                task.cancel()
                continuation.resume(throwing: NSError(domain: "AppleSpeechEngine",
                                                     code: 3,
                                                     userInfo: [NSLocalizedDescriptionKey: "transcription timed out"]))
            }
        }

        let totalMS = stopwatch.elapsedMS()

        return EngineResult(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            firstTokenLatencyMS: nil,
            totalLatencyMS: totalMS,
            costUSD: 0.0
        )
    }

    private func ensureAuthorized() async throws {
        let status = SFSpeechRecognizer.authorizationStatus()
        switch status {
        case .authorized: return
        case .denied, .restricted:
            throw NSError(domain: "AppleSpeechEngine", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "Speech recognition is denied or restricted in System Settings"
            ])
        case .notDetermined:
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                SFSpeechRecognizer.requestAuthorization { _ in cont.resume() }
            }
            let after = SFSpeechRecognizer.authorizationStatus()
            if after != .authorized {
                throw NSError(domain: "AppleSpeechEngine", code: 11, userInfo: [
                    NSLocalizedDescriptionKey: "Speech recognition authorization was not granted"
                ])
            }
        @unknown default:
            throw NSError(domain: "AppleSpeechEngine", code: 12, userInfo: [
                NSLocalizedDescriptionKey: "unknown speech authorization state"
            ])
        }
    }
}
