# Voice2Txt 2.0 — sherpa-onnx ASR Migration Plan

## Goal
Replace Apple Speech Framework with sherpa-onnx (SenseVoice + Paraformer) for 3-4x Chinese recognition accuracy improvement.

## Architecture: 2-Pass Recognition

```
Mic (48kHz) → Resample (16kHz) → Streaming Paraformer → real-time partial text
                                 ↓ (on endpoint / key-up)
                                 VAD + SenseVoice → high-accuracy final text + punctuation
                                 ↓
                                 AI post-processing (Groq LLM) → polished output
```

- **Pass 1 (streaming)**: `sherpa-onnx-streaming-paraformer-bilingual-zh-en` (226MB int8)
  - Real-time partial results while user speaks
  - Built-in endpoint detection (silence-based)
  - Replaces `SFSpeechRecognizer` streaming

- **Pass 2 (offline, higher accuracy)**: `sherpa-onnx-sense-voice-zh-en-ja-ko-yue` (228MB int8)
  - Runs on complete utterance after key-up
  - Built-in punctuation via ITN
  - Auto language detection (zh/en/ja/ko/yue)
  - Replaces batch fallback

## Models (~460MB total)

| Model | Size | Role |
|-------|------|------|
| streaming-paraformer-bilingual (int8) | 226 MB | Real-time streaming |
| sense-voice (int8) | 228 MB | Final high-accuracy |
| silero_vad.onnx | 2 MB | Voice activity detection |

Models bundled in app or downloaded on first launch (TBD).

## Integration Path

### Step 1: Build sherpa-onnx xcframework
- Clone k2-fsa/sherpa-onnx
- Run `build-swift-macos.sh` → produces `sherpa-onnx.xcframework`
- Copy xcframework + `SherpaOnnx.swift` + bridging header into project

### Step 2: Audio Resampling
- sherpa-onnx expects 16kHz Float32 mono
- Current AudioRecorder captures at native rate (48kHz)
- Add AVAudioConverter to downsample in the tap callback
- Feed 16kHz samples to sherpa-onnx, keep 48kHz samples for backup

### Step 3: SherpaRecognizer (new file)
Replace `SpeechRecognizer.swift` with `SherpaRecognizer.swift`:

```swift
final class SherpaRecognizer {
    // Streaming (Pass 1)
    func startStreaming()           // Create online recognizer + stream
    func feedSamples(_ samples: [Float])  // Accept 16kHz audio
    func getPartialResult() -> String     // Poll for text
    func isEndpoint() -> Bool             // Check sentence boundary
    func resetStream()                    // Reset after endpoint

    // Offline (Pass 2)
    func transcribeOffline(_ samples: [Float]) -> String  // SenseVoice on full audio
}
```

### Step 4: AppViewModel Integration
- Replace `speechRecognizer` with `sherpaRecognizer`
- Audio tap: resample → feedSamples → poll getPartialResult
- Endpoint detection: use sherpa-onnx built-in (replaces our 3-signal system)
- On key-up: run SenseVoice offline pass → replace streaming text with final

### Step 5: Settings UI
- ASR engine picker: "Apple Speech (v1)" | "sherpa-onnx (v2)" | "ElevenLabs"
- Model download management (if not bundled)
- Remove language selector (SenseVoice auto-detects)

### Step 6: AI Post-Processing Adjustment
- SenseVoice already adds punctuation → reduce punctuation rules in prompt
- Shift prompt focus: oral-to-written style, term normalization, context coherence
- Keep vocabulary system for domain-specific corrections

## Key Differences from v1

| Aspect | v1 (Apple Speech) | v2 (sherpa-onnx) |
|--------|-------------------|------------------|
| ASR engine | SFSpeechRecognizer | Paraformer + SenseVoice |
| Chinese CER | ~15% | ~3-4% |
| Audio format | Native rate, AVAudioPCMBuffer | 16kHz Float32 array |
| Streaming API | Callback-based (push) | Poll-based (pull) |
| Endpoint detection | Manual 3-signal | Built-in silence detection |
| Punctuation | AI post-processing only | SenseVoice ITN + AI polish |
| Language | Manual locale selection | Auto-detection |
| Dependencies | System framework | xcframework (~5MB) + models (~460MB) |
| Offline | Yes (on-device) | Yes (local models) |

## Migration Notes
- Keep Apple Speech as fallback option in settings
- AudioRecorder unchanged (just add resampling layer)
- TextInserter/TextProcessor/LLMClient unchanged
- VocabularyStore still feeds into AI prompt
- CorrectionLogger still logs raw vs final
