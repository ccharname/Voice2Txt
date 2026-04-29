import Foundation
import SherpaOnnx

/// Sherpa-onnx 2-pass engine:
///   - Pass 1 (streaming Paraformer bilingual zh-en) for first-token latency
///   - Pass 2 (offline SenseVoice zh-en-ja-ko-yue) for final high-accuracy text
///
/// Models are read from ~/Library/Application Support/Voice2Txt/models/.
/// Logic mirrors Voice2Txt/Services/SherpaRecognizer.swift but is restructured
/// for one-shot offline transcription of a WAV file.
public final class SherpaEngine: ASREngine, @unchecked Sendable {
    public let name = "sherpa"

    private let modelsDir: String
    private let sampleRate: Int = 16_000

    /// Chunk size (in 16kHz samples) for the streaming pass. 320ms.
    private let streamingChunkSize: Int = 16_000 * 320 / 1000

    public init(modelsDir: String? = nil) {
        if let dir = modelsDir {
            self.modelsDir = dir
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory,
                                                     in: .userDomainMask)[0]
                .appendingPathComponent("Voice2Txt", isDirectory: true)
                .appendingPathComponent("models", isDirectory: true)
            self.modelsDir = appSupport.path
        }
    }

    public var modelsAvailable: Bool {
        let fm = FileManager.default
        let streamingEncoder =
            "\(modelsDir)/sherpa-onnx-streaming-paraformer-bilingual-zh-en/encoder.int8.onnx"
        let offlineModel =
            "\(modelsDir)/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/model.int8.onnx"
        return fm.fileExists(atPath: streamingEncoder) && fm.fileExists(atPath: offlineModel)
    }

    public func transcribe(wav: URL) async throws -> EngineResult {
        guard modelsAvailable else {
            throw NSError(domain: "SherpaEngine", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Sherpa models not found under \(modelsDir)"
            ])
        }

        // 1. Decode WAV to mono Float32 + resample to 16kHz.
        let loaded = try WavLoader.load(wav)
        let samples16k = resampleMono(loaded.samples,
                                      from: loaded.sampleRate,
                                      to: Double(sampleRate))

        let stopwatch = Stopwatch()

        // 2. Pass 1: streaming for first-token latency.
        let firstTokenLatencyMS = streamingFirstTokenLatency(samples: samples16k,
                                                             startedAt: stopwatch)

        // 3. Pass 2: offline SenseVoice for final text.
        let finalText = offlineTranscribe(samples: samples16k)

        let totalMS = stopwatch.elapsedMS()

        return EngineResult(
            text: finalText,
            firstTokenLatencyMS: firstTokenLatencyMS,
            totalLatencyMS: totalMS,
            costUSD: 0.0
        )
    }

    // MARK: - Pass 1: streaming Paraformer

    /// Feed audio in chunks; return time (ms) at which the streaming recognizer
    /// first produced non-empty text. Returns nil if no partial was ever emitted.
    private func streamingFirstTokenLatency(samples: [Float], startedAt stopwatch: Stopwatch) -> Double? {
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
            rule1MinTrailingSilence: 2.4,
            rule2MinTrailingSilence: 1.2,
            rule3MinUtteranceLength: 30,
            decodingMethod: "greedy_search"
        )

        let recognizer = SherpaOnnxRecognizer(config: &config)

        var firstTokenMS: Double? = nil
        var idx = 0
        while idx < samples.count {
            let end = min(idx + streamingChunkSize, samples.count)
            let chunk = Array(samples[idx..<end])
            recognizer.acceptWaveform(samples: chunk, sampleRate: sampleRate)
            while recognizer.isReady() {
                recognizer.decode()
            }
            if firstTokenMS == nil {
                let text = recognizer.getResult().text.trimmingCharacters(in: .whitespaces)
                if !text.isEmpty {
                    firstTokenMS = stopwatch.elapsedMS()
                }
            }
            idx = end
        }
        recognizer.inputFinished()
        while recognizer.isReady() {
            recognizer.decode()
        }
        if firstTokenMS == nil {
            let text = recognizer.getResult().text.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty {
                firstTokenMS = stopwatch.elapsedMS()
            }
        }
        return firstTokenMS
    }

    // MARK: - Pass 2: offline SenseVoice

    private func offlineTranscribe(samples: [Float]) -> String {
        let senseVoiceDir = "\(modelsDir)/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17"

        let senseVoiceConfig = sherpaOnnxOfflineSenseVoiceModelConfig(
            model: "\(senseVoiceDir)/model.int8.onnx",
            language: "",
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
        return result.text.trimmingCharacters(in: .whitespaces)
    }
}
