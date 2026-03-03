import Speech
import AVFoundation

final class SpeechRecognizer {
    private var transcriber: SpeechTranscriber?
    private var analyzer: SpeechAnalyzer?
    private var analyzerFormat: AVAudioFormat?
    private var audioConverter: AVAudioConverter?

    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultTask: Task<Void, Never>?

    // Accumulated final text from streaming
    private var finalText: String = ""
    private var volatileText: String = ""

    /// Called on every partial/final result with the full accumulated text so far.
    var onPartialResult: ((String) -> Void)?

    private var locale: Locale

    init(locale: Locale = Locale(identifier: "zh-Hans")) {
        self.locale = locale
    }

    // MARK: - Streaming (real-time during recording)

    func startStreaming() async throws {
        finalText = ""
        volatileText = ""

        // Ensure model is available
        guard SpeechTranscriber.isAvailable else {
            NSLog("[SpeechRecognizer] SpeechTranscriber not available, falling back")
            throw SpeechRecognizerError.notAvailable
        }

        guard let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            NSLog("[SpeechRecognizer] locale \(locale) not supported")
            throw SpeechRecognizerError.localeNotSupported
        }

        try await AssetInventory.reserve(locale: supportedLocale)

        let newTranscriber = SpeechTranscriber(
            locale: supportedLocale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults],
            attributeOptions: []
        )

        // Install model if needed
        let installed = await SpeechTranscriber.installedLocales
        if !installed.contains(supportedLocale) {
            NSLog("[SpeechRecognizer] downloading model for \(supportedLocale)...")
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [newTranscriber]) {
                try await request.downloadAndInstall()
            }
        }
        transcriber = newTranscriber

        let newAnalyzer = SpeechAnalyzer(
            modules: [newTranscriber],
            options: .init(priority: .userInitiated, modelRetention: .processLifetime)
        )
        analyzer = newAnalyzer

        analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [newTranscriber])

        // Create input stream
        let (inputStream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        inputContinuation = continuation

        // Start result collection
        resultTask = Task { [weak self] in
            do {
                for try await result in newTranscriber.results {
                    let text = String(result.text.characters)
                    if result.isFinal {
                        self?.finalText += text
                        self?.volatileText = ""
                    } else {
                        self?.volatileText = text
                    }
                    // Notify with full accumulated text so far
                    if let self {
                        let accumulated = self.finalText + self.volatileText
                        DispatchQueue.main.async {
                            self.onPartialResult?(accumulated)
                        }
                    }
                }
            } catch {
                NSLog("[SpeechRecognizer] result stream error: \(error.localizedDescription)")
            }
        }

        try await newAnalyzer.start(inputSequence: inputStream)

        NSLog("[SpeechRecognizer] SpeechAnalyzer streaming started, locale=\(supportedLocale)")
    }

    /// Feed audio buffer during recording. Thread-safe.
    func appendBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let analyzerFormat, let inputContinuation else { return }

        do {
            let converted = try convertBuffer(buffer, to: analyzerFormat)
            inputContinuation.yield(AnalyzerInput(buffer: converted))
        } catch {
            // Fall back to original format
            inputContinuation.yield(AnalyzerInput(buffer: buffer))
        }
    }

    /// Call after stopRecording. Returns the final transcription.
    func finishStreaming() async throws -> String {
        // Signal end of input
        inputContinuation?.finish()
        inputContinuation = nil

        // Finalize — ensures last buffers are processed
        try await analyzer?.finalize(through: nil)

        // Give result task a moment to receive final result
        try? await Task.sleep(nanoseconds: 100_000_000) // 100ms

        resultTask?.cancel()
        resultTask = nil

        // Combine accumulated finals + any trailing volatile (unfinalized tail)
        let result = finalText + volatileText
        NSLog("[SpeechRecognizer] SpeechAnalyzer result: \(result)")

        // Cleanup for reuse
        finalText = ""
        volatileText = ""

        guard let text = result.nilIfEmpty else {
            throw SpeechRecognizerError.noResult
        }
        return text
    }

    // MARK: - Legacy fallback (SFSpeechRecognizer)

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

        NSLog("[SpeechRecognizer] batch fallback: samples=\(samples.count)")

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

    // MARK: - Audio format conversion

    private func convertBuffer(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let inputFormat = buffer.format
        guard inputFormat != format else { return buffer }

        if audioConverter == nil || audioConverter?.outputFormat != format {
            audioConverter = AVAudioConverter(from: inputFormat, to: format)
            audioConverter?.primeMethod = .none
        }

        guard let audioConverter else {
            throw SpeechRecognizerError.formatError
        }

        let sampleRateRatio = audioConverter.outputFormat.sampleRate / audioConverter.inputFormat.sampleRate
        let scaledLength = Double(buffer.frameLength) * sampleRateRatio
        let frameCapacity = AVAudioFrameCount(scaledLength.rounded(.up))
        guard let conversionBuffer = AVAudioPCMBuffer(pcmFormat: audioConverter.outputFormat, frameCapacity: frameCapacity) else {
            throw SpeechRecognizerError.bufferError
        }

        var nsError: NSError?
        var bufferProcessed = false

        let status = audioConverter.convert(to: conversionBuffer, error: &nsError) { _, inputStatusPointer in
            defer { bufferProcessed = true }
            inputStatusPointer.pointee = bufferProcessed ? .noDataNow : .haveData
            return bufferProcessed ? nil : buffer
        }

        guard status != .error else {
            throw SpeechRecognizerError.formatError
        }

        return conversionBuffer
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

// MARK: - Legacy helper

private extension SFSpeechRecognizer {
    func recognitionTask(with request: SFSpeechRecognitionRequest) async throws -> SFSpeechRecognitionResult {
        try await withCheckedThrowingContinuation { continuation in
            recognitionTask(with: request) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let result, result.isFinal {
                    continuation.resume(returning: result)
                }
            }
        }
    }
}

extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
