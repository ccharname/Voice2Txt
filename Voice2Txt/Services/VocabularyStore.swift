import Foundation

/// Manages the structured vocabulary: load/save/merge/query.
/// Data lives in ~/Library/Application Support/Voice2Txt/.
final class VocabularyStore {
    static let shared = VocabularyStore()

    var entries: [VocabularyEntry] = []

    private let appSupportDir: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Voice2Txt", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    var vocabularyFileURL: URL { appSupportDir.appendingPathComponent("vocabulary.json") }
    var importsFileURL: URL { appSupportDir.appendingPathComponent("imports.json") }
    var correctionsFileURL: URL { appSupportDir.appendingPathComponent("corrections.jsonl") }

    private init() {}

    // MARK: - Load

    /// Load vocabulary from disk, merge imports, migrate legacy UserDefaults if needed.
    func load() {
        // 1. Load main vocabulary.json
        if let data = try? Data(contentsOf: vocabularyFileURL),
           let stored = try? JSONDecoder().decode([VocabularyEntry].self, from: data) {
            entries = stored
        }

        // 2. Migrate legacy UserDefaults (one-time)
        if entries.isEmpty {
            migrateLegacyVocabulary()
        }

        // 3. Merge imports.json if present
        mergeImports()
    }

    // MARK: - Save

    func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(entries) else { return }
        try? data.write(to: vocabularyFileURL, options: .atomic)
    }

    // MARK: - Query

    /// All terms as a flat string array (for ElevenLabs keyterms / Apple contextualStrings).
    func allTerms() -> [String] {
        entries.map(\.term)
    }

    /// Top-N terms by hitCount, used for ASR contextualStrings biasing. Apple
    /// reports diminishing returns past ~50 terms, so we cull aggressively.
    func topTerms(limit: Int = 50) -> [String] {
        entries
            .sorted { $0.hitCount > $1.hitCount }
            .prefix(limit)
            .map(\.term)
    }

    /// Build the enhanced prompt section with error mappings.
    func promptSection() -> String {
        guard !entries.isEmpty else { return "" }

        var lines: [String] = []
        for entry in entries {
            if entry.misheard.isEmpty {
                lines.append("- \(entry.term)")
            } else {
                let variants = entry.misheard.joined(separator: "、")
                lines.append("- \(entry.term)（常被误识为：\(variants)）")
            }
        }
        return "\n\n常用词汇及易错映射（优先使用正确写法）：\n" + lines.joined(separator: "\n")
    }

    // MARK: - Merge

    /// Merge a correction pair into the vocabulary. If the correct term exists, append the misheard variant.
    /// If it doesn't exist and hitCount >= threshold, create a new entry.
    func mergeCorrection(wrong: String, correct: String, threshold: Int = 3) {
        let today = Self.todayString()

        if let idx = entries.firstIndex(where: { $0.term == correct }) {
            entries[idx].hitCount += 1
            entries[idx].lastSeen = today
            if !entries[idx].misheard.contains(wrong) {
                entries[idx].misheard.append(wrong)
            }
        } else {
            // Term not in vocabulary yet — only promote if we've seen it enough times.
            // Caller (CorrectionLogger.analyzeOnStartup) handles frequency aggregation,
            // so when this is called the threshold is already met.
            let entry = VocabularyEntry(
                term: correct,
                misheard: [wrong],
                source: "auto",
                weight: 1.0,
                hitCount: 1,
                lastSeen: today
            )
            entries.append(entry)
        }
    }

    // MARK: - Private

    /// One-time migration from legacy UserDefaults plain-text vocabulary.
    private func migrateLegacyVocabulary() {
        let vocabString = UserDefaults.standard.string(forKey: "customVocabulary") ?? ""
        let terms = vocabString
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard !terms.isEmpty else { return }

        entries = terms.map { VocabularyEntry(term: $0, source: "default") }
        save()
        NSLog("[VocabularyStore] Migrated \(entries.count) terms from UserDefaults")
    }

    /// Merge imports.json into the main vocabulary.
    private func mergeImports() {
        guard let data = try? Data(contentsOf: importsFileURL),
              let imported = try? JSONDecoder().decode([VocabularyEntry].self, from: data) else {
            return
        }

        var existingTerms = Set(entries.map(\.term))
        var added = 0
        for entry in imported {
            if !existingTerms.contains(entry.term) {
                var e = entry
                e.source = "import"
                entries.append(e)
                existingTerms.insert(entry.term)
                added += 1
            }
        }

        if added > 0 {
            save()
            NSLog("[VocabularyStore] Merged \(added) imported terms")
        }
    }

    private static let todayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func todayString() -> String {
        todayFormatter.string(from: Date())
    }
}
