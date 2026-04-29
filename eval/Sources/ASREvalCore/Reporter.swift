import Foundation

/// Result for a single (engine, item) pair. Suitable for the rows in results.json.
public struct Row: Codable, Sendable {
    public let engine: String
    public let itemId: String
    public let referenceText: String
    public let hypothesisText: String
    public let cer: Double
    public let wer: Double
    public let firstTokenLatencyMS: Double?
    public let totalLatencyMS: Double
    public let costUSD: Double?
    public let error: String?

    public init(engine: String,
                itemId: String,
                referenceText: String,
                hypothesisText: String,
                cer: Double,
                wer: Double,
                firstTokenLatencyMS: Double?,
                totalLatencyMS: Double,
                costUSD: Double?,
                error: String?) {
        self.engine = engine
        self.itemId = itemId
        self.referenceText = referenceText
        self.hypothesisText = hypothesisText
        self.cer = cer
        self.wer = wer
        self.firstTokenLatencyMS = firstTokenLatencyMS
        self.totalLatencyMS = totalLatencyMS
        self.costUSD = costUSD
        self.error = error
    }
}

public struct EngineSummary: Codable, Sendable {
    public let engine: String
    public let itemsScored: Int
    public let itemsErrored: Int
    public let avgCER: Double?
    public let avgWER: Double?
    public let p50FirstTokenMS: Double?
    public let p95FirstTokenMS: Double?
    public let p50TotalMS: Double?
    public let p95TotalMS: Double?
    public let totalCostUSD: Double?

    public init(engine: String,
                itemsScored: Int,
                itemsErrored: Int,
                avgCER: Double?,
                avgWER: Double?,
                p50FirstTokenMS: Double?,
                p95FirstTokenMS: Double?,
                p50TotalMS: Double?,
                p95TotalMS: Double?,
                totalCostUSD: Double?) {
        self.engine = engine
        self.itemsScored = itemsScored
        self.itemsErrored = itemsErrored
        self.avgCER = avgCER
        self.avgWER = avgWER
        self.p50FirstTokenMS = p50FirstTokenMS
        self.p95FirstTokenMS = p95FirstTokenMS
        self.p50TotalMS = p50TotalMS
        self.p95TotalMS = p95TotalMS
        self.totalCostUSD = totalCostUSD
    }
}

public struct Report: Codable, Sendable {
    public let generatedAt: Date
    public let rows: [Row]
    public let summaries: [EngineSummary]

    public init(generatedAt: Date, rows: [Row], summaries: [EngineSummary]) {
        self.generatedAt = generatedAt
        self.rows = rows
        self.summaries = summaries
    }
}

public enum Reporter {
    public static func summarize(rows: [Row]) -> [EngineSummary] {
        let byEngine = Dictionary(grouping: rows, by: \.engine)
        return byEngine.keys.sorted().map { engine in
            let engineRows = byEngine[engine] ?? []
            let scored = engineRows.filter { $0.error == nil && !$0.referenceText.isEmpty }
            let errored = engineRows.filter { $0.error != nil }

            let cers = scored.map(\.cer)
            let wers = scored.map(\.wer)
            let firstTokens = scored.compactMap(\.firstTokenLatencyMS)
            let totals = scored.map(\.totalLatencyMS)
            let costs = scored.compactMap(\.costUSD)

            return EngineSummary(
                engine: engine,
                itemsScored: scored.count,
                itemsErrored: errored.count,
                avgCER: cers.isEmpty ? nil : cers.reduce(0, +) / Double(cers.count),
                avgWER: wers.isEmpty ? nil : wers.reduce(0, +) / Double(wers.count),
                p50FirstTokenMS: Metrics.percentile(firstTokens, p: 50),
                p95FirstTokenMS: Metrics.percentile(firstTokens, p: 95),
                p50TotalMS: Metrics.percentile(totals, p: 50),
                p95TotalMS: Metrics.percentile(totals, p: 95),
                totalCostUSD: costs.isEmpty ? nil : costs.reduce(0, +)
            )
        }
    }

    public static func writeJSON(_ report: Report, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(report)
        try data.write(to: url, options: .atomic)
    }

    public static func writeMarkdown(_ report: Report, to url: URL) throws {
        var md = "# ASR Evaluation Report\n\n"
        let formatter = ISO8601DateFormatter()
        md += "Generated: \(formatter.string(from: report.generatedAt))\n\n"

        md += "## Summary\n\n"
        md += "| Engine | Scored | Errored | Avg CER | Avg WER | p50 first-token (ms) | p95 first-token (ms) | p50 total (ms) | p95 total (ms) | Total cost (USD) |\n"
        md += "|--------|--------|---------|---------|---------|----------------------|----------------------|----------------|----------------|------------------|\n"
        for s in report.summaries {
            md += "| \(s.engine) "
            md += "| \(s.itemsScored) "
            md += "| \(s.itemsErrored) "
            md += "| \(format(s.avgCER, percent: true)) "
            md += "| \(format(s.avgWER, percent: true)) "
            md += "| \(format(s.p50FirstTokenMS)) "
            md += "| \(format(s.p95FirstTokenMS)) "
            md += "| \(format(s.p50TotalMS)) "
            md += "| \(format(s.p95TotalMS)) "
            md += "| \(format(s.totalCostUSD, currency: true)) |\n"
        }

        md += "\n## Per-item rows\n\n"
        md += "| Engine | Item | CER | WER | First-token (ms) | Total (ms) | Cost (USD) | Error |\n"
        md += "|--------|------|-----|-----|------------------|------------|------------|-------|\n"
        for r in report.rows {
            md += "| \(r.engine) "
            md += "| \(r.itemId) "
            md += "| \(format(r.cer, percent: true)) "
            md += "| \(format(r.wer, percent: true)) "
            md += "| \(format(r.firstTokenLatencyMS)) "
            md += "| \(format(r.totalLatencyMS)) "
            md += "| \(format(r.costUSD, currency: true)) "
            md += "| \(r.error ?? "") |\n"
        }

        try md.data(using: .utf8)!.write(to: url, options: .atomic)
    }

    private static func format(_ value: Double?, percent: Bool = false, currency: Bool = false) -> String {
        guard let v = value else { return "-" }
        if percent {
            return String(format: "%.2f%%", v * 100)
        }
        if currency {
            return String(format: "$%.4f", v)
        }
        return String(format: "%.1f", v)
    }
}
