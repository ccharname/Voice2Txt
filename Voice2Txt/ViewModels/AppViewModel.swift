import SwiftUI
import Combine
import os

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
    private let debounceInterval: TimeInterval = 0.25

    /// Multi-signal segment boundary tracking
    private var lastTextChangeTime: CFAbsoluteTime = 0
    private var segmentStartTime: CFAbsoluteTime?

    /// Current ASR engine: "local" or "elevenlabs"
    private var asrEngine: String {
        UserDefaults.standard.string(forKey: "asrEngine") ?? "local"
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
            self.sherpaRecognizer.stopStreaming()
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
                        guard let self else { return }
                        guard let samples = self.sherpaRecognizer.resample(buffer: buffer) else { return }
                        if let text = self.sherpaRecognizer.feedSamples(samples) {
                            Task { @MainActor in
                                self.handlePartialResult(text)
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
                    try await speechRecognizer.startStreaming()
                    debugLog("speechRecognizer.startStreaming() succeeded")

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
                self.sherpaRecognizer.stopStreaming()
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
                    let processor = textProcessor
                    let task = Task<String, Never> {
                        var enhanced = segmentRaw
                        let stream = processor.processStream(rawText: segmentRaw)
                        for await chunk in stream {
                            enhanced = chunk
                        }
                        let trimmed = enhanced.trimmingCharacters(in: .whitespacesAndNewlines)
                        return trimmed.isEmpty ? segmentRaw : trimmed
                    }
                    segmentTasks.append((raw: segmentRaw, task: task))
                    debugLog("segment AI started (\(segmentTasks.count)): \(segmentRaw.count) chars")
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
            sherpaRecognizer.stopStreaming()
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
        debugLog("stopped recording, \(samples.count) samples (\(String(format: "%.1f", Double(samples.count) / sampleRate))s), streamed \(streamedCharCount) chars")
        SoundFeedback.recordingEnded()
        state = .processing

        Task {
            do {
                let aiEnabled = UserDefaults.standard.bool(forKey: "aiEnhancementEnabled")
                let committedPrefix = textInserter.committedText

                // ── P-1: Start AI with partial text immediately, before finishStreaming ──
                // This runs in parallel with finishStreaming, saving 1-3s when texts match.
                var earlyAITask: Task<String, Never>? = nil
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
                    let processor = textProcessor
                    earlyAITask = Task<String, Never> {
                        var enhanced = earlyText
                        let stream = processor.processStream(rawText: earlyText)
                        for await chunk in stream {
                            enhanced = chunk
                        }
                        let trimmed = enhanced.trimmingCharacters(in: .whitespacesAndNewlines)
                        return trimmed.isEmpty ? earlyText : trimmed
                    }
                    debugLog("P-1: early AI started with \(earlyText.count) chars (parallel with finishStreaming)")
                }

                // ── Get final text from ASR (runs in parallel with early AI) ──
                let rawText: String
                if asrEngine == "elevenlabs" {
                    rawText = try await transcribeWithElevenLabs()
                } else if asrEngine == "sherpa" {
                    // 2-pass sherpa-onnx: streaming result already shown, now get high-accuracy offline result
                    let streamingResult = sherpaRecognizer.finishStreaming()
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
                        var enhanced = lastSegRaw
                        let stream = textProcessor.processStream(rawText: lastSegRaw)
                        for await chunk in stream {
                            enhanced = chunk
                        }
                        let trimmed = enhanced.trimmingCharacters(in: .whitespacesAndNewlines)
                        lastSegResult = trimmed.isEmpty ? lastSegRaw : trimmed
                        debugLog("P-1 miss (segmented): redid AI for last segment")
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
                } else if p1Hit, let earlyTask = earlyAITask {
                    // ── Non-segmented P-1 hit: final matches partial — use early AI ──
                    finalText = await earlyTask.value
                    debugLog("P-1 hit: used early AI result (saved finishStreaming wait)")
                } else {
                    // ── Non-segmented P-1 miss: stream AI output progressively to cursor ──
                    earlyAITask?.cancel()
                    // Immediately erase raw ASR text; AI text will appear char-by-char (TTFT ~200ms)
                    if asrEngine != "elevenlabs" && streamedCharCount > 0 {
                        textInserter.eraseForAIStreaming()
                        didStreamOutput = true
                    }
                    var typed = ""
                    let stream = textProcessor.processStream(rawText: fullRawText)
                    for await chunk in stream {
                        textInserter.typeAIChunk(cumulative: chunk, typed: &typed)
                    }
                    finalText = typed.isEmpty ? fullRawText : typed
                    if finalText != fullRawText {
                        debugLog("AI enhanced (streamed to cursor): \(finalText)")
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
                sherpaRecognizer.stopStreaming()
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
        VocabularyStore.shared.allTerms()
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
