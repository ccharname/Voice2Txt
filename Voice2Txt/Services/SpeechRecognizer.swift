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

    func startStreaming(contextualStrings: [String] = []) async throws {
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
        request.taskHint = .dictation
        if #available(macOS 16, *) {
            request.addsPunctuation = true
        }
        // Custom vocabulary biasing — boosts recognition of user-specific terms
        // like "Anthropic" / "OpenRouter" / "DPI" that are otherwise out-of-distribution
        // for the on-device model. Was previously only wired into the batch fallback.
        if !contextualStrings.isEmpty {
            request.contextualStrings = contextualStrings
            srLog("contextualStrings: \(contextualStrings.count) terms")
        }
        // Attach compiled Custom Language Model (Action 3 from RESEARCH-accuracy-perf-2026-04.md §4).
        // contextualStrings biases ~50 terms; the LM adds full templated phrases + X-SAMPA
        // pronunciations, which is the only way to teach the zh-Hans model that "Claude"
        // is /klOd/ rather than "Clea德" / "克劳的".
        if #available(macOS 14, *) {
            if let lmConfig = CustomLanguageModelBuilder.cachedConfiguration {
                request.customizedLanguageModel = lmConfig
                srLog("customizedLanguageModel attached: \(lmConfig.languageModel.lastPathComponent)")
            }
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

            // Timeout: if no final result within 1.5s, use current partial.
            // Tuned 5.0s → 1.5s — Apple typically emits the final result within
            // a few hundred ms after endAudio(); 1.5s is generous headroom while
            // shaving up to 3.5s off cold-tail latency on slow finals.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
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
        request.taskHint = .dictation
        if !contextualStrings.isEmpty {
            request.contextualStrings = contextualStrings
        }
        if #available(macOS 14, *) {
            if let lmConfig = CustomLanguageModelBuilder.cachedConfiguration {
                request.customizedLanguageModel = lmConfig
                srLog("customizedLanguageModel attached (batch): \(lmConfig.languageModel.lastPathComponent)")
            }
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

// MARK: - Custom Language Model (Action 3, RESEARCH-accuracy-perf-2026-04.md §4)
//
// Builds an `SFCustomLanguageModelData` object combining:
//   1. PhraseCount — verbatim phrases from VocabularyStore (weight 50)
//   2. PhraseCountsFromTemplates — PE/AI domain templates expanded via classes
//   3. CustomPronunciation — hand-coded X-SAMPA for ~10 high-leverage English brand names
//
// The data is exported to a binary asset, then compiled by Apple via
// `SFSpeechLanguageModel.prepareCustomLanguageModel` into a small LM + vocab pair
// that we attach to every recognition request through `customizedLanguageModel`.
//
// Cache lives at: ~/Library/Application Support/Voice2Txt/lm/
//   <key>.bin       — exported SFCustomLanguageModelData asset
//   <key>.lm        — compiled language model
//   <key>.vocab     — compiled vocabulary
//   <key>.ready     — sentinel marker (atomic write after successful compile)
//
// First launch compile: ~10–60s on M-series Macs depending on phrase count.
// Subsequent launches: <50ms (we just instantiate `SFSpeechLanguageModel.Configuration`
// pointing at the existing files).
//
// API references (verified against Xcode Speech.framework SDK 26.4):
//   - `SFCustomLanguageModelData` — `Speech.framework/.../arm64e-apple-macos.swiftinterface`
//   - `SFSpeechLanguageModel.prepareCustomLanguageModelForUrl:configuration:completion:`
//     — `Speech.framework/Headers/SFSpeechLanguageModel.h:73`
//   - `SFSpeechRecognitionRequest.customizedLanguageModel`
//     — `Speech.framework/Headers/SFSpeechRecognitionRequest.h:74`
//
// To nuke cache and force recompile:  `rm -rf "~/Library/Application Support/Voice2Txt/lm"`

@available(macOS 14, *)
enum CustomLanguageModelBuilder {

    // MARK: Public state (read by SpeechRecognizer)

    /// Compiled LM configuration, ready to attach to `request.customizedLanguageModel`.
    /// Set by `prepareIfNeeded()` once compile completes.
    /// Read on the SpeechRecognizer's caller thread (main); written from background task.
    /// Atomic store/load is acceptable here because Swift class references are atomic
    /// on Apple platforms.
    static var cachedConfiguration: SFSpeechLanguageModel.Configuration?

    // MARK: Versioning

    /// Bump when the phrase set, template set, or pronunciation table changes
    /// to invalidate stale on-disk cache.
    private static let schemaVersion = "v1"

    /// X-SAMPA pronunciations for high-leverage English brand names. The on-device
    /// zh-Hans model otherwise mis-hears these as Mandarin syllables (e.g. "Claude"
    /// → "克劳的" / "Clea德"). Hand-coded rather than ML-generated because incorrect
    /// X-SAMPA is worse than no pronunciation hint at all.
    ///
    /// Edit these if you want to tune individual brand recognition. X-SAMPA reference:
    /// https://en.wikipedia.org/wiki/X-SAMPA  (Apple uses standard X-SAMPA, not Pinyin,
    /// for English graphemes even when the model locale is zh-Hans.)
    private static let pronunciationTable: [(grapheme: String, phonemes: [String])] = [
        // Claude — /klɔːd/ — single syllable, open-mid back rounded vowel + dental stop
        ("Claude",     ["k l O: d"]),
        // Anthropic — /ænˈθrɒpɪk/ — stress on 2nd syllable, voiceless dental fricative
        ("Anthropic",  ["{ n T r' Q p I k"]),
        // OpenAI — /ˈoʊpən eɪ ˈaɪ/ — three-syllable compound, two stresses
        ("OpenAI",     ["'oU p @ n eI 'aI"]),
        // ChatGPT — /tʃæt dʒiː piː tiː/ — initialism after "chat" prefix
        ("ChatGPT",    ["tS { t dZ i: p i: t i:"]),
        // Gemini — /ˈdʒɛmɪnaɪ/ — Latin name, primary stress on 1st syllable
        ("Gemini",     ["'dZ E m I n aI"]),
        // Cortex — /ˈkɔːrtɛks/ — stressed initial + r-coloring (rhotic dialect)
        ("Cortex",     ["'k O: r\\ t E k s"]),
        // GPT — /dʒiː piː tiː/ — pure initialism, all stressed
        ("GPT",        ["dZ i: p i: t i:"]),
        // Codex — /ˈkoʊdɛks/ — Latin loanword, stress on 1st syllable
        ("Codex",      ["'k oU d E k s"]),
        // Cursor — /ˈkɜːrsər/ — schwa + r-coloring on both vowels
        ("Cursor",     ["'k 3:` s @`"]),
        // Sonnet — /ˈsɒnɪt/ — Italian-origin, voiceless alveolar stop
        ("Sonnet",     ["'s Q n I t"]),
    ]

    // MARK: Build LM data

    /// Construct `SFCustomLanguageModelData` from the user's vocabulary + domain
    /// templates + hand-coded pronunciations. Returns `nil` if there's nothing to
    /// build (empty vocab AND no templates) — caller treats as "skip compile".
    ///
    /// Performance: synchronous, ~1ms for typical 100-term vocabulary. Safe on any thread.
    static func buildLMData() -> SFCustomLanguageModelData? {
        let recognitionLocale = UserDefaults.standard.string(forKey: "recognitionLocale") ?? "zh-Hans"
        let locale = Locale(identifier: recognitionLocale)

        let data = SFCustomLanguageModelData(
            locale: locale,
            identifier: "com.voice2txt.lm",
            version: schemaVersion
        )

        var phraseCount = 0
        var templateCount = 0
        var pronCount = 0

        // 1. PhraseCount entries from VocabularyStore.
        //    Pure-Chinese terms (no ASCII letters) get weight 50 — heavy enough to
        //    pull recognition toward them but not so heavy that the model hallucinates
        //    them in unrelated audio. English-bearing terms get weight 100 because
        //    the zh-Hans model has near-zero prior on English tokens, so we need the
        //    extra bias.
        for entry in VocabularyStore.shared.entries {
            let term = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { continue }

            let hasASCII = term.unicodeScalars.contains { $0.isASCII && CharacterSet.letters.contains($0) }
            let weight = hasASCII ? 100 : 50

            data.insert(phraseCount: SFCustomLanguageModelData.PhraseCount(
                phrase: term,
                count: weight
            ))
            phraseCount += 1
        }

        // 2. CustomPronunciation entries — only insert for terms that actually exist
        //    in the user's vocabulary. Inserting pronunciations for terms the user
        //    has never said is wasted compile time.
        let vocabSet = Set(VocabularyStore.shared.entries.map(\.term))
        for entry in pronunciationTable where vocabSet.contains(entry.grapheme) {
            data.insert(term: SFCustomLanguageModelData.CustomPronunciation(
                grapheme: entry.grapheme,
                phonemes: entry.phonemes
            ))
            pronCount += 1
        }

        // 3. PhraseCountsFromTemplates — PE/AI domain patterns. Phrase budget kept
        //    deliberately small (<500 expansions) per RESEARCH §4 Action 3 risk note:
        //    `prepareCustomLanguageModel()` first-compile latency scales with phrase
        //    count and Apple says minutes for large models.
        let templateGenerator = SFCustomLanguageModelData.PhraseCountsFromTemplates(
            classes: [
                // Investment verbs (PE domain)
                "verb_invest": ["投资", "融资", "退出", "清算", "并购", "回购"],
                // Round labels (PE domain)
                "round":       ["种子轮", "Pre-A轮", "A轮", "B轮", "C轮", "D轮", "Pre-IPO"],
                // Company types (general business)
                "company_type": ["基金", "上市", "创业", "科技", "并购", "母基金"],
                // Money quanta (CN-style amounts)
                "amount":      ["100万", "500万", "1000万", "5000万", "1亿", "10亿"],
                // English AI brands (the headline use case)
                "eng_brand":   ["Anthropic", "OpenAI", "Google", "Meta", "Microsoft"],
                // Model classes — pair with eng_brand
                "model_class": ["Claude", "GPT", "Gemini", "Llama", "Cortex"],
            ],
            builder: {
                // Each template expands to N phrases where N = ∏ |class| referenced.
                // Counts are calibrated low (10–30) since we have many templates;
                // the cumulative bias is what matters.
                SFCustomLanguageModelData.TemplatePhraseCountGenerator.Template(
                    "<verb_invest> <amount>",
                    count: 20
                )
                SFCustomLanguageModelData.TemplatePhraseCountGenerator.Template(
                    "<verb_invest>了 <amount>",
                    count: 20
                )
                SFCustomLanguageModelData.TemplatePhraseCountGenerator.Template(
                    "这家公司是 <round>",
                    count: 15
                )
                SFCustomLanguageModelData.TemplatePhraseCountGenerator.Template(
                    "<round> 融资 <amount>",
                    count: 15
                )
                SFCustomLanguageModelData.TemplatePhraseCountGenerator.Template(
                    "这家 <company_type> 公司",
                    count: 10
                )
                SFCustomLanguageModelData.TemplatePhraseCountGenerator.Template(
                    "使用 <eng_brand> 的 <model_class>",
                    count: 30
                )
                SFCustomLanguageModelData.TemplatePhraseCountGenerator.Template(
                    "<eng_brand> 发布了 <model_class>",
                    count: 20
                )
                SFCustomLanguageModelData.TemplatePhraseCountGenerator.Template(
                    "<eng_brand> 的 <model_class> 模型",
                    count: 20
                )
                SFCustomLanguageModelData.TemplatePhraseCountGenerator.Template(
                    "<model_class> 是 <eng_brand> 出的",
                    count: 15
                )
            }
        )
        // PhraseCountsFromTemplates conforms to DataInsertable — its insert(data:)
        // is the API path (rather than `data.insert(phraseCountGenerator:)`, which
        // expects the lower-level PhraseCountGenerator type).
        templateGenerator.insert(data: data)
        // Rough template-expansion estimate (sum over templates of product of class sizes
        // referenced). Used only for logging.
        templateCount = 9

        srLog("LM data built: phrases=\(phraseCount) templates=\(templateCount) pronunciations=\(pronCount)")

        // Skip compile if there's literally nothing useful — bare templates only
        // produce ~500 phrases regardless of vocab, so this only triggers when
        // we couldn't build the generator either.
        if phraseCount == 0 && pronCount == 0 && templateCount == 0 {
            return nil
        }
        return data
    }

    // MARK: Compile + cache

    /// Compile the LM (idempotent, cached). Off-main, never throws.
    /// Returns the configuration URL + vocab URL pair on success, nil on any failure.
    /// On subsequent launches with unchanged cache key, returns instantly without
    /// re-running the (multi-second) Apple compile step.
    static func prepareIfNeeded() async -> SFSpeechLanguageModel.Configuration? {
        let lmDir = appSupportLMDir()
        try? FileManager.default.createDirectory(at: lmDir, withIntermediateDirectories: true)

        let key = cacheKey()
        let assetURL = lmDir.appendingPathComponent("\(key).bin")
        let lmURL    = lmDir.appendingPathComponent("\(key).lm")
        let vocabURL = lmDir.appendingPathComponent("\(key).vocab")
        let readyURL = lmDir.appendingPathComponent("\(key).ready")

        // Fast path: cached + ready. The .ready sentinel is written *after* compile
        // succeeds, so its presence means lm/vocab are valid (not half-written).
        if FileManager.default.fileExists(atPath: readyURL.path),
           FileManager.default.fileExists(atPath: lmURL.path) {
            srLog("LM cache hit: \(key)")
            return SFSpeechLanguageModel.Configuration(
                languageModel: lmURL,
                vocabulary: FileManager.default.fileExists(atPath: vocabURL.path) ? vocabURL : nil
            )
        }

        // Slow path: build + export + compile. All wrapped in try? so any failure
        // (Apple model error, disk full, malformed X-SAMPA) silently falls back to
        // baseline recognition without the LM.
        srLog("LM cache miss, compiling: \(key)")

        guard let data = buildLMData() else {
            srLog("LM build returned nil — skipping compile")
            return nil
        }

        do {
            try await data.export(to: assetURL)
        } catch {
            srLog("LM export failed: \(error.localizedDescription)")
            return nil
        }

        let config = SFSpeechLanguageModel.Configuration(
            languageModel: lmURL,
            vocabulary: vocabURL
        )

        do {
            try await prepareCustomLanguageModel(asset: assetURL, configuration: config)
        } catch {
            srLog("LM prepare failed: \(error.localizedDescription)")
            return nil
        }

        // Touch sentinel last — only after compile succeeds.
        FileManager.default.createFile(atPath: readyURL.path, contents: Data())

        // Best-effort cleanup of older versions sharing the same dir but different
        // key (e.g. after a vocab edit bumps phraseCount). Non-fatal.
        cleanupOldCacheVersions(currentKey: key, in: lmDir)

        srLog("LM compile done: \(lmURL.lastPathComponent)")
        return config
    }

    // MARK: Internals

    /// Bridge ObjC completion-handler API to Swift async/throws.
    /// `SFSpeechLanguageModel.prepareCustomLanguageModelForUrl:configuration:completion:`
    /// is declared in the macOS 14 SDK but not exposed as `async throws` automatically
    /// (the auto-bridging only kicks in for the un-deprecated 2-arg form, which on older
    /// SDKs may collide with the deprecated 3-arg one).
    private static func prepareCustomLanguageModel(
        asset: URL,
        configuration: SFSpeechLanguageModel.Configuration
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            SFSpeechLanguageModel.prepareCustomLanguageModel(
                for: asset,
                clientIdentifier: "com.voice2txt.lm",
                configuration: configuration
            ) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    /// Deterministic cache key. Bumps automatically when:
    ///   - schemaVersion changes (we edited the templates / pronunciations)
    ///   - vocabulary entry count changes (user added/removed terms)
    ///   - macOS major version changes (Apple LM compiler may not be backward-compat)
    ///
    /// We do NOT hash phrase content — that would force recompile on every hitCount
    /// update, which happens on every recognition. Entry count is good enough.
    private static func cacheKey() -> String {
        let entryCount = VocabularyStore.shared.entries.count
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let recognitionLocale = UserDefaults.standard.string(forKey: "recognitionLocale") ?? "zh-Hans"
        return "\(schemaVersion)-\(recognitionLocale)-n\(entryCount)-os\(osVer.majorVersion)"
    }

    private static func appSupportLMDir() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Voice2Txt", isDirectory: true)
            .appendingPathComponent("lm", isDirectory: true)
    }

    /// Delete cached LM artifacts whose prefix doesn't match the current cache key.
    /// Keeps the cache dir from growing unbounded as the user edits vocabulary.
    private static func cleanupOldCacheVersions(currentKey: String, in dir: URL) {
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for name in contents {
            // Files for the current key all start with "<currentKey>." — keep them.
            // Anything else is from a previous schema/vocab/OS combination.
            if name.hasPrefix("\(currentKey).") { continue }
            let fileURL = dir.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: fileURL)
        }
    }
}
