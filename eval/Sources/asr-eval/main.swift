import Foundation
import ArgumentParser
import ASREvalCore

@main
struct ASREval: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "asr-eval",
        abstract: "Compare ASR engines (sherpa, apple, elevenlabs, openai) on a fixed corpus.",
        subcommands: [Run.self],
        defaultSubcommand: Run.self
    )
}

struct Run: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Transcribe every clip in the corpus with each requested engine and report metrics."
    )

    @Option(help: "Comma-separated list of engines to run. Choices: sherpa, apple, elevenlabs, openai.")
    var engines: String = "sherpa,apple,elevenlabs,openai"

    @Option(help: "Corpus root directory (must contain audio/ and transcripts/). Relative paths resolve from the current working directory.")
    var corpus: String = "corpus"

    @Option(help: "Output directory for results.json + report.md.")
    var output: String = "output"

    @Option(help: "Optional cap on the number of clips processed (smoke runs).")
    var limit: Int?

    @Option(help: "Override path to sherpa-onnx models directory.")
    var modelsDir: String?

    func run() async throws {
        let fm = FileManager.default
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)

        let corpusURL = absolutize(corpus, against: cwd)
        let outputURL = absolutize(output, against: cwd)

        // Build engine instances. Skip with warning if API key env var missing.
        let names = engines.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }

        var engineList: [ASREngine] = []
        for name in names {
            switch name {
            case "sherpa":
                let sherpa = SherpaEngine(modelsDir: modelsDir)
                if !sherpa.modelsAvailable {
                    print("[warn] skipping sherpa: models not found. Run scripts/setup-models.sh first.")
                    continue
                }
                engineList.append(sherpa)
            case "apple":
                engineList.append(AppleSpeechEngine())
            case "elevenlabs":
                guard let key = ProcessInfo.processInfo.environment["ELEVENLABS_API_KEY"], !key.isEmpty else {
                    print("[warn] skipping elevenlabs: ELEVENLABS_API_KEY not set.")
                    continue
                }
                engineList.append(ElevenLabsEngine(apiKey: key))
            case "openai":
                guard let key = ProcessInfo.processInfo.environment["OPENAI_API_KEY"], !key.isEmpty else {
                    print("[warn] skipping openai: OPENAI_API_KEY not set.")
                    continue
                }
                engineList.append(OpenAIEngine(apiKey: key))
            default:
                print("[warn] unknown engine \"\(name)\" — ignored.")
            }
        }

        if engineList.isEmpty {
            print("[error] no engines available to run.")
            return
        }

        // Load corpus.
        let items: [CorpusItem]
        do {
            items = try CorpusLoader.load(root: corpusURL)
        } catch let e as CorpusLoadError {
            print("[info] \(e). Add WAV files under \(corpusURL.path)/audio and matching .txt files under transcripts/.")
            return
        }

        if items.isEmpty {
            print("[info] corpus directory \(corpusURL.path) is empty. Nothing to do.")
            return
        }

        let cappedItems: [CorpusItem]
        if let n = limit, n < items.count {
            cappedItems = Array(items.prefix(n))
            print("[info] --limit \(n) — running on first \(n) of \(items.count) clips.")
        } else {
            cappedItems = items
        }

        try fm.createDirectory(at: outputURL, withIntermediateDirectories: true)

        var rows: [Row] = []
        for engine in engineList {
            print("=== engine: \(engine.name) ===")
            for item in cappedItems {
                let label = "[\(engine.name)] \(item.id)"
                if item.referenceText.isEmpty {
                    print("\(label): no transcript file found, will skip CER/WER scoring.")
                }
                do {
                    let result = try await engine.transcribe(wav: item.audio)
                    let cer = item.referenceText.isEmpty
                        ? 0
                        : Metrics.cer(reference: item.referenceText, hypothesis: result.text)
                    let wer = item.referenceText.isEmpty
                        ? 0
                        : Metrics.wer(reference: item.referenceText, hypothesis: result.text)
                    let row = Row(
                        engine: engine.name,
                        itemId: item.id,
                        referenceText: item.referenceText,
                        hypothesisText: result.text,
                        cer: cer,
                        wer: wer,
                        firstTokenLatencyMS: result.firstTokenLatencyMS,
                        totalLatencyMS: result.totalLatencyMS,
                        costUSD: result.costUSD,
                        error: nil
                    )
                    rows.append(row)
                    print(String(format: "%@ — CER %.2f%% WER %.2f%% total %.0fms",
                                 label, cer * 100, wer * 100, result.totalLatencyMS))
                } catch {
                    let row = Row(
                        engine: engine.name,
                        itemId: item.id,
                        referenceText: item.referenceText,
                        hypothesisText: "",
                        cer: 0,
                        wer: 0,
                        firstTokenLatencyMS: nil,
                        totalLatencyMS: 0,
                        costUSD: nil,
                        error: String(describing: error)
                    )
                    rows.append(row)
                    print("\(label) — ERROR: \(error)")
                }
            }
        }

        let summaries = Reporter.summarize(rows: rows)
        let report = Report(generatedAt: Date(), rows: rows, summaries: summaries)

        let jsonURL = outputURL.appendingPathComponent("results.json")
        let mdURL = outputURL.appendingPathComponent("report.md")
        try Reporter.writeJSON(report, to: jsonURL)
        try Reporter.writeMarkdown(report, to: mdURL)

        print("\nReport summary:")
        for s in summaries {
            print(String(format: "  %-12s scored=%d errored=%d  CER=%@  total p50=%@ms",
                         s.engine,
                         s.itemsScored,
                         s.itemsErrored,
                         s.avgCER.map { String(format: "%.2f%%", $0 * 100) } ?? "-",
                         s.p50TotalMS.map { String(format: "%.0f", $0) } ?? "-"))
        }
        print("\nWrote: \(jsonURL.path)")
        print("Wrote: \(mdURL.path)")
    }

    private func absolutize(_ path: String, against base: URL) -> URL {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path)
        }
        return base.appendingPathComponent(path)
    }
}
