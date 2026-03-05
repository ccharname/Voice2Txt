import Speech
import AVFoundation

private let srLogDateFormatter = ISO8601DateFormatter()

private func srLog(_ msg: String) {
    NSLog("[SpeechRecognizer] %@", msg)
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Voice2Txt", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("debug.log")
    let timestamp = srLogDateFormatter.string(from: Date())
    let line = "[\(timestamp)] [SR] \(msg)\n"
    if let data = line.data(using: .utf8) {
        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            }
        } else {
            try? data.write(to: url)
        }
    }
}

final class SpeechRecognizer {
    /// Called on every partial/final result with the full text so far.
    var onPartialResult: ((String) -> Void)?

    private var locale: Locale

    // MARK: - SFSpeechRecognizer streaming (real-time partial results)

    private var sfRecognizer: SFSpeechRecognizer?
    private var sfRequest: SFSpeechAudioBufferRecognitionRequest?
    private var sfTask: SFSpeechRecognitionTask?
    private var streamingResult: String = ""
    private var streamingFinished = false
    private var finishContinuation: CheckedContinuation<String, Error>?

    /// Lock protecting sfRequest (accessed from audio render thread via appendBuffer)
    private let requestLock = NSLock()

    init(locale: Locale = Locale(identifier: "zh-Hans")) {
        self.locale = locale
    }

    // MARK: - Streaming (real-time during recording)

    func startStreaming() async throws {
        streamingResult = ""
        streamingFinished = false
        finishContinuation = nil

        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            srLog("SFSpeechRecognizer not available for locale \(locale)")
            throw SpeechRecognizerError.notAvailable
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        if #available(macOS 16, *) {
            request.addsPunctuation = true
        }

        sfRecognizer = recognizer
        requestLock.lock()
        sfRequest = request
        requestLock.unlock()

        // Dispatch callback to main thread to eliminate race conditions with
        // finishStreaming/timeout (both also on main thread). Fixes C-1 and C-2.
        sfTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self else { return }

                if let result {
                    let text = result.bestTranscription.formattedString
                    let isFinal = result.isFinal
                    srLog("partial: isFinal=\(isFinal) text=\"\(text)\"")

                    self.streamingResult = text

                    if isFinal {
                        self.streamingFinished = true
                        self.resumeFinish(returning: text)
                    } else {
                        self.onPartialResult?(text)
                    }
                }

                if let error, !self.streamingFinished {
                    srLog("recognition error: \(error.localizedDescription)")
                    self.streamingFinished = true
                    if self.streamingResult.isEmpty {
                        self.resumeFinish(throwing: error)
                    } else {
                        self.resumeFinish(returning: self.streamingResult)
                    }
                }
            }
        }

        srLog("SFSpeechRecognizer streaming started, locale=\(locale), onDevice=\(recognizer.supportsOnDeviceRecognition)")
    }

    /// Feed audio buffer during recording. Called from audio render thread — uses lock for sfRequest.
    func appendBuffer(_ buffer: AVAudioPCMBuffer) {
        requestLock.lock()
        let request = sfRequest
        requestLock.unlock()
        request?.append(buffer)
    }

    /// Call after stopRecording. Returns the final transcription.
    func finishStreaming() async throws -> String {
        srLog("finishStreaming called, currentResult=\"\(streamingResult)\"")

        // Signal end of audio (thread-safe)
        requestLock.lock()
        sfRequest?.endAudio()
        requestLock.unlock()

        // If already finished (got isFinal), return immediately
        if streamingFinished && !streamingResult.isEmpty {
            let result = streamingResult
            cleanup()
            return result
        }

        // Wait for final result with timeout
        let result: String = try await withCheckedThrowingContinuation { continuation in
            self.finishContinuation = continuation

            // Timeout: if no final result within 5s, use current partial
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                guard let self else { return }
                srLog("finishStreaming timeout, using partial: \"\(self.streamingResult)\"")
                self.resumeFinish(returning: self.streamingResult)
            }
        }

        cleanup()

        guard let text = result.nilIfEmpty else {
            throw SpeechRecognizerError.noResult
        }
        srLog("finishStreaming result: \"\(text)\"")
        return text
    }

    /// Atomically resume the continuation exactly once (prevents double-resume crash).
    private func resumeFinish(returning text: String) {
        guard let cont = finishContinuation else { return }
        finishContinuation = nil
        cont.resume(returning: text)
    }

    private func resumeFinish(throwing error: Error) {
        guard let cont = finishContinuation else { return }
        finishContinuation = nil
        cont.resume(throwing: error)
    }

    private func cleanup() {
        sfTask?.cancel()
        sfTask = nil
        requestLock.lock()
        sfRequest = nil
        requestLock.unlock()
        sfRecognizer = nil
        streamingResult = ""
        streamingFinished = false
    }

    // MARK: - Batch fallback (SFSpeechRecognizer)

    func transcribe(samples: [Float], sampleRate: Double = 48_000, contextualStrings: [String] = []) async throws -> String {
        guard !samples.isEmpty else {
            throw SpeechRecognizerError.noAudio
        }

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw SpeechRecognizerError.formatError
        }

        let frameCount = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw SpeechRecognizerError.bufferError
        }
        buffer.frameLength = frameCount
        let channelData = buffer.floatChannelData![0]
        for (i, sample) in samples.enumerated() {
            channelData[i] = sample
        }

        srLog("batch fallback: samples=\(samples.count)")

        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            throw SpeechRecognizerError.formatError
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = false
        if !contextualStrings.isEmpty {
            request.contextualStrings = contextualStrings
        }
        request.append(buffer)
        request.endAudio()

        let result = try await recognizer.recognitionTask(with: request)
        guard let text = result.bestTranscription.formattedString.nilIfEmpty else {
            throw SpeechRecognizerError.noResult
        }
        return text
    }

    func updateLocale(_ locale: Locale) -> SpeechRecognizer {
        SpeechRecognizer(locale: locale)
    }
}

enum SpeechRecognizerError: LocalizedError {
    case noAudio
    case formatError
    case bufferError
    case noResult
    case notAvailable
    case localeNotSupported

    var errorDescription: String? {
        switch self {
        case .noAudio: return "没有录到音频"
        case .formatError: return "音频格式错误"
        case .bufferError: return "音频缓冲区错误"
        case .noResult: return "未识别到文字"
        case .notAvailable: return "语音识别引擎不可用"
        case .localeNotSupported: return "不支持当前语言"
        }
    }
}

// MARK: - Legacy helper (with timeout to prevent hang — M-8 fix)

private extension SFSpeechRecognizer {
    func recognitionTask(with request: SFSpeechRecognitionRequest) async throws -> SFSpeechRecognitionResult {
        try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            recognitionTask(with: request) { result, error in
                guard !resumed else { return }
                if let error {
                    resumed = true
                    continuation.resume(throwing: error)
                } else if let result, result.isFinal {
                    resumed = true
                    continuation.resume(returning: result)
                }
            }

            // Timeout: prevent hanging forever if no final result
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) {
                guard !resumed else { return }
                resumed = true
                continuation.resume(throwing: SpeechRecognizerError.noResult)
            }
        }
    }
}

extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
