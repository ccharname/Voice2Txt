import SwiftUI
import Combine
import os
import Speech
import AVFoundation

private let logger = Logger(subsystem: "com.zhengma.Voice2Txt", category: "App")

private let debugLogFile: URL = {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Voice2Txt", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("debug.log")
}()

private let debugLogDateFormatter: ISO8601DateFormatter = ISO8601DateFormatter()

private func debugLog(_ msg: String) {
    NSLog("[Voice2Txt] %@", msg)
    logger.warning("\(msg)")
    let timestamp = debugLogDateFormatter.string(from: Date())
    let line = "[\(timestamp)] \(msg)\n"
    if let data = line.data(using: .utf8) {
        if FileManager.default.fileExists(atPath: debugLogFile.path) {
            if let handle = try? FileHandle(forWritingTo: debugLogFile) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            }
        } else {
            try? data.write(to: debugLogFile)
        }
    }
}

@MainActor
final class AppViewModel: ObservableObject {
    @Published var state: RecordingState = .idle
    @Published var lastTranscription: String = ""
    @Published var recentTranscriptions: [String] = []
    @Published var recordingDuration: TimeInterval = 0

    private var recordingTimer: Timer?

    let permissions = PermissionManager()

    private let audioRecorder = AudioRecorder()
    private var speechRecognizer = SpeechRecognizer()
    private let textInserter = TextInserter()
    private let textProcessor = TextProcessor()
    private let hotkeyManager = HotkeyManager()
    private let elevenLabsClient = ElevenLabsClient()
    private let sherpaRecognizer = SherpaRecognizer()

    /// Serial queue that runs sherpa-onnx resample/decode work off the AVAudioEngine
    /// audio-render thread. Audio tap copies samples and dispatches; this queue owns
    /// all calls into the streaming recognizer (acceptWaveform/decode/finishStreaming/
    /// stopStreaming) so the C library sees a single producer/consumer.
    private let sherpaASRQueue = DispatchQueue(label: "com.zhengma.Voice2Txt.sherpa", qos: .userInitiated)

    private let maxRecentCount = 10
    private var startTask: Task<Void, Never>?

    /// Background AI tasks for completed segments (processed during recording)
    private var segmentTasks: [(raw: String, task: Task<String, Never>)] = []

    // MARK: - Streaming input state

    /// The latest partial text from ASR (for final comparison)
    private var lastPartialText: String = ""

    /// Debounce
    private var lastPartialUpdate: CFAbsoluteTime = 0
    private var pendingPartialText: String?
    private var debounceTask: Task<Void, Never>?
    private let debounceInterval: TimeInterval = 0.10

    /// Multi-signal segment boundary tracking
    private var lastTextChangeTime: CFAbsoluteTime = 0
    private var segmentStartTime: CFAbsoluteTime?

    /// Current ASR engine: "local" or "elevenlabs"
    private var asrEngine: String {
        UserDefaults.standard.string(forKey: "asrEngine") ?? "local"
    }

    // MARK: - Sherpa serial-queue gateways

    /// Drain pending feed work, then tear down the streaming recognizer on the
    /// serial ASR queue. Always use this instead of calling `stopStreaming()` directly
    /// while feed tasks may still be in flight.
    private func stopSherpaStreamingSync() {
        sherpaASRQueue.sync {
            sherpaRecognizer.stopStreaming()
        }
    }

    /// Drain pending feed work, then run the offline `finishStreaming()` step on the
    /// serial ASR queue so all acceptWaveform/decode calls complete before we ask for
    /// the final committed text.
    private func finishSherpaStreamingSync() -> String {
        sherpaASRQueue.sync {
            sherpaRecognizer.finishStreaming()
        }
    }

    /// Language code for ElevenLabs (BCP-47 short form)
    private var elevenLabsLanguage: String {
        let locale = UserDefaults.standard.string(forKey: "recognitionLocale") ?? "zh-Hans"
        switch locale {
        case "zh-Hans", "zh-Hant": return "zh"
        case "en-US": return "en"
        case "ja": return "ja"
        case "ko": return "ko"
        default: return "zh"
        }
    }

    init() {
        debugLog("init() called")
        if let saved = UserDefaults.standard.stringArray(forKey: "recentTranscriptions") {
            recentTranscriptions = saved
            if let first = saved.first {
                lastTranscription = first
            }
        }
        DispatchQueue.main.async { [weak self] in
            self?.setup()
        }
    }

    func setup() {
        debugLog("setup() called")
        permissions.checkAll()

        Task {
            if !permissions.microphoneGranted {
                await permissions.requestMicrophone()
                debugLog("mic permission after request: \(self.permissions.microphoneGranted)")
            }
            if !permissions.speechGranted {
                await permissions.requestSpeech()
                debugLog("speech permission after request: \(self.permissions.speechGranted)")
            }
        }

        // Pre-warm heavy framework loads (SFSpeechRecognizer + AVAudioEngine +
        // Groq TLS) off the critical path so the first hotkey press doesn't pay
        // the cold-load cost. Best-effort only — failures are silent.
        preWarm()

        // Custom Language Model: tested on 2026-04-29 with macOS 26.4 +
        // recognitionLocale=zh-Hans → `prepareCustomLanguageModel` returns
        // "Error reading asset language" (Apple's WWDC23 API doesn't accept
        // non-en locales for the LM asset). The data builder + cache machinery
        // remain in `CustomLanguageModelBuilder` for future re-enable, but we
        // gate the kickoff to en-only locales so we don't spam the log with
        // failures on every Chinese-locale launch.
        let lmEligibleLocales: Set<String> = ["en-US", "en-GB"]
        let currentLocale = UserDefaults.standard.string(forKey: "recognitionLocale") ?? "zh-Hans"
        if #available(macOS 14, *), lmEligibleLocales.contains(currentLocale) {
            Task.detached(priority: .background) {
                if let config = await CustomLanguageModelBuilder.prepareIfNeeded() {
                    CustomLanguageModelBuilder.cachedConfiguration = config
                    debugLog("custom LM ready: \(config.languageModel.lastPathComponent)")
                } else {
                    debugLog("custom LM unavailable (build/compile failed or skipped)")
                }
            }
        }

        // Use DispatchQueue.main (FIFO) instead of Task (not guaranteed FIFO)
        // to prevent rapid hotkey presses from desynchronizing start/stop. Fixes C-4.
        hotkeyManager.onKeyDown = { [weak self] in
            debugLog("onKeyDown callback")
            DispatchQueue.main.async { self?.startRecording() }
        }
        hotkeyManager.onKeyUp = { [weak self] in
            debugLog("onKeyUp callback")
            DispatchQueue.main.async { self?.stopRecordingAndProcess() }
        }

        permissions.onAccessibilityGranted = { [weak self] in
            guard let self else { return }
            debugLog("Accessibility granted — registering hotkey")
            self.hotkeyManager.register()
        }

        if !hotkeyManager.register() {
            debugLog("Hotkey registration failed — opening accessibility settings")
            permissions.openAccessibilitySettings()
            permissions.startAccessibilityPolling()
        }

        debugLog("setup() done, permissions: mic=\(self.permissions.microphoneGranted) speech=\(self.permissions.speechGranted) ax=\(self.permissions.accessibilityGranted)")
    }

    // MARK: - Pre-warm

    /// Best-effort pre-warm of heavy framework loads so the first hotkey press
    /// pays minimal cold-start cost. Each step is wrapped in `try?` — failures
    /// are silent and never block the main app flow.
    private func preWarm() {
        Task.detached(priority: .utility) {
            // 1. SFSpeechRecognizer — first instantiation lazy-loads the Speech
            //    framework + on-device model. Subsequent constructions are free.
            _ = SFSpeechRecognizer(locale: Locale(identifier: "zh-Hans"))

            // 2. AVAudioEngine — instantiating + touching inputNode is enough to
            //    load AudioToolbox; do NOT call start() — on a virgin engine with
            //    no graph wired, AVAudioEngine raises an Obj-C NSException
            //    ("inputNode != nullptr || outputNode != nullptr") that Swift
            //    try/catch cannot trap, crashing the app at launch.
            let engine = AVAudioEngine()
            _ = engine.inputNode
            do {
                if false { try engine.start() }  // intentional dead branch — kept for shape
                // Silent — pre-warm is best-effort.
            }

            debugLog("pre-warm: SFSpeechRecognizer + AVAudioEngine done")

            // 3. Groq HTTPS connection — TLS handshake + connection pool entry.
            //    No API key sent; just want the URLSession to keep the socket warm.
            let url = URL(string: "https://api.groq.com/openai/v1/models")!
            var req = URLRequest(url: url)
            req.httpMethod = "HEAD"
            req.timeoutInterval = 3
            _ = try? await URLSession.shared.data(for: req)
            debugLog("pre-warm: Groq TLS handshake done")
        }
    }

    // MARK: - Recording

    func startRecording() {
        debugLog("startRecording, state=\(String(describing: self.state)), engine=\(asrEngine)")

        guard state == .idle || state.isError else { return }
        state = .idle
        permissions.checkAccessibility()
        guard permissions.accessibilityGranted else {
            state = .error("需要辅助功能权限")
            resetToIdleAfterDelay()
            return
        }

        // Reset streaming state
        lastPartialText = ""
        pendingPartialText = nil
        debounceTask?.cancel()
        debounceTask = nil
        segmentTasks.forEach { $0.task.cancel() }
        segmentTasks = []
        lastTextChangeTime = 0
        segmentStartTime = nil

        // Begin streaming: captures cursor position + saves clipboard
        textInserter.beginStreaming()

        // Watchdog callback: audio device completely broken after retries
        audioRecorder.onAudioUnavailable = { [weak self] in
            guard let self else { return }
            debugLog("onAudioUnavailable: watchdog gave up, stopping recording")
            _ = self.audioRecorder.stopRecording()
            self.speechRecognizer.onPartialResult = nil
            self.stopSherpaStreamingSync()
            self.recordingTimer?.invalidate()
            self.recordingTimer = nil
            self.recordingDuration = 0
            self.textInserter.deleteStreamedText()
            self.textInserter.restoreClipboard()
            self.lastPartialText = ""
            self.segmentTasks.forEach { $0.task.cancel() }
            self.segmentTasks = []
            self.state = .error("音频设备不可用，请检查麦克风")
            SoundFeedback.error()
            self.resetToIdleAfterDelay()
        }

        startTask = Task {
            do {
                if asrEngine == "elevenlabs" {
                    try audioRecorder.startRecording()
                    state = .recording
                    SoundFeedback.recordingStarted()
                } else if asrEngine == "sherpa" {
                    debugLog("starting sherpa-onnx 2-pass ASR")
                    try audioRecorder.startRecording()
                    state = .recording
                    SoundFeedback.recordingStarted()

                    try sherpaRecognizer.startStreaming()

                    audioRecorder.setOnBufferAndFlush { [weak self] buffer in
                        // Audio render thread: copy samples out of the borrowed buffer
                        // (engine may reuse its memory after we return) and hand off to
                        // the serial ASR queue. No resample/decode on this thread.
                        guard let self else { return }
                        guard let channelData = buffer.floatChannelData else { return }
                        let frameCount = Int(buffer.frameLength)
                        guard frameCount > 0 else { return }
                        let samplesCopy = Array(UnsafeBufferPointer(start: channelData[0], count: frameCount))
                        let sourceRate = buffer.format.sampleRate
                        self.sherpaASRQueue.async { [weak self] in
                            guard let self else { return }
                            let resampled = self.sherpaRecognizer.resampleFloats(samplesCopy, sourceSampleRate: sourceRate)
                            if let text = self.sherpaRecognizer.feedSamples(resampled) {
                                Task { @MainActor in
                                    self.handlePartialResult(text)
                                }
                            }
                        }
                    }
                    debugLog("sherpa-onnx streaming started, audio callback connected")
                } else {
                    debugLog("starting audio engine first to minimize startup latency")
                    // Start audio engine immediately so capture begins ASAP.
                    // Buffers collected before onBuffer is set go into pendingBuffers.
                    try audioRecorder.startRecording()
                    debugLog("audioRecorder.startRecording() succeeded")

                    // Signal user NOW — audio is already capturing
                    state = .recording
                    SoundFeedback.recordingStarted()

                    // Set up ASR while audio is already running
                    speechRecognizer.onPartialResult = { [weak self] text in
                        debugLog("onPartialResult called: \"\(text)\" (len=\(text.count))")
                        Task { @MainActor in
                            self?.handlePartialResult(text)
                        }
                    }
                    let vocabTerms = customVocabularyTerms()
                    try await speechRecognizer.startStreaming(contextualStrings: vocabTerms)
                    debugLog("speechRecognizer.startStreaming() succeeded with \(vocabTerms.count) vocab terms")

                    // Atomically set callback + flush: prevents tap from bypassing pendingBuffers
                    audioRecorder.setOnBufferAndFlush { [weak self] buffer in
                        self?.speechRecognizer.appendBuffer(buffer)
                    }
                    debugLog("connected ASR callback and flushed pre-buffered audio")
                }
                recordingDuration = 0

                recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        self?.recordingDuration += 0.1
                    }
                }
            } catch {
                debugLog("startRecording failed: \(error.localizedDescription)")
                // Stop audio engine if it was already started before the error
                if audioRecorder.isRecording {
                    _ = audioRecorder.stopRecording()
                }
                self.textInserter.restoreClipboard()
                self.speechRecognizer.onPartialResult = nil
                self.stopSherpaStreamingSync()
                state = .error(error.localizedDescription)
                SoundFeedback.error()
                resetToIdleAfterDelay()
            }
        }
    }

    // MARK: - Streaming partial results to cursor

    private func handlePartialResult(_ newText: String) {
        debugLog("handlePartialResult: state=\(String(describing: state)), newText=\"\(newText)\"")
        guard state == .recording else {
            debugLog("handlePartialResult: SKIPPED — state is not .recording")
            return
        }

        pendingPartialText = newText
        debounceTask?.cancel()

        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - lastPartialUpdate

        if elapsed >= debounceInterval {
            applyPartialText(newText)
        } else {
            let remaining = debounceInterval - elapsed
            debounceTask = Task {
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                guard !Task.isCancelled else { return }
                if let pending = self.pendingPartialText {
                    self.applyPartialText(pending)
                }
            }
        }
    }

    /// Apply partial text with multi-signal segment boundary detection.
    /// Three signals: (1) ASR reset, (2) long pause >2s, (3) max duration 20s fallback.
    private func applyPartialText(_ newText: String) {
        pendingPartialText = nil
        let now = CFAbsoluteTimeGetCurrent()
        let oldText = lastPartialText

        // Track segment start
        if segmentStartTime == nil && !newText.isEmpty {
            segmentStartTime = now
        }

        // Multi-signal segment boundary detection
        if !oldText.isEmpty && oldText.count >= 4 {
            let isASRReset = newText.count * 3 < oldText.count
            let textChanged = newText != oldText
            let isPause = textChanged && lastTextChangeTime > 0 && (now - lastTextChangeTime) > 2.0
            let isMaxDuration = segmentStartTime.map { now - $0 > 20 } ?? false

            if isASRReset || isPause || isMaxDuration {
                let reason = isASRReset ? "reset" : isPause ? "pause(\(String(format: "%.1f", now - lastTextChangeTime))s)" : "maxDuration"
                debugLog("segment boundary (\(reason)): committing \(oldText.count) chars, new segment=\"\(newText)\"")

                // Start background AI for this completed segment
                let segmentRaw = oldText
                if UserDefaults.standard.bool(forKey: "aiEnhancementEnabled") {
                    let det = DeterministicPostProcessor.process(segmentRaw, vocabulary: VocabularyStore.shared.entries)
                    if det.canSkipLLM {
                        // Skip LLM entirely — deterministic pass already produced the
                        // "clean enough" result for a short pure-Chinese segment.
                        let result = det.text
                        let task = Task<String, Never> { result }
                        segmentTasks.append((raw: segmentRaw, task: task))
                        debugLog("deterministic skip: \(segmentRaw.count) chars, no LLM call (segment)")
                    } else {
                        let processor = textProcessor
                        let llmInput = det.changed ? det.text : segmentRaw
                        let task = Task<String, Never> {
                            var enhanced = llmInput
                            let stream = processor.processStream(rawText: llmInput)
                            for await chunk in stream {
                                enhanced = chunk
                            }
                            let trimmed = enhanced.trimmingCharacters(in: .whitespacesAndNewlines)
                            return trimmed.isEmpty ? llmInput : trimmed
                        }
                        segmentTasks.append((raw: segmentRaw, task: task))
                        debugLog("segment AI started (\(segmentTasks.count)): \(segmentRaw.count) chars" + (det.changed ? " (det pre-cleaned)" : ""))
                    }
                }

                // ASR reset: new segment has fresh text, must reset ASR baseline
                // Pause/maxDuration: ASR text continues, must NOT reset (prevents double-paste)
                textInserter.commitStreamedText(resetASR: isASRReset)
                lastPartialText = ""
                segmentStartTime = now  // Reset for new segment
            }
        }

        // Track text change time
        if newText != oldText {
            lastTextChangeTime = now
        }

        debugLog("applyPartialText: \"\(newText)\" (len=\(newText.count))")

        textInserter.streamUpdate(newText)
        lastPartialText = newText

        // Set debounce reference AFTER the operation completes (usleep inside streamUpdate).
        // This ensures a true minimum gap between operations for the target app to process.
        lastPartialUpdate = CFAbsoluteTimeGetCurrent()
    }

    // MARK: - Stop & Process

    func stopRecordingAndProcess() {
        if let task = startTask {
            startTask = nil
            Task {
                await task.value
                performStopAndProcess()
            }
            return
        }
        performStopAndProcess()
    }

    private func performStopAndProcess() {
        guard state == .recording else {
            debugLog("stopRecordingAndProcess: not recording, state=\(String(describing: state))")
            return
        }
        startTask = nil
        debounceTask?.cancel()
        debounceTask = nil

        // Flush any pending partial text
        if let pending = pendingPartialText {
            applyPartialText(pending)
        }

        // P-1: Capture partial text BEFORE clearing state — used to start AI early
        let earlyPartial = lastPartialText

        // Short press protection: < 0.5s → cancel and clean up
        let duration = audioRecorder.recordedDuration
        if duration < 0.5 {
            debugLog("recording too short (\(String(format: "%.2f", duration))s), discarding")
            _ = audioRecorder.stopRecording()
            speechRecognizer.onPartialResult = nil
            stopSherpaStreamingSync()
            recordingTimer?.invalidate()
            recordingTimer = nil
            recordingDuration = 0
            textInserter.deleteStreamedText()
            textInserter.restoreClipboard()
            lastPartialText = ""
            segmentTasks.forEach { $0.task.cancel() }
            segmentTasks = []
            state = .idle
            return
        }

        recordingTimer?.invalidate()
        recordingTimer = nil
        recordingDuration = 0

        let samples = audioRecorder.stopRecording()
        speechRecognizer.onPartialResult = nil
        let sampleRate = audioRecorder.recordingSampleRate
        let streamedCharCount = textInserter.endStreaming()

        // RMS energy + peak amplitude — distinguishes "mic captured nothing" from
        // "mic captured fine but ASR ignored it". Anything below ~0.001 RMS is
        // effectively silence; healthy speech sits at 0.02–0.2.
        var sumSquares: Double = 0
        var peak: Float = 0
        for s in samples {
            sumSquares += Double(s) * Double(s)
            let abs = s < 0 ? -s : s
            if abs > peak { peak = abs }
        }
        let rms = samples.isEmpty ? 0 : sqrt(sumSquares / Double(samples.count))
        debugLog("stopped recording, \(samples.count) samples (\(String(format: "%.1f", Double(samples.count) / sampleRate))s), sr=\(Int(sampleRate)) rms=\(String(format: "%.5f", rms)) peak=\(String(format: "%.3f", peak)), streamed \(streamedCharCount) chars")
        SoundFeedback.recordingEnded()
        state = .processing

        Task {
            do {
                let aiEnabled = UserDefaults.standard.bool(forKey: "aiEnhancementEnabled")
                let committedPrefix = textInserter.committedText

                // ── P-1: Start AI with partial text immediately, before finishStreaming ──
                // This runs in parallel with finishStreaming, saving 1-3s when texts match.
                // We expose AI chunks through `earlyAIChunks` so the P-1 hit path can pipe
                // them straight to the cursor as they arrive (visual: AI editing the
                // streamed preview chunk-by-chunk, instead of one bulk overwrite).
                var earlyAITask: Task<String, Never>? = nil
                var earlyAIChunks: AsyncStream<String>? = nil
                if aiEnabled && !earlyPartial.isEmpty && asrEngine != "elevenlabs" {
                    let earlyText: String
                    if segmentTasks.isEmpty {
                        // Non-segmented: AI processes full text (committed + current partial)
                        earlyText = committedPrefix.isEmpty ? earlyPartial : committedPrefix + earlyPartial
                    } else {
                        // Segmented: AI only processes last segment (earlier ones already in flight)
                        // For pause/maxDuration boundaries (resetASR=false), earlyPartial includes
                        // committed text since ASR wasn't reset — strip overlap to avoid duplication.
                        if !committedPrefix.isEmpty && earlyPartial.hasPrefix(committedPrefix) {
                            earlyText = String(earlyPartial.dropFirst(committedPrefix.count))
                        } else {
                            earlyText = earlyPartial
                        }
                    }
                    // Deterministic pre-pass on the head-start text. If we'd skip
                    // the LLM anyway, don't start `earlyAITask` — final stage will
                    // re-run det on the authoritative ASR text and use det.text
                    // directly. If det modified anything, feed the cleaned text to
                    // the LLM so it sees less work.
                    let detEarly = DeterministicPostProcessor.process(earlyText, vocabulary: VocabularyStore.shared.entries)
                    if detEarly.canSkipLLM {
                        debugLog("deterministic skip: \(earlyText.count) chars, no LLM call (early-AI)")
                    } else {
                        let processor = textProcessor
                        let llmInput = detEarly.changed ? detEarly.text : earlyText
                        let (stream, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .unbounded)
                        earlyAIChunks = stream
                        earlyAITask = Task<String, Never> {
                            var enhanced = llmInput
                            let upstream = processor.processStream(rawText: llmInput)
                            for await chunk in upstream {
                                enhanced = chunk
                                continuation.yield(chunk)
                            }
                            continuation.finish()
                            let trimmed = enhanced.trimmingCharacters(in: .whitespacesAndNewlines)
                            return trimmed.isEmpty ? llmInput : trimmed
                        }
                        debugLog("P-1: early AI started with \(llmInput.count) chars (parallel with finishStreaming)" + (detEarly.changed ? " (det pre-cleaned)" : ""))
                    }
                }

                // ── Get final text from ASR (runs in parallel with early AI) ──
                let rawText: String
                if asrEngine == "elevenlabs" {
                    rawText = try await transcribeWithElevenLabs()
                } else if asrEngine == "sherpa" {
                    // 2-pass sherpa-onnx: drain the serial ASR queue so all in-flight
                    // feed work completes before finishStreaming computes the final
                    // streaming result. Pass 1's text was already streamed to cursor.
                    let streamingResult = finishSherpaStreamingSync()
                    debugLog("sherpa Pass 1 (streaming): \"\(streamingResult)\"")

                    // Pass 2: SenseVoice offline — resample full audio to 16kHz
                    let resampled16k = sherpaRecognizer.resampleRaw(samples, from: sampleRate)
                    let offlineResult = sherpaRecognizer.transcribeOffline(resampled16k)
                    debugLog("sherpa Pass 2 (offline): \"\(offlineResult)\"")

                    rawText = offlineResult.isEmpty ? streamingResult : offlineResult
                } else {
                    do {
                        rawText = try await speechRecognizer.finishStreaming()
                    } catch {
                        debugLog("streaming ASR failed (\(error.localizedDescription)), falling back to batch")
                        earlyAITask?.cancel()
                        earlyAITask = nil
                        let vocabTerms = customVocabularyTerms()
                        rawText = try await speechRecognizer.transcribe(samples: samples, sampleRate: sampleRate, contextualStrings: vocabTerms)
                    }
                }
                // For pause/maxDuration boundaries (resetASR=false), ASR accumulates
                // from the start — rawText includes committed prefix, causing duplication.
                // Strip overlap so lastSegmentRaw represents only the last segment's content.
                let lastSegmentRaw: String
                if !committedPrefix.isEmpty && rawText.hasPrefix(committedPrefix) {
                    lastSegmentRaw = String(rawText.dropFirst(committedPrefix.count))
                } else {
                    lastSegmentRaw = rawText
                }
                let fullRawText = committedPrefix + lastSegmentRaw
                debugLog("transcribed: \(rawText)" + (committedPrefix.isEmpty ? "" : " (with committed prefix: \(committedPrefix.count) chars, lastSeg: \(lastSegmentRaw.count) chars, full: \(fullRawText.count) chars)"))

                // ── No AI path ──
                if !aiEnabled {
                    earlyAITask?.cancel()
                    if asrEngine == "elevenlabs" {
                        try await textInserter.insert(fullRawText)
                    } else {
                        // Compare with what's currently at cursor to skip unnecessary replacement
                        let earlyFull = (!committedPrefix.isEmpty && earlyPartial.hasPrefix(committedPrefix))
                            ? earlyPartial : committedPrefix + earlyPartial
                        guard fullRawText != earlyFull else {
                            textInserter.restoreClipboard()
                            lastPartialText = ""
                            CorrectionLogger.shared.log(raw: fullRawText, final: fullRawText)
                            saveTranscription(fullRawText)
                            state = .idle
                            return
                        }
                        textInserter.replaceStreamedText(with: fullRawText)
                    }
                    textInserter.restoreClipboard()
                    lastPartialText = ""

                    CorrectionLogger.shared.log(raw: fullRawText, final: fullRawText)
                    saveTranscription(fullRawText)
                    state = .idle
                    return
                }

                // ── AI enhancement ──
                state = .enhancing
                let finalText: String
                var didStreamOutput = false

                // P-1: Check if finishStreaming result matches early partial
                let earlyFullText: String
                if segmentTasks.isEmpty {
                    earlyFullText = committedPrefix.isEmpty ? earlyPartial : committedPrefix + earlyPartial
                } else {
                    if !committedPrefix.isEmpty && earlyPartial.hasPrefix(committedPrefix) {
                        earlyFullText = String(earlyPartial.dropFirst(committedPrefix.count))
                    } else {
                        earlyFullText = earlyPartial
                    }
                }
                let finalMatchText: String = segmentTasks.isEmpty ? fullRawText : lastSegmentRaw
                let p1Hit = earlyAITask != nil && finalMatchText == earlyFullText

                if !segmentTasks.isEmpty {
                    // ── Segmented path ──
                    let lastSegResult: String
                    if p1Hit, let earlyTask = earlyAITask {
                        // P-1 hit: last segment partial matches final — use early AI
                        lastSegResult = await earlyTask.value
                        debugLog("P-1 hit (segmented): used early AI for last segment")
                    } else {
                        // P-1 miss: redo AI for last segment with correct text
                        earlyAITask?.cancel()
                        let lastSegRaw = lastSegmentRaw
                        let detSeg = DeterministicPostProcessor.process(lastSegRaw, vocabulary: VocabularyStore.shared.entries)
                        if detSeg.canSkipLLM {
                            lastSegResult = detSeg.text
                            debugLog("deterministic skip: \(lastSegRaw.count) chars, no LLM call (segmented P-1 miss)")
                        } else {
                            let llmInput = detSeg.changed ? detSeg.text : lastSegRaw
                            var enhanced = llmInput
                            let stream = textProcessor.processStream(rawText: llmInput)
                            for await chunk in stream {
                                enhanced = chunk
                            }
                            let trimmed = enhanced.trimmingCharacters(in: .whitespacesAndNewlines)
                            lastSegResult = trimmed.isEmpty ? llmInput : trimmed
                            debugLog("P-1 miss (segmented): redid AI for last segment" + (detSeg.changed ? " (det pre-cleaned)" : ""))
                        }
                    }

                    // Collect pre-processed segment results (should be done or nearly done)
                    var parts: [String] = []
                    for seg in self.segmentTasks {
                        let result = await seg.task.value
                        parts.append(result)
                    }
                    parts.append(lastSegResult)
                    finalText = parts.joined()
                    debugLog("segmented AI: \(self.segmentTasks.count) pre-processed + 1 last → \(finalText.count) chars")
                    self.segmentTasks = []

                    // Apply finalText as a diff against the streamed preview (instead of
                    // erase-then-paste in the trailing replaceStreamedText). LCP-based
                    // typeAIChunk keeps the matching prefix in place — usually most of
                    // the early committed segments survive AI cleanup unchanged.
                    if asrEngine != "elevenlabs" && streamedCharCount > 0 {
                        var typed = textInserter.snapshotOnScreen()
                        textInserter.typeAIChunk(cumulative: finalText, typed: &typed)
                        textInserter.reconcileAfterAIStreaming(finalText)
                        didStreamOutput = true
                    }
                } else if p1Hit, let earlyTask = earlyAITask {
                    // ── Non-segmented P-1 hit: final matches partial — pipe AI chunks
                    // straight to the cursor as they stream in. Each chunk is diffed
                    // against what's already on screen (LCP-based) so the visible
                    // preview is *edited* rather than wiped and re-pasted.
                    if asrEngine != "elevenlabs" && streamedCharCount > 0,
                       let stream = earlyAIChunks {
                        var typed = textInserter.snapshotOnScreen()
                        for await chunk in stream {
                            textInserter.typeAIChunk(cumulative: chunk, typed: &typed)
                        }
                        finalText = await earlyTask.value
                        // Reconcile to the trimmed/final value in case it differs from
                        // the last yielded chunk by trailing whitespace.
                        if finalText != typed {
                            textInserter.typeAIChunk(cumulative: finalText, typed: &typed)
                        }
                        textInserter.reconcileAfterAIStreaming(finalText)
                        didStreamOutput = true
                        debugLog("P-1 hit (chunk-streamed): \(finalText)")
                    } else {
                        finalText = await earlyTask.value
                        debugLog("P-1 hit: used early AI result (saved finishStreaming wait)")
                    }
                } else {
                    // ── Non-segmented P-1 miss: stream AI output as a *diff* over what's
                    // already on screen. We seed `typed` with the current cursor content,
                    // so typeAIChunk only types/backspaces the changed suffix instead of
                    // erasing the whole streamed preview and re-typing from scratch.
                    earlyAITask?.cancel()
                    var typed: String
                    if asrEngine != "elevenlabs" && streamedCharCount > 0 {
                        typed = textInserter.snapshotOnScreen()
                        didStreamOutput = true
                    } else {
                        typed = ""
                    }
                    let detFull = DeterministicPostProcessor.process(fullRawText, vocabulary: VocabularyStore.shared.entries)
                    if detFull.canSkipLLM {
                        // Skip the LLM entirely — type det.text in one chunk so the
                        // diff/replace logic below still runs against the streamed
                        // preview without invoking the LLM.
                        textInserter.typeAIChunk(cumulative: detFull.text, typed: &typed)
                        finalText = typed.isEmpty ? detFull.text : typed
                        if didStreamOutput {
                            textInserter.reconcileAfterAIStreaming(finalText)
                        }
                        debugLog("deterministic skip: \(fullRawText.count) chars, no LLM call (non-segmented P-1 miss)")
                    } else {
                        let llmInput = detFull.changed ? detFull.text : fullRawText
                        let stream = textProcessor.processStream(rawText: llmInput)
                        for await chunk in stream {
                            textInserter.typeAIChunk(cumulative: chunk, typed: &typed)
                        }
                        finalText = typed.isEmpty ? llmInput : typed
                        if didStreamOutput {
                            textInserter.reconcileAfterAIStreaming(finalText)
                        }
                        if finalText != fullRawText {
                            debugLog("AI enhanced (streamed to cursor, diff replace): \(finalText)" + (detFull.changed ? " (det pre-cleaned)" : ""))
                        }
                    }
                }

                // Replace all text at cursor — skip if already streamed directly to cursor
                if !didStreamOutput {
                    if asrEngine != "elevenlabs" && streamedCharCount > 0 {
                        textInserter.replaceStreamedText(with: finalText)
                    } else {
                        try await textInserter.insert(finalText)
                    }
                }

                CorrectionLogger.shared.log(raw: rawText, final: finalText)

                state = .inserting
                debugLog("inserted text")
                textInserter.restoreClipboard()
                lastPartialText = ""
                saveTranscription(finalText)
                state = .idle
            } catch {
                debugLog("error: \(error.localizedDescription)")
                textInserter.restoreClipboard()
                lastPartialText = ""
                stopSherpaStreamingSync()
                segmentTasks.forEach { $0.task.cancel() }
                segmentTasks = []
                state = .error(error.localizedDescription)
                SoundFeedback.error()
                resetToIdleAfterDelay()
            }
        }
    }

    private func saveTranscription(_ text: String) {
        lastTranscription = text
        recentTranscriptions.insert(text, at: 0)
        if recentTranscriptions.count > maxRecentCount {
            recentTranscriptions.removeLast()
        }
        UserDefaults.standard.set(recentTranscriptions, forKey: "recentTranscriptions")
    }

    func updateLocale(_ locale: Locale) {
        speechRecognizer = speechRecognizer.updateLocale(locale)
    }

    // MARK: - Vocabulary

    private func customVocabularyTerms() -> [String] {
        // Cull to top-50 by hitCount — Apple's contextualStrings shows diminishing
        // returns past ~50 terms, and the on-device model gets fuzzier as the
        // bias list grows. Streaming path only; ElevenLabs keyterms and the
        // batch-fallback path still use allTerms().
        VocabularyStore.shared.topTerms(limit: 50)
    }

    // MARK: - ElevenLabs transcription

    private func transcribeWithElevenLabs() async throws -> String {
        guard let wavData = audioRecorder.samplesAsWAVData() else {
            throw SpeechRecognizerError.noAudio
        }

        guard let apiKey = KeychainService.shared.fetch(service: "elevenlabs-api-key"),
              !apiKey.isEmpty else {
            throw ElevenLabsError.apiError(401, "未配置 ElevenLabs API Key")
        }

        return try await elevenLabsClient.transcribe(
            wavData: wavData,
            apiKey: apiKey,
            languageCode: elevenLabsLanguage,
            keyterms: customVocabularyTerms()
        )
    }

    private func resetToIdleAfterDelay() {
        let delay: UInt64 = if case .error(let msg) = state,
            (msg.contains("未识别") || msg.contains("没有录到")) {
            1_500_000_000
        } else {
            3_000_000_000
        }
        Task {
            try? await Task.sleep(nanoseconds: delay)
            if case .error = state {
                state = .idle
            }
        }
    }
}
