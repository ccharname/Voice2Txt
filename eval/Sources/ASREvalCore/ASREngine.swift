import Foundation

/// One transcription result from an engine on a single corpus item.
public struct EngineResult: Sendable, Codable {
    public var text: String
    /// Time from start of transcribe call to first partial token, milliseconds.
    /// `nil` for engines that don't expose streaming partials.
    public var firstTokenLatencyMS: Double?
    /// Wall-clock total latency from start of transcribe to completion, milliseconds.
    public var totalLatencyMS: Double
    /// Cost in USD attributable to this single transcription.
    /// `nil` if the engine has no cost or pricing is unknown.
    public var costUSD: Double?

    public init(text: String,
                firstTokenLatencyMS: Double? = nil,
                totalLatencyMS: Double,
                costUSD: Double? = nil) {
        self.text = text
        self.firstTokenLatencyMS = firstTokenLatencyMS
        self.totalLatencyMS = totalLatencyMS
        self.costUSD = costUSD
    }
}

/// Common interface for any ASR engine under evaluation.
public protocol ASREngine: Sendable {
    /// Engine name used in reports, e.g. "sherpa", "apple", "elevenlabs", "openai".
    var name: String { get }

    /// Transcribe a WAV file from disk.
    func transcribe(wav: URL) async throws -> EngineResult
}

/// Lightweight monotonic stopwatch in milliseconds.
public struct Stopwatch: Sendable {
    private let start: ContinuousClock.Instant

    public init() {
        self.start = ContinuousClock.now
    }

    public func elapsedMS() -> Double {
        let dur = ContinuousClock.now - start
        let comps = dur.components
        return Double(comps.seconds) * 1000.0 + Double(comps.attoseconds) / 1_000_000_000_000_000.0
    }
}

/// Read a WAV file and return mono Float32 samples + sample rate.
/// Uses AVFoundation so anything ffmpeg-readable / WAV-formatted works.
public enum WavLoader {
    public struct Loaded: Sendable {
        public let samples: [Float]
        public let sampleRate: Double
        public let durationSeconds: Double
    }

    public static func load(_ url: URL) throws -> Loaded {
        // Local import to keep ASREngine.swift platform-clean.
        try _load(url)
    }
}
