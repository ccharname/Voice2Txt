# Voice2Txt — Accuracy & End‑to‑End Performance Research (2026‑04)

Branch context: `v2.0-sherpa-onnx`, app v2.0.0. Question this doc tries to answer:

> How far can Apple Speech (on‑device) be pushed on this user's actual workload, and how do we tune the **whole** post‑processing pipeline (not just AI) to be faster and more accurate without adding new dependencies?

Evidence base: 283 real correction pairs in `~/Library/Application Support/Voice2Txt/corrections.jsonl`, 189 vocabulary entries, current source under `Voice2Txt/Services/*`, AppViewModel orchestration, and Apple Speech docs / WWDC23 *Customize on‑device speech recognition* (session 10101).

---

## 1. Baseline — what does "good enough" look like for this user?

**Workload, derived from corrections.jsonl (n=283):**

| Slice | Count | % | Notes |
| --- | --- | --- | --- |
| Identical raw == final | 0 | 0% | Logger filters identical pairs — only "AI changed something" cases land here. |
| **Pure punctuation/whitespace‑only diff** | 75 | **26%** | AI's only contribution was "加。" / cleaning spaces. |
| Real textual corrections | 208 | 74% | Filler removal, ITN, homophone, English term restoration. |
| English token present | 79 | **28%** | "Claude / Anthropic / DPI / IRR / RAG / Cortex / con / fire / agent / mile" — code‑switching is a primary failure mode. |
| Digits / dates / money | 20 | 7% | "二四年 11月", "¥42.78", "68037", "60%" — ITN matters but is rarer than I thought. |
| Long utterance (>120 chars) | 3 | 1% | Most utterances are sentence‑length, not paragraph‑length. |

**Workload character:** Chinese‑dominant private‑equity / AI conversations dictated into emails, notes, chat. Average utterance is short (~30–80 chars). Code‑switching ("LP、GP、IRR、DPI、退出") is constant. Numbers/money matter when they appear (财务语境) but are not the dominant failure class.

**Realistic targets for v2.x:**

| Metric | Today (estimated) | Target | Reason |
| --- | --- | --- | --- |
| CER on user's mixed‑zh+en corpus | ~6–9% (Apple Speech alone, pre‑AI) | **≤5% post‑AI**, ≤8% pre‑AI | sherpa‑onnx ceiling is ~3–4%, but Apple Speech can credibly close to ~5% with LM customization (§2). |
| First‑token latency (mic open → first char on screen) | ~600–900ms | **≤400ms** | Right‑Cmd press → audio engine → Apple Speech kickoff is the dominant cost; pre‑warm helps. |
| End‑of‑utterance latency (key release → final text settled) | ~1.5–3.0s for a 5s utterance with AI on | **≤1s for short, ≤2s for long** | P‑1 already helps; the residual is `finishStreaming` wait + AI streaming + diff replace. |
| Cost ceiling | ~$0 (Groq free tier) currently | Stay $0/min for default path | User shouldn't pay per minute for dictation. |

The 26% pure‑punctuation slice is interesting: **for a quarter of utterances, the entire AI roundtrip exists just to add "。"**. That's a 500–2000ms tax for one byte of value. Calls for a punctuation‑only fast path (§3c).

---

## 2. Apple Speech: how far can we push it?

`SpeechRecognizer.swift` currently uses ~5 of the ~12 effective knobs. Ranked by expected accuracy delta on this workload:

### ❌ Custom Language Model (`SFCustomLanguageModelData` + `customizedLanguageModel`)
**Status:** Not used. **Highest‑leverage knob we are leaving on the table.**
Introduced macOS 14 (WWDC23 session 10101). Lets you ship a binary LM customization built from:
- **PhraseCount** — exact phrases with explicit weight, e.g. `PhraseCount("LP 接通基金到期清算", count: 100)`.
- **Templates** — generative class‑based patterns; e.g. `<money_term>` × `<verb>` × `<entity>` → 10k synthetic phrases.
- **Pronunciations** — X‑SAMPA per locale; can rescue "Anthropic" / "Hugging Face" from being phoneticized away.

Critically, this is **strictly stronger than `contextualStrings`** for our case: PhraseCount lets you bias *whole spans* (e.g. "二四年 11 月每股 ¥42.78") instead of token list bias, and pronunciations let us name‑boost the English brand vocabulary that today routinely drops to "Clea德 / mile agent / batch埃塞".

Workflow per Apple: build at dev time, ship as app asset, call `SFSpeechLanguageModel.prepareCustomLanguageModel()` once at app launch (off‑main, behind UI), attach to request via `request.customizedLanguageModel = …`. macOS supported. Apple shows qualitative wins, no headline % — but given the user's vocabulary is 189 terms with ~50 high‑frequency English code‑switch tokens, this is the single most promising lever.

**Expected delta:** −2 to −4% CER on code‑switching slices specifically. Effort: M (build harness + ship `.bin` + plumb through). **No new dependency.**

### ⚠️ `contextualStrings`
**Status:** ✅ used (`startStreaming(contextualStrings: vocabTerms)`, 189 entries). But formatting is sub‑optimal.
- Apple's framework treats each string as a phrase to bias toward; it's a soft hint, not a hard match.
- We pass bare terms ("Claude Code", "Anthropic", "DPI"). For multi‑word English terms this is correct.
- We do **not** pass the `misheard` variants (those live only in the AI prompt). If "Cortex" is reliably heard as "Kotex", adding "Cortex" to `contextualStrings` doesn't directly tell the recognizer "prefer Cortex over Kotex" — but adding *both* and letting the LM rank them sometimes helps.
- Apple historically caps practical effectiveness around ~100 strings; 189 may already be diluting the signal. Worth pruning to high‑frequency only (top‑K by `hitCount`).

**Expected delta:** −0.5 to −1% CER if we cull to top‑50 by hitCount. Effort: S.

### ❌ `taskHint`
**Status:** Not set (defaults to `.unspecified`).
Values: `.dictation`, `.search`, `.confirmation`, `.unspecified`. `.dictation` is the documented hint for "user is dictating freeform text" — it nudges the LM toward longer, well‑formed sentences with punctuation, vs. `.search`'s short‑query bias. We are *literally* dictating, so this should be `.dictation`.

**Expected delta:** Small but free, −0.2 to −0.5% CER, plus possibly cleaner punctuation / fewer truncations on short utterances. Effort: 1 line.

### ⚠️ `addsPunctuation`
**Status:** ✅ used (macOS 16+). On this workload this is doing real work — 26% of corrections are punctuation‑only, and most of those today come from the AI step. Confirming Apple is actually emitting punctuation (vs. AI doing it) is worth instrumenting; if Apple already adds the period 95% of the time, the 26% slice mostly *already has* punctuation pre‑AI.

### ⚠️ Locale (`zh-Hans`)
**Status:** ✅ used. zh-Hans is correct for this user. zh-CN is an alias and not consistently supported. zh-Hant would hurt. Apple does **not** publish per‑dialect on‑device variants (no zh‑CN‑Beijing etc.). Worth checking `recognizer.supportsOnDeviceRecognition` actually returns true (we log it but don't gate behavior on it).

**Notable:** for the 28% of utterances with English tokens, zh‑Hans handles English code‑switching natively but tends to phoneticize OOV English. There is **no documented way to run dual‑locale recognition on a single audio stream in `SFSpeechRecognizer`**; the "two recognizers in parallel and merge" pattern is fantasy in practice — you'd get two complete transcripts of mixed quality with no alignment information, and merging them without a forced aligner is more error‑prone than picking one.

### ❌ Audio preprocessing the recognizer expects
**Status:** Partially correct.
- Apple's on‑device model is trained on 16 kHz mono Float32; we send native input‑device rate (typically 48 kHz) without resampling, relying on `SFSpeechAudioBufferRecognitionRequest.append(_:)` to handle conversion. This works but adds a hidden conversion cost per buffer. **Pre‑resampling to 16 kHz mono once at the tap** could shave 5–10ms per buffer and is a free win we already have plumbing for (sherpa path resamples).
- **+6 dB software gain** (`inputGain = 2.0`, in‑place, hard‑clipped) — applied unconditionally. For built‑in MacBook mic this is correct; for AirPods (which already have AGC) it can clip and *hurt* recognition. Worth making it device‑aware (skip for AirPods / external mics with their own AGC).
- No high‑pass / noise gate / AGC. Apple's model is robust but does worse on continuous fan/keyboard noise. A simple 80 Hz HPF would be free and never hurts.

**Expected delta:** −0.3 to −0.8% CER + cleaner VAD. Effort: S.

### ❌ Audio session / endpoint detection
**Status:** Apple does not expose `noSpeechTimeout` or VAD knobs on macOS the way iOS does. There is no public knob to tell `SFSpeechAudioBufferRecognitionRequest` "give me a final result faster after silence". This is a **hard wall** — to control endpointing precisely, we'd swap to sherpa (which has explicit `endpointConfig`). Note this explicitly rather than dance around it.

### iOS vs macOS gap (call‑outs)
- `SFTranscriptionSegment.speakingRate` / `averagePauseDuration` — exist on macOS, currently unused. Could feed segment‑boundary detection (replace our hand‑rolled 2s heuristic).
- `SFTranscriptionSegment.alternativeSubstrings` (iOS only) — n‑best alternatives per segment, not on macOS. So we cannot do "ask AI to pick among ASR's alternatives" — only "ask AI to fix ASR's #1".
- `request.interactionIdentifier` — exists, no documented effect on accuracy; ignore.

### Apple Intelligence (macOS 26.x)
There is no separately exposed Apple Intelligence speech API — the on‑device LM behind `SFSpeechRecognizer` may have been refreshed silently on macOS 26 (Apple does this per OS update without API churn). No SDK gate to opt in/out. Practical implication: we already get whatever improvement comes baked into the system; nothing to wire up.

### Summary scorecard

| Knob | Status | Expected CER delta | Effort |
| --- | --- | --- | --- |
| Custom Language Model (`customizedLanguageModel`) | ❌ | **−2 to −4%** | M |
| `contextualStrings` (cull to top‑K) | ⚠️ | −0.5 to −1% | S |
| `taskHint = .dictation` | ❌ | −0.2 to −0.5% | XS |
| Pre‑resample to 16 kHz mono | ❌ | latency only (~5‑10ms/buf) | S |
| Device‑aware gain | ⚠️ | −0.3% on AirPods | S |
| 80 Hz HPF / noise gate | ❌ | −0.2% in noise | S |
| Locale | ✅ | — | — |
| `addsPunctuation` | ✅ | — | — |
| Dual‑locale parallel recognizers | ❌ fantasy | — | don't |
| Endpoint detection knobs | ❌ unavailable | — | swap engine if needed |

Total realistic Apple‑side accuracy gain: **−3 to −5% CER**, dominated by Custom Language Model. The other knobs are nice cleanup but the LM is the lever.

---

## 3. The pipeline as a system

Walk through the path with rough latency budgets (informed read of the code, not measured — `debug.log` was rotated empty).

| Hop | Where | Current cost | Where time goes |
| --- | --- | --- | --- |
| Right‑Cmd keydown → `startRecording` | `HotkeyManager` → `AppViewModel.startRecording` | ~5ms | DispatchQueue.main hop |
| Audio engine start | `AudioRecorder.startRecording` | **150–400ms cold**, 30ms warm | `AVAudioEngine.start()`, format validation, watchdog |
| First buffer arrives | tap fires | +~100ms (buffer size 4096 @ 48 kHz = 85ms) | unavoidable buffer fill |
| ASR request created | `speechRecognizer.startStreaming` | **100–300ms cold**, ~10ms warm | SFSpeechRecognizer locale init, on‑device model load |
| First partial back | callback | +200–500ms | model warmup + first inference |
| Per‑partial → cursor | `handlePartialResult` → 250ms debounce → `applyPartialText` → `streamUpdate` → `typeText` | 250ms debounce + 5ms/event + 5ms/keystroke | dominated by debounce |
| `onKeyUp` → `finishStreaming` | `stopRecordingAndProcess` | ~5ms | DispatchQueue.main hop |
| `finishStreaming` await | `SpeechRecognizer.finishStreaming` | **300–1500ms** | Apple needs to flush + finalize; bounded by 5s timeout |
| AI roundtrip start (P‑1 hit) | already in flight from `earlyPartial` | parallel | savings of full Pass‑2 wait |
| AI streaming chunks | `processStream` via Groq | 50–200ms TTFT + 30–80 tokens/s | network + model |
| `typeAIChunk` per chunk | LCP diff + backspace + retype | 5ms/event × delta size | usually small delta |
| `restoreClipboard` | end | ~5ms | trivial |

**Cold‑start ceiling: ~1.5s before the first char hits the screen** for the first recording after launch. Warm subsequent recordings: ~500ms.

**End‑of‑utterance ceiling: ~3s** for a 5s utterance with AI on, mostly from `finishStreaming` waiting on Apple's final result + AI generation time.

### Candidate optimizations, ranked by ROI

#### a. Run Apple + sherpa in parallel, pick best per utterance — 🟡 medium ROI, high complexity
Tempting, but: (1) doubles audio fanout cost, (2) requires a quality oracle (we have none — the "best" pick at runtime requires either a third model or heuristics like length/coverage), (3) sherpa is already 2‑pass internally with ~3‑4% CER which probably *beats* Apple post‑LM. **Better: keep them as user‑switchable engines, and reserve "parallel" for the eval harness only.** Don't ship.

#### b. AI on every committed segment — 🟢 already done, verify
`segmentTasks` already does this for ASR‑reset / pause / maxDuration boundaries. Verify the "P‑1 hit" path covers the common short‑utterance case (single segment, no boundary fired) — code review suggests yes. **No new work needed.**

#### c. Reduce AI's job — split into deterministic fast path + LLM cleanup — 🟢 high ROI for short utterances
26% of utterances need only punctuation tweaks. Today, all 283/283 of those traveled through Groq (8s timeout, 50‑200ms TTFT). Proposal:

1. **Deterministic prefilter** in Swift before AI:
   - Filler removal (regex: `嗯|那个|就是说`).
   - Repetition collapse (`(.)\1{2,}` style for 2+ char repeats).
   - Vocabulary‑based mishear substitution (use `VocabularyStore.entries[i].misheard` array — currently passive, only hints the prompt).
   - ITN regex pass: `二四年` → `2024 年`, `(\d+)块|(\d+)元` normalization, "百分之N" → "N%".
   - Punctuation is harder deterministically — Apple already adds `.` in macOS 16+, so often nothing to do.
2. **Send to LLM only if** (a) input contains English tokens that weren't normalized OR (b) input length >40 chars OR (c) deterministic pass produced a confidence score below threshold.

For the 26% pure‑punct slice this skips the AI entirely → end‑of‑utterance latency drops from ~1s to ~200ms. For the 28% English‑mixing slice we still want the LLM. Net: ~30–40% of utterances get a 700ms+ speedup; accuracy unchanged or slightly better (deterministic ITN is more reliable than LLM for digit/date patterns).

**Effort: M.** New file `Services/DeterministicPostProcessor.swift`. Risk: regex over‑match — write tests on the 283 corrections.

#### d. Switch LLM by utterance length — 🟡 small win
Today: Kimi K2 default, falls back to Llama 3.3 70B above 4000 chars. User said default is Qwen 3 32B. Either way, for utterances <40 chars (which is most of them) Llama 3.1 8B has ~30ms TTFT vs Qwen/Kimi's ~50–100ms. Saves ~50ms on most utterances but loses some Chinese fluency on edge cases. **Marginal — punt unless §c isn't enough.**

#### e. LLM output cache — 🔴 negligible
Looked at the corrections log — near‑zero recurrence of identical raw text. Dictation is ad‑hoc speech. **Don't build.**

#### f. Pre‑warm — 🟢 high ROI for first‑token latency
First recording after app launch is slow because:
- `SFSpeechRecognizer(locale:)` not constructed until `startStreaming`.
- On‑device model not loaded.
- Groq HTTPS connection not established (no keep‑alive).
- `AVAudioEngine` not prepared.

Fix at app launch (in `AppViewModel.setup()` after permissions OK):
1. Construct `SFSpeechRecognizer(locale: …)` and hold a reference; check `supportsOnDeviceRecognition`.
2. Run a 100ms dummy recognition on silent buffer to warm the on‑device model.
3. Open a TLS keep‑alive connection to Groq (HEAD on `/models` or similar).
4. Optionally `engine.prepare()` audio engine (without starting capture).

Estimated saving: **−500 to −800ms on the first recording**. Effort: S.

#### g. Vocabulary‑injected ITN before AI — 🟢 high ROI, ties into §c
Same observation as §c: digit/date/money patterns are deterministic. Today the AI does this, costing tokens and adding LLM variance. A 50‑line regex pass turns "二四年十一月" → "24 年 11 月", "四十二点七八元" → "¥42.78", "百分之六十" → "60%". Reduces AI token count (cheaper, faster) and improves consistency.

**Effort: S.** Tightly bound — write 10–20 test cases from the corrections log.

#### h. Chunked AI (stream partials to LLM during recording) — 🟡 risky
P‑1 already does this for the *final* partial (starts AI before `finishStreaming`). Going further — feeding partials to LLM during recording — fights with the LLM streaming model: each partial overrides the prior, but Groq doesn't support mid‑stream input revision. We'd send N requests and discard N‑1. At Qwen 3 32B free tier the rate limit will bite. **Skip — P‑1 captures most of the benefit.**

#### i. Audio preprocessing (HPF / AGC / noise gate) — 🟡 small but free
Already mentioned in §2. 80 Hz biquad HPF is 8 lines of vDSP. Don't bother with full AGC — Apple's model is robust.

#### j. Other findings
- **`debounceInterval = 0.25s`** in `AppViewModel.handlePartialResult`. For the streaming UX this means every `typeAIChunk` is delayed up to 250ms. Worth re‑tuning to 100ms — Apple emits partials at ~10 Hz, the debounce was for typeText backpressure but `typeText` is now per‑char ~5ms anyway. Saves up to 150ms perceived lag.
- **`finishStreaming` 5s timeout in `SpeechRecognizer.swift:145`**. For a 5s utterance, Apple usually finalizes within ~500ms; a 5s ceiling means the worst case dominates. Consider 1.5s — if final hasn't come back by then, the partial we already have is almost certainly fine.
- **`handlePartialResult` runs on Main with a debounceTask**. Fine, but `applyPartialText` calls `typeText` which `usleep`s in‑process inside the main actor. That's blocking the main thread for ~5ms per UTF‑16 chunk × ceil(N/20) — for a 60‑char partial that's ~15ms blocking. Move `typeText` to a serial background queue. Saves ~10–30ms per partial × every partial during recording.
- **`textInserter.streamUpdate` revision branch backspaces and retypes** when ASR revises. Apple does this *frequently* in zh-Hans (homophone disambiguation as more context arrives). For long utterances this is visible jitter. The current code handles it via LCP in `typeAIChunk` for AI but the streaming branch (`streamUpdate`) appends only — and silently swallows revisions. That's actually correct: showing intermediate revisions causes flicker. Leave it.

---

## 4. Concrete plan: top 3 actions

These compound — #1 unlocks measurement that informs #2 and #3.

### Action 1 (S, ship first): Foundation — measurement + free wins
**What:** 
- Set `taskHint = .dictation` on `SFSpeechAudioBufferRecognitionRequest`.
- Pre‑warm SFSpeechRecognizer + audio engine in `AppViewModel.setup()`.
- Pre‑warm Groq HTTPS connection (idle GET to `/v1/models`).
- Cull `contextualStrings` to top‑50 by `VocabularyEntry.hitCount`.
- Tune `debounceInterval` from 0.25s → 0.10s.
- Tune `finishStreaming` timeout from 5s → 1.5s.
- Move `typeText` off main thread (serial background queue).
- Record a 30‑clip corpus into `eval/corpus/` covering: 10 short pure‑zh, 8 zh+en code‑switch, 6 with digits/money/dates, 4 long (>20s), 2 noisy environment.

**Files:** `Services/SpeechRecognizer.swift`, `Services/TextInserter.swift`, `ViewModels/AppViewModel.swift`, `Services/AudioRecorder.swift`, `eval/corpus/audio/*`.

**Effort:** S (1 day).

**Expected delta:** First‑token −500ms cold, end‑of‑utterance −150ms warm, no CER change, but baseline numbers locked.

**Risk:** `taskHint` could change punctuation behavior subtly — verify on the 30‑clip corpus before merging.

### Action 2 (M): Deterministic post‑processor + ITN
**What:** New `Services/DeterministicPostProcessor.swift` with three passes — filler/repetition cleanup, vocabulary mishear substitution, ITN regex (numbers/dates/money/percentages). Insert between `rawText` and `processStream` in AppViewModel. **Skip LLM call entirely** when input is short (≤40 chars) AND has no English tokens AND deterministic pass altered nothing meaningful.

**Files:** new `Services/DeterministicPostProcessor.swift`, `ViewModels/AppViewModel.swift` (gate AI call), `Services/VocabularyStore.swift` (expose mishear map).

**Effort:** M (2–3 days incl. tests against the 283 correction pairs as regression suite).

**Expected delta:** End‑of‑utterance latency −500 to −1000ms on 30–40% of utterances. CER unchanged or slightly better on digit/date patterns. AI cost (currently free) unchanged but throughput headroom improves.

**Risk:** Regex over‑match. Mitigation: corrections.jsonl is the test corpus.

### Action 3 (M): Custom Language Model
**What:** Build `SFCustomLanguageModelData` from existing vocabulary + a templated phrase generator for the user's domain (PE/AI patterns: `<verb_invest> <metric> <value>`, `<entity> <轮次>`, `<eng_brand>` × Pronunciations). Compile with `SFSpeechLanguageModel.prepareCustomLanguageModel()` at app launch (off‑main, behind a one‑time spinner). Wire into `request.customizedLanguageModel`.

**Files:** new `Services/CustomLanguageModel.swift`, asset bundle for the `.bin`, `Services/SpeechRecognizer.swift` (attach to request), `AppViewModel` (one‑time prep at launch).

**Effort:** M (3–5 days incl. iterating on phrase patterns and X‑SAMPA pronunciations for English brand names).

**Expected delta:** **−2 to −4% CER** on code‑switching slices (the 28% of utterances with English tokens). This is the headline accuracy win.

**Risk:** `prepareCustomLanguageModel()` is high‑latency on first launch (Apple says minutes for large models — keep our LM small, <500 phrases). Pronunciation X‑SAMPA is locale‑specific and trial‑and‑error. Mitigate by shipping a precompiled `.bin` if Apple's format allows, otherwise compile once and cache.

---

## 5. Measurement

The eval harness at `/Users/zhengma/Developer/voice2txt/eval/` already supports apple/sherpa/elevenlabs/openai engines + CER/WER/latency/cost. The corpus is empty.

**Recommended corpus (30 clips, ~5 min total audio):**

| Bucket | Count | Duration | Notes |
| --- | --- | --- | --- |
| Pure Chinese, sentence‑length | 10 | 5–10s each | natural dictation, single topic |
| zh+en code‑switch (PE/AI vocab) | 8 | 5–15s | "LP DPI 退出 IRR Cortex Anthropic" content |
| Numbers/dates/money | 6 | 5–10s | "二四年 11 月每股 ¥42.78" patterns |
| Long (paragraph) | 4 | 20–30s | tests segmentation + final reconciliation |
| Noisy environment | 2 | 10s | café / fan / keyboard background |

**Per‑action metrics:**

| Action | Primary metric | Secondary |
| --- | --- | --- |
| 1 (foundation) | first‑token latency, end‑of‑utterance latency | CER (regression check) |
| 2 (deterministic) | end‑of‑utterance latency on short utts; AI‑skip rate | CER on digit/date subset |
| 3 (custom LM) | CER on code‑switch subset | latency overhead per recognition (should be ≤+50ms) |

**A/B protocol:** for each action, run `asr-eval` with both configs (before / after) on the same corpus, two passes each (warm), `report.md` diff committed alongside the code change. Don't ship without delta numbers.

---

## 6. What NOT to do

- **Parallel Apple + sherpa with runtime fusion.** Tempting but no quality oracle. Use them as user‑switchable engines and let the eval harness decide which is "default" for the user's corpus. Adds runtime complexity for negligible accuracy beyond picking one.
- **Multi‑locale (zh+en) parallel `SFSpeechRecognizer` instances.** Apple gives no alignment information; merging two transcripts of the same audio without timestamps is worse than picking one. Skip.
- **LLM output cache.** Corrections corpus shows ~zero recurrence of identical inputs. Dictation is ad‑hoc speech, not template fills. Build cost > value.
- **Chunked AI streaming during recording (mid‑utterance LLM calls).** P‑1 already captures the benefit by starting AI on the last partial pre‑`finishStreaming`. Going further means N requests for N‑1 thrown away — rate‑limit suicide and worse latency.
- **Switching default LLM to a smaller model (Llama 3.1 8B) for short utts.** §c (deterministic skip) makes this redundant for short utterances and Qwen 3 32B's Chinese fluency matters for the long ones.
- **Custom dual‑pass: Apple Speech for streaming + sherpa SenseVoice for final.** This is what the v2.0 sherpa branch already does on its own. Mixing engines mid‑pipeline doubles audio resampling and creates two independent failure modes. If the user prefers Apple, keep it pure Apple; if they prefer sherpa, keep it pure sherpa. Don't braid.
- **Re‑enabling +6dB gain unconditionally on AirPods.** Already noted — should be device‑aware. Lumping this with Action 1's free wins is fine; standalone it's not worth a release.

---

## TL;DR

The Apple Speech path has one transformative knob unused (`SFCustomLanguageModelData`, −2 to −4% CER on code‑switch utterances) and a pile of free first‑token / end‑of‑utterance latency wins (pre‑warm, taskHint, debounce tuning, off‑main typeText). The pipeline's biggest waste is sending 26% of utterances through an LLM solely for "加。" — a deterministic prefilter + AI‑skip gate cuts ~700ms off short utterances at zero quality cost. Ship in order: Action 1 (free wins + measurement) → Action 2 (deterministic skip) → Action 3 (custom LM). Don't braid Apple+sherpa, don't cache LLM output, don't run dual‑locale recognizers.
