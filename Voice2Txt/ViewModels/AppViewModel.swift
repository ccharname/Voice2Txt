import SwiftUI
import Combine
import os

private let logger = Logger(subsystem: "com.zhengma.Voice2Txt", category: "App")

private func debugLog(_ msg: String) {
    NSLog("[Voice2Txt] %@", msg)
    logger.warning("\(msg)")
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

    /// Floating preview panel for real-time transcription display
    private lazy var floatingPanel = FloatingPreviewPanel()

    private let maxRecentCount = 10
    private var startTask: Task<Void, Never>?

    /// Current ASR engine: "local" or "elevenlabs"
    private var asrEngine: String {
        UserDefaults.standard.string(forKey: "asrEngine") ?? "local"
    }

    /// Language code for ElevenLabs (BCP-47 short form)
    private var elevenLabsLanguage: String {
        let locale = UserDefaults.standard.string(forKey: "recognitionLocale") ?? "zh-Hans"
        // Map full locale to short language code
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
        // Load persisted history
        if let saved = UserDefaults.standard.stringArray(forKey: "recentTranscriptions") {
            recentTranscriptions = saved
            if let first = saved.first {
                lastTranscription = first
            }
        }
        // Defer setup to next run loop tick so all stored properties are ready
        DispatchQueue.main.async { [weak self] in
            self?.setup()
        }
    }

    func setup() {
        debugLog("setup() called")
        permissions.checkAll()

        // Request permissions if not granted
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

        // Hotkey callbacks
        hotkeyManager.onKeyDown = { [weak self] in
            debugLog("onKeyDown callback")
            Task { @MainActor in self?.startRecording() }
        }
        hotkeyManager.onKeyUp = { [weak self] in
            debugLog("onKeyUp callback")
            Task { @MainActor in self?.stopRecordingAndProcess() }
        }

        // When accessibility is granted later, retry hotkey registration
        permissions.onAccessibilityGranted = { [weak self] in
            guard let self else { return }
            debugLog("Accessibility granted — registering hotkey")
            self.hotkeyManager.register()
        }

        // Try registering hotkey now; if it fails, prompt & poll for accessibility
        if !hotkeyManager.register() {
            debugLog("Hotkey registration failed — prompting for accessibility")
            permissions.promptAccessibility()
            permissions.startAccessibilityPolling()
        }

        debugLog("setup() done, permissions: mic=\(self.permissions.microphoneGranted) speech=\(self.permissions.speechGranted) ax=\(self.permissions.accessibilityGranted)")
    }

    func startRecording() {
        debugLog("startRecording, state=\(String(describing: self.state)), engine=\(asrEngine)")

        guard state == .idle || state.isError else { return }
        state = .idle
        permissions.checkAccessibility()
        guard permissions.accessibilityGranted else {
            state = .error("需要辅助功能权限")
            return
        }

        startTask = Task {
            do {
                if asrEngine == "elevenlabs" {
                    // ElevenLabs: just record audio, no streaming ASR
                    try audioRecorder.startRecording()
                } else {
                    // Local: start SpeechAnalyzer streaming first, then audio recorder
                    speechRecognizer.onPartialResult = { [weak self] text in
                        Task { @MainActor in
                            self?.floatingPanel.updatePartialText(text)
                        }
                    }
                    try await speechRecognizer.startStreaming()
                    audioRecorder.onBuffer = { [weak self] buffer in
                        self?.speechRecognizer.appendBuffer(buffer)
                    }
                    try audioRecorder.startRecording()
                }
                state = .recording
                SoundFeedback.recordingStarted()
                recordingDuration = 0

                // Show floating panel near cursor
                floatingPanel.showNearCursor()

                recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        self?.recordingDuration += 0.1
                        self?.floatingPanel.updateDuration(self?.recordingDuration ?? 0)
                    }
                }
            } catch {
                debugLog("startRecording failed: \(error.localizedDescription)")
                state = .error(error.localizedDescription)
            }
        }
    }

    func stopRecordingAndProcess() {
        // If start task is still running, wait for it to complete first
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

        // 短按误触保护：录音 < 0.5s 静默取消
        let duration = audioRecorder.recordedDuration
        if duration < 0.5 {
            debugLog("recording too short (\(String(format: "%.2f", duration))s), discarding")
            _ = audioRecorder.stopRecording()
            speechRecognizer.onPartialResult = nil
            recordingTimer?.invalidate()
            recordingTimer = nil
            recordingDuration = 0
            floatingPanel.dismiss()
            state = .idle
            return
        }

        recordingTimer?.invalidate()
        recordingTimer = nil
        recordingDuration = 0

        let samples = audioRecorder.stopRecording()
        speechRecognizer.onPartialResult = nil
        let sampleRate = audioRecorder.recordingSampleRate
        debugLog("stopped recording, \(samples.count) samples (\(String(format: "%.1f", Double(samples.count) / sampleRate))s)")
        SoundFeedback.recordingEnded()
        state = .processing

        Task {
            do {
                let rawText: String

                if asrEngine == "elevenlabs" {
                    rawText = try await transcribeWithElevenLabs()
                } else {
                    do {
                        rawText = try await speechRecognizer.finishStreaming()
                    } catch {
                        debugLog("streaming ASR failed (\(error.localizedDescription)), falling back to batch")
                        let vocabTerms = customVocabularyTerms()
                        rawText = try await speechRecognizer.transcribe(samples: samples, sampleRate: sampleRate, contextualStrings: vocabTerms)
                    }
                }
                debugLog("transcribed: \(rawText)")

                // Streaming AI enhancement with floating panel
                state = .enhancing
                var finalText = rawText
                let stream = textProcessor.processStream(rawText: rawText)
                for await chunk in stream {
                    floatingPanel.updateEnhancedText(chunk)
                    finalText = chunk
                }
                if finalText != rawText {
                    debugLog("AI enhanced: \(finalText)")
                }

                floatingPanel.showFinalizing()
                // Brief pause so user can see the final result
                try? await Task.sleep(nanoseconds: 300_000_000)
                floatingPanel.dismiss()

                state = .inserting
                try await textInserter.insert(finalText)
                debugLog("inserted text")
                lastTranscription = finalText
                recentTranscriptions.insert(finalText, at: 0)
                if recentTranscriptions.count > maxRecentCount {
                    recentTranscriptions.removeLast()
                }
                UserDefaults.standard.set(recentTranscriptions, forKey: "recentTranscriptions")
                state = .idle
            } catch {
                debugLog("error: \(error.localizedDescription)")
                floatingPanel.dismiss()
                state = .error(error.localizedDescription)
                SoundFeedback.error()
                resetToIdleAfterDelay()
            }
        }
    }

    func updateLocale(_ locale: Locale) {
        speechRecognizer = speechRecognizer.updateLocale(locale)
    }

    // MARK: - Vocabulary

    private func customVocabularyTerms() -> [String] {
        let vocabString = UserDefaults.standard.string(forKey: "customVocabulary") ?? ""
        return vocabString
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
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
