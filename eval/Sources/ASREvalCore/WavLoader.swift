import Foundation
import AVFoundation

/// Decode a WAV (or any AVAudioFile-readable format) to mono Float32 samples.
/// If the file has multiple channels we down-mix by averaging.
func _load(_ url: URL) throws -> WavLoader.Loaded {
    let file = try AVAudioFile(forReading: url)
    let processingFormat = file.processingFormat
    let frameCount = AVAudioFrameCount(file.length)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: frameCount) else {
        throw NSError(domain: "WavLoader", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "could not allocate PCM buffer"])
    }
    try file.read(into: buffer)

    let channelCount = Int(processingFormat.channelCount)
    let frameLength = Int(buffer.frameLength)
    let sampleRate = processingFormat.sampleRate

    var samples = [Float](repeating: 0, count: frameLength)

    if let floatData = buffer.floatChannelData {
        if channelCount == 1 {
            for i in 0..<frameLength {
                samples[i] = floatData[0][i]
            }
        } else {
            // Down-mix to mono.
            for i in 0..<frameLength {
                var sum: Float = 0
                for c in 0..<channelCount {
                    sum += floatData[c][i]
                }
                samples[i] = sum / Float(channelCount)
            }
        }
    } else if let intData = buffer.int16ChannelData {
        let scale: Float = 1.0 / Float(Int16.max)
        if channelCount == 1 {
            for i in 0..<frameLength {
                samples[i] = Float(intData[0][i]) * scale
            }
        } else {
            for i in 0..<frameLength {
                var sum: Float = 0
                for c in 0..<channelCount {
                    sum += Float(intData[c][i]) * scale
                }
                samples[i] = sum / Float(channelCount)
            }
        }
    } else {
        throw NSError(domain: "WavLoader", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "unsupported buffer format"])
    }

    let duration = Double(frameLength) / sampleRate
    return WavLoader.Loaded(samples: samples, sampleRate: sampleRate, durationSeconds: duration)
}

/// Resample mono Float32 samples to a target rate using AVAudioConverter.
/// Returns the input untouched if rates already match.
func resampleMono(_ samples: [Float], from sourceRate: Double, to targetRate: Double) -> [Float] {
    if abs(sourceRate - targetRate) < 1.0 { return samples }

    guard let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                           sampleRate: sourceRate,
                                           channels: 1,
                                           interleaved: false),
          let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                           sampleRate: targetRate,
                                           channels: 1,
                                           interleaved: false),
          let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
        return samples
    }

    let frameCount = AVAudioFrameCount(samples.count)
    guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount) else {
        return samples
    }
    inputBuffer.frameLength = frameCount
    memcpy(inputBuffer.floatChannelData![0], samples, samples.count * MemoryLayout<Float>.size)

    let ratio = targetRate / sourceRate
    let outFrameCap = AVAudioFrameCount(Double(samples.count) * ratio) + 256
    guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrameCap) else {
        return samples
    }

    var error: NSError?
    var consumed = false
    converter.convert(to: outBuffer, error: &error) { _, status in
        if consumed {
            status.pointee = .noDataNow
            return nil
        }
        consumed = true
        status.pointee = .haveData
        return inputBuffer
    }
    if error != nil { return samples }

    guard let channelData = outBuffer.floatChannelData else { return samples }
    let outCount = Int(outBuffer.frameLength)
    return Array(UnsafeBufferPointer(start: channelData[0], count: outCount))
}
