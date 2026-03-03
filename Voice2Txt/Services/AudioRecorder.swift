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

    func startRecording() throws {
        samplesLock.lock()
        samples.removeAll()
        samplesLock.unlock()

        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        recordingSampleRate = inputFormat.sampleRate
        NSLog("[AudioRecorder] inputFormat: sampleRate=\(inputFormat.sampleRate) channels=\(inputFormat.channelCount)")

        installTap()

        engine.prepare()
        try engine.start()
        NSLog("[AudioRecorder] engine started")

        startDeviceChangeMonitoring()
    }

    func stopRecording() -> [Float] {
        stopDeviceChangeMonitoring()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        onBuffer = nil
        samplesLock.lock()
        let result = samples
        samplesLock.unlock()
        return result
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

    private func installTap() {
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
            guard let self else { return }
            guard buffer.floatChannelData != nil else { return }
            let count = Int(buffer.frameLength)
            let channelData = buffer.floatChannelData![0]
            let newSamples = Array(UnsafeBufferPointer(start: channelData, count: count))
            self.samplesLock.lock()
            self.samples.append(contentsOf: newSamples)
            self.samplesLock.unlock()
            self.onBuffer?(buffer)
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
        defer { isHandlingDeviceChange = false }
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

        // Retry up to 3 times with short delays
        for attempt in 1...3 {
            do {
                try engine.start()
                NSLog("[AudioRecorder] engine restarted on new device (attempt \(attempt))")
                return
            } catch {
                NSLog("[AudioRecorder] restart attempt \(attempt) failed: \(error.localizedDescription)")
                if attempt < 3 {
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
        }
        NSLog("[AudioRecorder] failed to restart engine after 3 attempts")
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

    var errorDescription: String? {
        switch self {
        case .formatError: return "无法创建音频格式"
        }
    }
}
