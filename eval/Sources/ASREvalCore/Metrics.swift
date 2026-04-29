import Foundation

public enum Metrics {
    /// Levenshtein distance with O(min(m, n)) memory.
    /// Generic over any Equatable element so we can run it on Characters or words.
    public static func levenshtein<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }

        // Always iterate the longer sequence in the outer loop; inner row holds shorter.
        let (s, t) = a.count >= b.count ? (a, b) : (b, a)
        // s.count >= t.count
        var prev = Array(0...t.count)
        var curr = Array(repeating: 0, count: t.count + 1)

        for i in 1...s.count {
            curr[0] = i
            for j in 1...t.count {
                let cost = s[i - 1] == t[j - 1] ? 0 : 1
                curr[j] = min(
                    prev[j] + 1,        // deletion
                    curr[j - 1] + 1,    // insertion
                    prev[j - 1] + cost  // substitution
                )
            }
            swap(&prev, &curr)
        }
        return prev[t.count]
    }

    /// Character Error Rate. Whitespace stripped before counting.
    /// Returns 0 when reference is empty (no ground truth → caller should skip).
    public static func cer(reference: String, hypothesis: String) -> Double {
        let ref = stripWhitespace(reference)
        let hyp = stripWhitespace(hypothesis)
        guard !ref.isEmpty else { return 0 }
        let dist = levenshtein(Array(ref), Array(hyp))
        return Double(dist) / Double(ref.count)
    }

    /// Word Error Rate. Tokenizes by whitespace.
    /// For Chinese text without spaces this falls back to per-character tokens,
    /// so Chinese WER ≈ Chinese CER. (See README — this is intentional.)
    public static func wer(reference: String, hypothesis: String) -> Double {
        let refTokens = tokenize(reference)
        let hypTokens = tokenize(hypothesis)
        guard !refTokens.isEmpty else { return 0 }
        let dist = levenshtein(refTokens, hypTokens)
        return Double(dist) / Double(refTokens.count)
    }

    private static func stripWhitespace(_ s: String) -> String {
        s.unicodeScalars
            .filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
            .reduce(into: "") { $0.unicodeScalars.append($1) }
    }

    /// Tokenize text into a comparable [String] sequence.
    /// - If the text contains any whitespace, use whitespace-split tokens.
    /// - Otherwise (typical for Chinese), fall back to per-character tokens.
    private static func tokenize(_ s: String) -> [String] {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        let hasSpace = trimmed.unicodeScalars.contains { CharacterSet.whitespaces.contains($0) }
        if hasSpace {
            return trimmed.split { $0.isWhitespace }.map(String.init)
        } else {
            return trimmed.map { String($0) }
        }
    }

    /// Percentile (linear interpolation) over an unsorted array.
    /// Returns nil for empty input.
    public static func percentile(_ values: [Double], p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        if sorted.count == 1 { return sorted[0] }
        let rank = (p / 100.0) * Double(sorted.count - 1)
        let lo = Int(rank.rounded(.down))
        let hi = Int(rank.rounded(.up))
        if lo == hi { return sorted[lo] }
        let frac = rank - Double(lo)
        return sorted[lo] + (sorted[hi] - sorted[lo]) * frac
    }
}
