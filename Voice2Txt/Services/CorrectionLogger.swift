import Foundation

/// Logs raw→final correction pairs and analyzes them on startup to build vocabulary.
///
/// Real-time path: `log(raw:final:)` — append one JSONL line (~0ms, no computation).
/// Startup path: `analyzeAndPromote()` — diff all entries, aggregate, promote ≥N hits.
final class CorrectionLogger {
    static let shared = CorrectionLogger()

    /// Minimum number of times a (wrong→correct) pair must appear before auto-promotion.
    private let promotionThreshold = 3

    private var fileURL: URL { VocabularyStore.shared.correctionsFileURL }

    private init() {}

    // MARK: - Real-time path (~0ms)

    /// Append a raw→final pair to corrections.jsonl. Fire-and-forget, no computation.
    private let dateFormatter = ISO8601DateFormatter()

    func log(raw: String, final: String) {
        // Skip if texts are identical (no correction happened)
        let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFinal = final.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedRaw != trimmedFinal, !trimmedRaw.isEmpty, !trimmedFinal.isEmpty else { return }

        let entry = CorrectionLogEntry(
            raw: trimmedRaw,
            final_text: trimmedFinal,
            timestamp: dateFormatter.string(from: Date())
        )

        guard let data = try? JSONEncoder().encode(entry),
              let line = String(data: data, encoding: .utf8) else { return }

        let lineData = (line + "\n").data(using: .utf8)!

        if FileManager.default.fileExists(atPath: fileURL.path) {
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                handle.seekToEndOfFile()
                handle.write(lineData)
                handle.closeFile()
            }
        } else {
            try? lineData.write(to: fileURL, options: .atomic)
        }
    }

    // MARK: - Startup analysis (background)

    /// Analyze all logged corrections, extract substitution spans via character diff,
    /// aggregate frequencies, and promote pairs that hit the threshold.
    func analyzeAndPromote() {
        let logEntries = readLog()
        guard !logEntries.isEmpty else { return }

        // Aggregate (wrong → correct) → count
        var pairCounts: [String: Int] = [:]  // key: "wrong\tcorrect"

        for entry in logEntries {
            let pairs = extractSubstitutions(raw: entry.raw, final: entry.final_text)
            for (wrong, correct) in pairs {
                let key = "\(wrong)\t\(correct)"
                pairCounts[key, default: 0] += 1
            }
        }

        // Promote pairs that meet threshold
        let store = VocabularyStore.shared
        var promoted = 0
        for (key, count) in pairCounts where count >= promotionThreshold {
            let parts = key.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let wrong = String(parts[0])
            let correct = String(parts[1])

            // Skip trivial corrections (pure punctuation, single char, too long)
            guard correct.count >= 2, correct.count <= 30, wrong.count >= 2 else { continue }

            store.mergeCorrection(wrong: wrong, correct: correct, threshold: promotionThreshold)
            promoted += 1
        }

        if promoted > 0 {
            store.save()
            NSLog("[CorrectionLogger] Promoted \(promoted) correction pairs to vocabulary")
        }
    }

    // MARK: - Character-level diff

    /// Extract substitution spans from raw and final text.
    /// Returns array of (wrong, correct) pairs.
    func extractSubstitutions(raw: String, final: String) -> [(String, String)] {
        // Strip punctuation and normalize whitespace for cleaner diff
        let rawClean = stripPunctuation(raw)
        let finalClean = stripPunctuation(final)

        let rawChars = Array(rawClean)
        let finalChars = Array(finalClean)

        // Compute LCS table
        let lcs = longestCommonSubsequence(rawChars, finalChars)

        // Walk through both strings using LCS as anchors to find substitution spans
        var pairs: [(String, String)] = []
        var ri = 0, fi = 0, li = 0

        while ri < rawChars.count || fi < finalChars.count {
            if li < lcs.count, ri < rawChars.count, fi < finalChars.count,
               rawChars[ri] == lcs[li], finalChars[fi] == lcs[li] {
                // Matched character — advance all pointers
                ri += 1; fi += 1; li += 1
            } else {
                // Mismatch — collect the differing spans until next LCS match
                var rawSpan = ""
                var finalSpan = ""

                while ri < rawChars.count && (li >= lcs.count || rawChars[ri] != lcs[li]) {
                    rawSpan.append(rawChars[ri])
                    ri += 1
                }
                while fi < finalChars.count && (li >= lcs.count || finalChars[fi] != lcs[li]) {
                    finalSpan.append(finalChars[fi])
                    fi += 1
                }

                let trimmedRaw = rawSpan.trimmingCharacters(in: .whitespaces)
                let trimmedFinal = finalSpan.trimmingCharacters(in: .whitespaces)

                // Only record substitutions (both sides non-empty), skip pure insertions/deletions
                if !trimmedRaw.isEmpty, !trimmedFinal.isEmpty {
                    pairs.append((trimmedRaw, trimmedFinal))
                }
            }
        }

        return pairs
    }

    // MARK: - Helpers

    private func readLog() -> [CorrectionLogEntry] {
        guard let data = try? Data(contentsOf: fileURL),
              let text = String(data: data, encoding: .utf8) else { return [] }

        let decoder = JSONDecoder()
        return text.components(separatedBy: .newlines).compactMap { line in
            guard !line.isEmpty, let d = line.data(using: .utf8) else { return nil }
            return try? decoder.decode(CorrectionLogEntry.self, from: d)
        }
    }

    /// Remove punctuation (Chinese + English + whitespace normalization).
    private func stripPunctuation(_ text: String) -> String {
        // CJK punctuation range + fullwidth forms + standard punctuation
        var punctuation = CharacterSet.punctuationCharacters
        punctuation.formUnion(.symbols)
        punctuation.formUnion(.whitespacesAndNewlines)
        // CJK Symbols and Punctuation (U+3000-U+303F)
        punctuation.insert(charactersIn: Unicode.Scalar(0x3000)!...Unicode.Scalar(0x303F)!)
        // Fullwidth Forms (U+FF00-U+FF60)
        punctuation.insert(charactersIn: Unicode.Scalar(0xFF00)!...Unicode.Scalar(0xFF60)!)

        return text.unicodeScalars
            .filter { !punctuation.contains($0) }
            .map { String($0) }
            .joined()
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Standard LCS on character arrays.
    private func longestCommonSubsequence(_ a: [Character], _ b: [Character]) -> [Character] {
        let m = a.count, n = b.count
        guard m > 0, n > 0 else { return [] }

        // Build DP table
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in 1...m {
            for j in 1...n {
                if a[i - 1] == b[j - 1] {
                    dp[i][j] = dp[i - 1][j - 1] + 1
                } else {
                    dp[i][j] = max(dp[i - 1][j], dp[i][j - 1])
                }
            }
        }

        // Backtrack to get the subsequence
        var result: [Character] = []
        var i = m, j = n
        while i > 0, j > 0 {
            if a[i - 1] == b[j - 1] {
                result.append(a[i - 1])
                i -= 1; j -= 1
            } else if dp[i - 1][j] > dp[i][j - 1] {
                i -= 1
            } else {
                j -= 1
            }
        }
        return result.reversed()
    }
}
