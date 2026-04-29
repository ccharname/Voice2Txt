# ASR Evaluation Harness

Standalone SwiftPM CLI for comparing four ASR engines on a small fixed corpus
that you record yourself:

| Engine     | Type                                     | Cost (USD)             |
| ---------- | ---------------------------------------- | ---------------------- |
| sherpa     | local 2-pass (Paraformer streaming + SenseVoice offline) | $0       |
| apple      | Apple Speech (SFSpeechRecognizer, on-device when available) | $0    |
| elevenlabs | ElevenLabs scribe_v1                     | ~$0.40 / hour          |
| openai     | OpenAI whisper-1 (or gpt-4o-transcribe)  | $0.006 / minute        |

The harness lives in its own SwiftPM package so it does not touch the Xcode
project at the repo root. It links the same `sherpa-onnx.xcframework` that the
app uses, via SwiftPM `binaryTarget`.

## Layout

```
eval/
  Package.swift                 # SwiftPM executable + library targets
  Sources/
    CSherpaOnnx/                # C-API shim with module.modulemap
    SherpaOnnx/                 # Swift wrapper (copied from app, see header note)
    ASREvalCore/                # engines + metrics + reporter
    asr-eval/                   # CLI entry
  corpus/
    audio/                      # *.wav recordings — you fill this in
    transcripts/                # <basename>.txt UTF-8 ground truth
  output/                       # results.json + report.md (created on run)
```

## 1. Record the corpus

Suggested layout: 20 clips of 5–15s each, mixing scenarios so accuracy
differences across engines surface.

| Bucket               | Count | Examples                                                |
| -------------------- | ----- | ------------------------------------------------------- |
| Pure Chinese         |   8   | day-to-day spoken sentences, news-style                 |
| Chinese + English mix |  6   | "把 SwiftUI 改成 SwiftPM"，"我用了 ChatGPT 5 Pro"            |
| Technical jargon     |   6   | "WebRTC opus 编码 48kHz mono"，"sherpa-onnx 流式 Paraformer" |

Record at **16 kHz mono WAV** if possible (matches sherpa-onnx native rate;
all four engines accept higher rates too). The QuickTime → File → New Audio
Recording route is fine — convert with:

```
sox in.m4a -r 16000 -c 1 out.wav
# or:
ffmpeg -i in.m4a -ac 1 -ar 16000 out.wav
```

Naming convention: `<index>-<bucket>-<seq>.wav` paired with a same-stem `.txt`,
e.g.

```
corpus/audio/01-pure-zh-1.wav
corpus/transcripts/01-pure-zh-1.txt
```

The transcript should be the literal ground-truth text (no leading/trailing
whitespace); it is loaded as UTF-8.

## 2. Build

```
cd eval
swift build
```

The first build downloads `swift-argument-parser` and links the
`sherpa-onnx.xcframework` static library (the binary itself is not
re-downloaded — it is read from `../Voice2Txt/SherpaOnnx/`).

## 3. Run

```
# Default: all four engines (skips any whose API key env var is missing).
swift run asr-eval run

# Just the local engines:
swift run asr-eval run --engines sherpa,apple

# Smoke test on the first three clips:
swift run asr-eval run --engines apple --limit 3

# With cloud engines:
ELEVENLABS_API_KEY=... OPENAI_API_KEY=... swift run asr-eval run

# See all flags:
swift run asr-eval run --help
```

API keys are read from the environment (`ELEVENLABS_API_KEY`, `OPENAI_API_KEY`).
If a key is unset the engine is skipped with a printed warning rather than
failing the whole run.

## 4. Output

After a run, `eval/output/` contains:

- `results.json` — full structured rows + per-engine summary, machine-readable.
- `report.md` — a Markdown table summary suitable for pasting into a PR or
  notebook entry.

Per-engine summary columns:

- `avg CER` (character error rate, with whitespace stripped)
- `avg WER` (word error rate; for Chinese without spaces this falls back to
  per-character tokens, so Chinese WER ≈ CER — intentional)
- `p50/p95 first-token latency` (only sherpa exposes streaming partials)
- `p50/p95 total latency` (wall-clock per request)
- `total cost (USD)`

## Notes on linking sherpa-onnx

`Package.swift` declares:

1. A `binaryTarget` named `SherpaOnnxBinary` pointing at
   `../Voice2Txt/SherpaOnnx/sherpa-onnx.xcframework`. This pulls in the
   universal arm64+x86_64 static library.
2. A C target `CSherpaOnnx` that ships its own copy of `c-api.h` and a
   `module.modulemap`, exposing the C symbols as a Swift-importable Clang
   module (the upstream xcframework does not include a module map, so
   direct `import` would otherwise fail).
3. A Swift target `SherpaOnnx` containing a copy of the upstream wrapper —
   identical to `Voice2Txt/SherpaOnnx/SherpaOnnx.swift`, with `@_exported import
   CSherpaOnnx` added at the top. Keep in sync with the app copy.

If you regenerate or upgrade the xcframework, also re-copy `c-api.h` into
`Sources/CSherpaOnnx/include/sherpa-onnx/c-api/c-api.h`.
