import Foundation
import AVFoundation

private func sherpaLog(_ msg: String) {
    NSLog("[SherpaRecognizer] %@", msg)
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Voice2Txt", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("debug.log")
    let timestamp = ISO8601DateFormatter().string(from: Date())
    let line = "[\(timestamp)] [Sherpa] \(msg)\n"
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

/// 2-pass ASR using sherpa-onnx:
/// - Pass 1 (streaming): Paraformer bilingual zh-en — real-time partial results
/// - Pass 2 (offline): SenseVoice — high-accuracy final + punctuation
final class SherpaRecognizer {

    /// Called on every streaming partial result with current text
    var onPartialResult: ((String) -> Void)?

    // MARK: - Model paths

    private let modelsDir: String

    // MARK: - Streaming (Pass 1)

    private var onlineRecognizer: SherpaOnnxRecognizer?
    private var isStreamingActive = false
    private let sampleRate: Int = 16_000

    /// Accumulated text from completed endpoints within this recording session
    private var completedText: String = ""

    // MARK: - Offline (Pass 2)

    private var offlineRecognizer: SherpaOnnxOfflineRecognizer?

    // MARK: - Audio resampling

    private var audioConverter: AVAudioConverter?
    private var converterSourceSampleRate: Double = 0
    private var converterSourceFormat: AVAudioFormat?

    // MARK: - Init

    init() {
        // Models stored in Application Support/Voice2Txt/models/
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Voice2Txt", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
        self.modelsDir = appSupport.path
        sherpaLog("modelsDir: \(modelsDir)")
    }

    /// Check if required model files exist
    var modelsAvailable: Bool {
        let fm = FileManager.default
        let streamingEncoder = "\(modelsDir)/sherpa-onnx-streaming-paraformer-bilingual-zh-en/encoder.int8.onnx"
        let offlineModel = "\(modelsDir)/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/model.int8.onnx"
        return fm.fileExists(atPath: streamingEncoder) && fm.fileExists(atPath: offlineModel)
    }

    // MARK: - Streaming (Pass 1)

    func startStreaming() throws {
        guard modelsAvailable else {
            throw SherpaRecognizerError.modelsNotFound
        }

        completedText = ""

        let streamingDir = "\(modelsDir)/sherpa-onnx-streaming-paraformer-bilingual-zh-en"

        let paraformerConfig = sherpaOnnxOnlineParaformerModelConfig(
            encoder: "\(streamingDir)/encoder.int8.onnx",
            decoder: "\(streamingDir)/decoder.int8.onnx"
        )

        let modelConfig = sherpaOnnxOnlineModelConfig(
            tokens: "\(streamingDir)/tokens.txt",
            paraformer: paraformerConfig,
            numThreads: 2,
            modelType: "paraformer"
        )

        let featConfig = sherpaOnnxFeatureConfig(sampleRate: sampleRate, featureDim: 80)

        var config = sherpaOnnxOnlineRecognizerConfig(
            featConfig: featConfig,
            modelConfig: modelConfig,
            enableEndpoint: true,
            rule1MinTrailingSilence: 2.4,   // silence with no text
            rule2MinTrailingSilence: 1.2,   // silence after text
            rule3MinUtteranceLength: 30,    // max utterance
            decodingMethod: "greedy_search"
        )

        onlineRecognizer = SherpaOnnxRecognizer(config: &config)
        isStreamingActive = true
        sherpaLog("streaming started (Paraformer bilingual)")
    }

    /// Feed 16kHz Float32 mono samples to the streaming recognizer.
    /// Call this from the audio tap callback.
    /// Returns current partial text (or nil if no update).
    func feedSamples(_ samples: [Float]) -> String? {
        guard isStreamingActive, let recognizer = onlineRecognizer else { return nil }

        recognizer.acceptWaveform(samples: samples, sampleRate: sampleRate)

        // Decode all available frames
        while recognizer.isReady() {
            recognizer.decode()
        }

        let result = recognizer.getResult()
        let currentText = result.text.trimmingCharacters(in: .whitespaces)

        // Check for endpoint (sentence boundary detected by sherpa-onnx)
        if recognizer.isEndpoint() {
            if !currentText.isEmpty {
                completedText += currentText
                sherpaLog("endpoint detected, committed: \"\(currentText)\", total: \"\(completedText)\"")
            }
            recognizer.reset()
            return completedText
        }

        // Return accumulated + current partial
        let fullText = completedText + currentText
        return fullText.isEmpty ? nil : fullText
    }

    /// Stop streaming and return the final streaming result
    func finishStreaming() -> String {
        guard let recognizer = onlineRecognizer else { return completedText }

        recognizer.inputFinished()

        // Drain remaining frames
        while recognizer.isReady() {
            recognizer.decode()
        }

        let result = recognizer.getResult()
        let remaining = result.text.trimmingCharacters(in: .whitespaces)
        if !remaining.isEmpty {
            completedText += remaining
        }

        isStreamingActive = false
        sherpaLog("streaming finished: \"\(completedText)\"")
        return completedText
    }

    func stopStreaming() {
        isStreamingActive = false
        onlineRecognizer = nil
        completedText = ""
    }

    // MARK: - Offline (Pass 2): SenseVoice

    /// Transcribe complete audio with SenseVoice for maximum accuracy + punctuation.
    /// Input: 16kHz Float32 mono samples.
    func transcribeOffline(_ samples: [Float]) -> String {
        guard !samples.isEmpty else { return "" }

        let senseVoiceDir = "\(modelsDir)/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17"

        let senseVoiceConfig = sherpaOnnxOfflineSenseVoiceModelConfig(
            model: "\(senseVoiceDir)/model.int8.onnx",
            language: "",  // auto-detect
            useInverseTextNormalization: true
        )

        let modelConfig = sherpaOnnxOfflineModelConfig(
            tokens: "\(senseVoiceDir)/tokens.txt",
            numThreads: 2,
            debug: 0,
            senseVoice: senseVoiceConfig
        )

        let featConfig = sherpaOnnxFeatureConfig(sampleRate: sampleRate, featureDim: 80)

        var config = sherpaOnnxOfflineRecognizerConfig(
            featConfig: featConfig,
            modelConfig: modelConfig,
            decodingMethod: "greedy_search"
        )

        let offlineRec = SherpaOnnxOfflineRecognizer(config: &config)
        let result = offlineRec.decode(samples: samples, sampleRate: sampleRate)
        let text = result.text.trimmingCharacters(in: .whitespaces)

        sherpaLog("offline transcription (SenseVoice): \"\(text)\" (\(samples.count) samples)")
        return text
    }

    // MARK: - Audio Resampling (native rate → 16kHz)

    /// Resample raw mono Float32 samples to 16kHz, reusing a cached AVAudioConverter
    /// keyed on the source sample rate. Designed to be called off the audio thread —
    /// caller must copy samples out of the AVAudioPCMBuffer before invoking.
    func resampleFloats(_ samples: [Float], sourceSampleRate: Double) -> [Float] {
        let targetRate = Double(sampleRate)

        if abs(sourceSampleRate - targetRate) < 1.0 {
            return samples
        }

        if audioConverter == nil || converterSourceSampleRate != sourceSampleRate {
            guard let sourceFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sourceSampleRate,
                channels: 1,
                interleaved: false
            ),
            let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: targetRate,
                channels: 1,
                interleaved: false
            ) else { return samples }

            audioConverter = AVAudioConverter(from: sourceFormat, to: targetFormat)
            converterSourceFormat = sourceFormat
            converterSourceSampleRate = sourceSampleRate
        }

        guard let converter = audioConverter,
              let sourceFormat = converterSourceFormat else { return samples }

        let frameCount = AVAudioFrameCount(samples.count)
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount) else {
            return samples
        }
        inputBuffer.frameLength = frameCount
        memcpy(inputBuffer.floatChannelData![0], samples, samples.count * MemoryLayout<Float>.size)

        let ratio = targetRate / sourceSampleRate
        let outputFrameCount = AVAudioFrameCount(Double(samples.count) * ratio) + 256
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: outputFrameCount) else {
            return samples
        }

        var error: NSError?
        var consumed = false
        converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        if let error {
            sherpaLog("resampleFloats error: \(error.localizedDescription)")
            return samples
        }

        return extractSamples(from: outputBuffer) ?? samples
    }

    private func extractSamples(from buffer: AVAudioPCMBuffer) -> [Float]? {
        guard let channelData = buffer.floatChannelData else { return nil }
        let count = Int(buffer.frameLength)
        return Array(UnsafeBufferPointer(start: channelData[0], count: count))
    }

    // MARK: - Resampling from raw samples array

    /// Resample raw Float32 samples from sourceSampleRate to 16kHz.
    func resampleRaw(_ samples: [Float], from sourceSampleRate: Double) -> [Float] {
        let targetRate = Double(sampleRate)
        if abs(sourceSampleRate - targetRate) < 1.0 {
            return samples
        }

        guard let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sourceSampleRate,
            channels: 1,
            interleaved: false
        ),
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetRate,
            channels: 1,
            interleaved: false
        ),
        let converter = AVAudioConverter(from: sourceFormat, to: targetFormat)
        else { return samples }

        let frameCount = AVAudioFrameCount(samples.count)
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount) else {
            return samples
        }
        inputBuffer.frameLength = frameCount
        memcpy(inputBuffer.floatChannelData![0], samples, samples.count * MemoryLayout<Float>.size)

        let ratio = targetRate / sourceSampleRate
        let outputFrameCount = AVAudioFrameCount(Double(samples.count) * ratio) + 256
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputFrameCount) else {
            return samples
        }

        var error: NSError?
        var consumed = false
        converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        if let error {
            sherpaLog("resampleRaw error: \(error.localizedDescription)")
            return samples
        }

        return extractSamples(from: outputBuffer) ?? samples
    }
}

// MARK: - Errors

enum SherpaRecognizerError: LocalizedError {
    case modelsNotFound
    case initFailed

    var errorDescription: String? {
        switch self {
        case .modelsNotFound: return "ASR 模型文件未找到，请先下载模型"
        case .initFailed: return "ASR 引擎初始化失败"
        }
    }
}
