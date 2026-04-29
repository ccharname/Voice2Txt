import AVFoundation
import CoreAudio

final class AudioRecorder {
    private var engine = AVAudioEngine()
    private var samples: [Float] = []
    private let samplesLock = NSLock()
    private(set) var recordingSampleRate: Double = 48_000

    /// Thread-safe sample count (for duration checks without copying the array)
    var samplesCount: Int {
        samplesLock.lock()
        defer { samplesLock.unlock() }
        return samples.count
    }

    /// Recorded duration in seconds (thread-safe)
    var recordedDuration: Double {
        Double(samplesCount) / recordingSampleRate
    }

    /// Called for each audio buffer (from audio thread). Used for real-time streaming ASR.
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?

    var isRecording: Bool { engine.isRunning }

    // MARK: - Device change monitoring

    private var deviceChangeListenerBlock: AudioObjectPropertyListenerBlock?
    private var configObserver: NSObjectProtocol?
    private var isHandlingDeviceChange = false
    private var watchdogTimer: DispatchWorkItem?
    private var tapFired = false

    /// Callback when watchdog exhausts all recovery attempts (audio device unusable)
    var onAudioUnavailable: (() -> Void)?

    /// Buffers collected before `onBuffer` is connected (pre-recording latency fix).
    /// Protected by `samplesLock`.
    private var pendingBuffers: [AVAudioPCMBuffer] = []

    func startRecording() throws {
        samplesLock.lock()
        samples.removeAll()
        pendingBuffers.removeAll()
        samplesLock.unlock()

        tapFired = false
        watchdogTimer?.cancel()
        watchdogTimer = nil

        // Try starting with current engine, then fresh engine if format is bad
        try startEngineWithValidation()

        NSLog("[AudioRecorder] engine started")
        startDeviceChangeMonitoring()
        startWatchdog()
    }

    /// Start engine, validating input format. Rebuilds engine if format is invalid (sampleRate=0 / channels=0).
    private func startEngineWithValidation() throws {
        // Only clean up if engine is still running (stopRecording already does removeTap+stop)
        if engine.isRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        // Skip reset — it adds latency and is unnecessary when engine was already stopped

        var inputNode = engine.inputNode
        var inputFormat = inputNode.outputFormat(forBus: 0)

        // Check for invalid format (common after AirPods connect/disconnect)
        if inputFormat.sampleRate == 0 || inputFormat.channelCount == 0 {
            NSLog("[AudioRecorder] invalid format (sr=\(inputFormat.sampleRate) ch=\(inputFormat.channelCount)), rebuilding engine")
            engine = AVAudioEngine()
            inputNode = engine.inputNode
            inputFormat = inputNode.outputFormat(forBus: 0)

            if inputFormat.sampleRate == 0 || inputFormat.channelCount == 0 {
                NSLog("[AudioRecorder] still invalid after rebuild, retrying after 0.3s delay")
                // Brief delay for macOS audio subsystem to settle after device change
                Thread.sleep(forTimeInterval: 0.3)
                engine = AVAudioEngine()
                inputNode = engine.inputNode
                inputFormat = inputNode.outputFormat(forBus: 0)
            }

            guard inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 else {
                NSLog("[AudioRecorder] input format still invalid after retries: sr=\(inputFormat.sampleRate) ch=\(inputFormat.channelCount)")
                throw AudioRecorderError.deviceUnavailable
            }
        }

        recordingSampleRate = inputFormat.sampleRate
        NSLog("[AudioRecorder] inputFormat: sampleRate=\(inputFormat.sampleRate) channels=\(inputFormat.channelCount)")

        installTap()
        engine.prepare()

        do {
            try engine.start()
        } catch {
            NSLog("[AudioRecorder] start failed (\(error.localizedDescription)), trying fresh engine")
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine = AVAudioEngine()
            inputNode = engine.inputNode
            inputFormat = inputNode.outputFormat(forBus: 0)
            recordingSampleRate = inputFormat.sampleRate
            NSLog("[AudioRecorder] fresh inputFormat: sampleRate=\(inputFormat.sampleRate) channels=\(inputFormat.channelCount)")
            installTap()
            engine.prepare()
            try engine.start()
        }
    }

    func stopRecording() -> [Float] {
        watchdogTimer?.cancel()
        watchdogTimer = nil
        stopDeviceChangeMonitoring()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        onBuffer = nil
        samplesLock.lock()
        let result = samples
        pendingBuffers.removeAll()
        samplesLock.unlock()
        return result
    }

    /// Set the buffer callback and atomically drain any pre-buffered audio into it.
    /// Must be called instead of setting `onBuffer` directly when the engine is already running,
    /// to prevent a race where the tap fires between the set and the flush.
    func setOnBufferAndFlush(_ callback: @escaping (AVAudioPCMBuffer) -> Void) {
        samplesLock.lock()
        onBuffer = callback          // set under lock: tap will now call directly, not buffer
        let toFlush = pendingBuffers
        pendingBuffers.removeAll()
        samplesLock.unlock()
        if !toFlush.isEmpty {
            NSLog("[AudioRecorder] flushing \(toFlush.count) pending buffers to ASR")
        }
        for buffer in toFlush {      // replay pre-captured audio in order
            callback(buffer)
        }
    }

    /// Returns recorded audio as WAV Data (16-bit PCM mono).
    func samplesAsWAVData() -> Data? {
        samplesLock.lock()
        let samplesCopy = samples
        samplesLock.unlock()
        guard !samplesCopy.isEmpty else { return nil }
        return wavData(from: samplesCopy, sampleRate: recordingSampleRate)
    }

    // MARK: - Tap management

    /// Software input gain in linear units. 2.0 = +6dB. Apple Speech / sherpa VAD both
    /// reject input below ~rms 0.015, but many built-in macOS mics produce healthy
    /// speech in the 0.01–0.02 rms range — boost the signal so VAD reliably triggers.
    /// Applied in-place on the tap buffer so all downstream consumers (ASR engines,
    /// AudioRecorder.samples for fallback) see the same boosted signal.
    private let inputGain: Float = 2.0

    private func installTap() {
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
            guard let self else { return }
            guard let channelData = buffer.floatChannelData else { return }
            self.tapFired = true
            let count = Int(buffer.frameLength)
            let channelCount = Int(buffer.format.channelCount)
            let gain = self.inputGain

            // Apply gain in-place across all channels with hard clipping to ±1.0.
            if gain != 1.0 {
                for ch in 0..<channelCount {
                    let ptr = channelData[ch]
                    for i in 0..<count {
                        let amplified = ptr[i] * gain
                        ptr[i] = amplified > 1.0 ? 1.0 : (amplified < -1.0 ? -1.0 : amplified)
                    }
                }
            }

            // Mono mirror (channel 0) for samples[] / pendingBuffers replay.
            let newSamples = Array(UnsafeBufferPointer(start: channelData[0], count: count))
            self.samplesLock.lock()
            self.samples.append(contentsOf: newSamples)
            // Read onBuffer under lock to avoid race (may be set after engine starts)
            let callback = self.onBuffer
            if callback == nil {
                self.pendingBuffers.append(buffer)
            }
            self.samplesLock.unlock()
            callback?(buffer)
        }
    }

    // MARK: - Device change handling

    private func startDeviceChangeMonitoring() {
        // 1. CoreAudio: monitor default input device changes
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let listenerBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            NSLog("[AudioRecorder] default input device changed")
            DispatchQueue.main.async { self?.handleDeviceChange() }
        }
        deviceChangeListenerBlock = listenerBlock

        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            listenerBlock
        )
        if status != noErr {
            NSLog("[AudioRecorder] failed to add device change listener: \(status)")
        }

        // 2. AVAudioEngine configuration change (backup)
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            NSLog("[AudioRecorder] AVAudioEngine configuration changed")
            self?.handleDeviceChange()
        }
    }

    private func stopDeviceChangeMonitoring() {
        // Remove CoreAudio listener
        if let block = deviceChangeListenerBlock {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                DispatchQueue.main,
                block
            )
            deviceChangeListenerBlock = nil
        }

        // Remove notification observer
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
    }

    private var pendingDeviceChange: DispatchWorkItem?

    private func handleDeviceChange() {
        // Coalesce rapid-fire notifications (AirPods sends several)
        pendingDeviceChange?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.performDeviceChange()
        }
        pendingDeviceChange = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func performDeviceChange() {
        guard engine.isRunning, !isHandlingDeviceChange else { return }
        isHandlingDeviceChange = true
        NSLog("[AudioRecorder] reconnecting to new input device…")

        // Save callback — it gets cleared during removeTap flow
        let savedCallback = onBuffer

        engine.inputNode.removeTap(onBus: 0)
        engine.stop()

        // Replace the engine entirely — reset() alone can leave stale node refs
        engine = AVAudioEngine()

        // Re-read new input format from fresh engine
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        recordingSampleRate = inputFormat.sampleRate
        NSLog("[AudioRecorder] new inputFormat: sampleRate=\(inputFormat.sampleRate) channels=\(inputFormat.channelCount)")

        onBuffer = savedCallback
        installTap()

        engine.prepare()
        attemptEngineStart(attemptsLeft: 3)
    }

    // MARK: - Buffer watchdog

    /// If no audio buffer received within 1.5s of engine start, assume device is broken and rebuild.
    private func startWatchdog() {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.engine.isRunning else { return }
            if !self.tapFired {
                NSLog("[AudioRecorder] watchdog: no buffer received in 1.5s, rebuilding engine")
                self.rebuildEngineFromWatchdog()
            }
        }
        watchdogTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func rebuildEngineFromWatchdog() {
        let savedCallback = onBuffer

        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engine = AVAudioEngine()

        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        recordingSampleRate = inputFormat.sampleRate
        NSLog("[AudioRecorder] watchdog rebuild: sampleRate=\(inputFormat.sampleRate) channels=\(inputFormat.channelCount)")

        guard inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 else {
            NSLog("[AudioRecorder] watchdog: input format still invalid, giving up")
            onAudioUnavailable?()
            return
        }

        tapFired = false
        onBuffer = savedCallback
        installTap()
        engine.prepare()

        do {
            try engine.start()
            NSLog("[AudioRecorder] watchdog: engine restarted successfully")
            // Second watchdog: if still no buffer after rebuild, notify failure
            let work2 = DispatchWorkItem { [weak self] in
                guard let self, self.engine.isRunning, !self.tapFired else { return }
                NSLog("[AudioRecorder] watchdog: still no buffer after rebuild, giving up")
                self.onAudioUnavailable?()
            }
            watchdogTimer = work2
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work2)
        } catch {
            NSLog("[AudioRecorder] watchdog: engine restart failed: \(error.localizedDescription)")
            onAudioUnavailable?()
        }
    }

    /// Retry engine start with non-blocking delays (fixes M-6: Thread.sleep on main thread).
    private func attemptEngineStart(attemptsLeft: Int) {
        do {
            try engine.start()
            NSLog("[AudioRecorder] engine restarted on new device")
            isHandlingDeviceChange = false
        } catch {
            NSLog("[AudioRecorder] restart attempt failed: \(error.localizedDescription)")
            if attemptsLeft > 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    self?.attemptEngineStart(attemptsLeft: attemptsLeft - 1)
                }
            } else {
                NSLog("[AudioRecorder] failed to restart engine after 3 attempts")
                isHandlingDeviceChange = false
            }
        }
    }

    // MARK: - WAV encoding

    private func wavData(from samples: [Float], sampleRate: Double) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let bytesPerSample = bitsPerSample / 8
        let dataSize = UInt32(samples.count) * UInt32(bytesPerSample)

        var data = Data()

        // RIFF header
        data.append(contentsOf: "RIFF".utf8)
        data.append(uint32LE: 36 + dataSize)
        data.append(contentsOf: "WAVE".utf8)

        // fmt subchunk
        data.append(contentsOf: "fmt ".utf8)
        data.append(uint32LE: 16) // subchunk size
        data.append(uint16LE: 1)  // PCM format
        data.append(uint16LE: numChannels)
        data.append(uint32LE: UInt32(sampleRate))
        data.append(uint32LE: UInt32(sampleRate) * UInt32(numChannels) * UInt32(bytesPerSample)) // byte rate
        data.append(uint16LE: numChannels * bytesPerSample) // block align
        data.append(uint16LE: bitsPerSample)

        // data subchunk
        data.append(contentsOf: "data".utf8)
        data.append(uint32LE: dataSize)

        // Convert Float32 [-1, 1] to Int16
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            var int16 = Int16(clamped * Float(Int16.max)).littleEndian
            Swift.withUnsafeBytes(of: &int16) { data.append(contentsOf: $0) }
        }

        return data
    }
}

// MARK: - Data helpers

private extension Data {
    mutating func append(uint32LE value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func append(uint16LE value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}

enum AudioRecorderError: LocalizedError {
    case formatError
    case deviceUnavailable

    var errorDescription: String? {
        switch self {
        case .formatError: return "无法创建音频格式"
        case .deviceUnavailable: return "音频输入设备不可用，请检查麦克风连接"
        }
    }
}
