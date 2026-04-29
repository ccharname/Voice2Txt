import Foundation

/// A single vocabulary entry with optional misheard variants for ASR error correction.
struct VocabularyEntry: Codable, Identifiable {
    var id: String { term }

    /// The correct term (e.g. "Claude")
    let term: String

    /// ASR misrecognitions collected from correction logs (e.g. ["课的", "克劳德"])
    var misheard: [String]

    /// How this entry was added: "default", "auto", or "import"
    var source: String

    /// ElevenLabs keyterm weight (0.0–1.0, default 1.0)
    var weight: Double

    /// Number of times this term was corrected by the LLM
    var hitCount: Int

    /// Last time a correction was observed (ISO 8601 date string)
    var lastSeen: String

    init(term: String, misheard: [String] = [], source: String = "default",
         weight: Double = 1.0, hitCount: Int = 0, lastSeen: String = "") {
        self.term = term
        self.misheard = misheard
        self.source = source
        self.weight = weight
        self.hitCount = hitCount
        self.lastSeen = lastSeen
    }
}

/// A single raw→final correction log entry, stored as one JSONL line.
struct CorrectionLogEntry: Codable {
    let raw: String
    let final_text: String
    let timestamp: String

    enum CodingKeys: String, CodingKey {
        case raw
        case final_text = "final"
        case timestamp
    }
}
