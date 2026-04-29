# Voice2Txt ASR Baseline Report — 2026-04-29

Generated: 2026-04-29T03:49:47+00:00  
Corpus: 30 clips synthesized from `corrections.jsonl` (line indices preserved in {NN}-{bucket}.wav stems)  
Harness: `eval/swift run asr-eval run`  

## ⚠️ TTS Caveat (read first)

**This baseline runs on TTS-synthesized speech (`say -v Tingting` 16 kHz Float32),** not real human dictation. The user wouldn't manually record 30 clips, so we drove macOS's built-in Mandarin voice from the `final` (AI-cleaned) text in 283 real correction pairs.

**Implications:**
- Apple Speech CER on TTS audio is **artificially low** vs real-user dictation — TTS output has cleaner phonemes, no disfluencies, no AirPods/room reverb, no co-articulation noise.
- Engines that share lineage with TTS data (Apple's neural vocoder family, possibly Whisper) may also benefit asymmetrically.
- **Relative deltas between engines are still meaningful**, and **relative deltas across config changes (Action 1 → 2 → 3) measured on this same corpus will be meaningful** — that's the use case.
- Absolute CER numbers here should NOT be compared to published real-speech benchmarks (LibriSpeech, AISHELL, etc.).
- For the noisy bucket (clips 29 & 30): TTS audio mixed with white noise via `ffmpeg anoisesrc=color=white:amplitude=0.08`. Real cafe/babble noise has different spectral characteristics — this is a stand-in.

Re-run on real recordings before drawing absolute conclusions. Use this for **A/B deltas** between Actions 1/2/3.

## Summary (per engine)

| Engine | Scored | Errored | Avg CER | Avg WER | p50 first-token | p95 first-token | p50 total (ms) | p95 total (ms) | Total cost |
|--------|--------|---------|---------|---------|-----------------|-----------------|----------------|----------------|------------|
| apple | 30 | 0 | 10.88% | 209.58% | - | - | 378 | 2143 | $0.0000 |
| elevenlabs | 30 | 0 | 7.95% | 140.72% | - | - | 1366 | 3717 | $0.0390 |
| sherpa | 30 | 0 | 6.82% | 289.22% | 483 | 525 | 2344 | 7857 | $0.0000 |

## Per-bucket CER breakdown

| Bucket | apple CER | elevenlabs CER | sherpa CER |
|--------|---|---|---|
| pure-zh | 5.75% (n=10) | 1.77% (n=10) | 2.74% (n=10) |
| code-switch | 15.10% (n=8) | 12.05% (n=8) | 13.49% (n=8) |
| digits | 12.93% (n=6) | 15.00% (n=6) | 4.17% (n=6) |
| long | 13.66% (n=4) | 6.34% (n=4) | 10.18% (n=4) |
| noisy | 7.99% (n=2) | 4.55% (n=2) | 1.72% (n=2) |

## Failures and skipped engines

- No per-item failures across executed engines (apple 30/30, sherpa 30/30, elevenlabs 30/30).
- **Note**: the `asr-eval` process exited with SIGSEGV (139) **after** writing `results.json` and `report.md`. The crash occurred during deinit (likely sherpa-onnx static destructor). All 90 result rows are present and intact; the segfault did not affect data integrity. Worth filing a follow-up if the harness will be invoked from CI.

**Engine availability at run time:**

- Engines that executed: apple, elevenlabs, sherpa
- `openai`: SKIPPED — `OPENAI_API_KEY` not in macOS keychain under any of `openai-api-key`, `openai`, `OPENAI_API_KEY`, `openai-key`. Re-run `cd eval && OPENAI_API_KEY=... swift run asr-eval run --engines openai` once configured.
- `apple`: ran successfully — Speech Recognition permission was already granted to the shell. (If a future run shows every apple item failing with `authorization not granted`, grant Terminal Speech Recognition under System Settings → Privacy & Security → Speech Recognition.)

## On the WER numbers (read before quoting)

Avg WER is **>100% on every engine** because WER tokenises by whitespace, and Chinese reference text has no spaces — a 12-character zh sentence is "1 word" in the reference, but if the hypothesis inserts any space (e.g. around English tokens) WER shoots into the thousands of percent. **Use CER for Chinese-dominant corpora.** WER is informative only on the pure-English-tokens subset (none here). Future iterations should treat WER as a side channel, not a primary metric.

## Corpus index (30 clips)

| # | File | Bucket | Reference text |
|---|------|--------|----------------|
| 01 | `01-pure-zh.wav` | pure-zh | 下步还要做什么工作？还有什么事情要做吗？ |
| 02 | `02-pure-zh.wav` | pure-zh | 是的，举一反三，把它应用在我们的整个体系上。 |
| 03 | `03-pure-zh.wav` | pure-zh | 那我希望你再分析一下他那个视频，就刚才看那个视频，他着重强调的一些点实际上是这个项目的一个精华。 |
| 04 | `04-pure-zh.wav` | pure-zh | 记者要更新版本号了，要不然谁知道是不是更新了。 |
| 05 | `05-pure-zh.wav` | pure-zh | 测试一下输出，测试一下输出。现在还是停留在一个悬浮窗在聆听最后的结果，认色之后输出到最后框。 |
| 06 | `06-pure-zh.wav` | pure-zh | 这块需要有一些共识，怎么促进？我觉得你说的有道理，但是怎么样让大家习惯或熟悉这个流程？ |
| 07 | `07-pure-zh.wav` | pure-zh | 从这件事情上，我们应该有一个教训，就是没有调查的那种发言权，必须得实事求是，从实际出发。 |
| 08 | `08-pure-zh.wav` | pure-zh | 因为是一个整体，完全用它的配置，整体性会好。 |
| 09 | `09-pure-zh.wav` | pure-zh | 有一个就是现在搭配使用的这一周。 |
| 10 | `10-pure-zh.wav` | pure-zh | 输入啊，就是没有输入。 |
| 11 | `11-code-switch.wav` | code-switch | 现在你看一下这个 Log 实现的还是没有这个流失输出，他还是有提示窗一直在这儿。咱们说的这个输出是要在写入的那个光标所在的对话框里去输出，而不是在一个悬浮... |
| 12 | `12-code-switch.wav` | code-switch | 出现一个问题，就是我们说的几个ABC的训练计划有超级组，但是在实际过程中并没有按照超级组输入，是按照没有训练间歇的组数。 |
| 13 | `13-code-switch.wav` | code-switch | 出现了一个问题，咱们现在输入的三个计划，A、B、C三个计划中间有超级组的安排，但是时间输入的不是超级组，是没有训练间歇的。 |
| 14 | `14-code-switch.wav` | code-switch | 现在把咱们的ABC锻炼计划写到Tanner这个里面。 |
| 15 | `15-code-switch.wav` | code-switch | 是给我检查一下那个 SUI 的服务的版本是否需要更新。 |
| 16 | `16-code-switch.wav` | code-switch | 提示我研究一下那个多Agent。 |
| 17 | `17-code-switch.wav` | code-switch | 看一下刚才那条Log。 |
| 18 | `18-code-switch.wav` | code-switch | 把这份整理为一个沟通稿，目的是为了让大家对这个事情有一个共识，第二个就是去掉AI。 |
| 19 | `19-digits.wav` | digits | 我没有看到流媒体的输入流失输入，这个1.2版本还是一直在停，最后润色之后才输出。 |
| 20 | `20-digits.wav` | digits | 没有实现呢，而且版本是1.3亿。 |
| 21 | `21-digits.wav` | digits | 当成一个非常重要的记忆写进去，记住：第10，地球上有60亿人，我们要善于站在地球的肩上。 |
| 22 | `22-digits.wav` | digits | 测试一下现在的情况，使用的模型是LLaMA 3.37705，设置啥东西，反正就是一个很好的模型吧。 |
| 23 | `23-digits.wav` | digits | 这样，咱们再把当前的版本1.52这个版本做一些首尾的更新，主要是...他的这个可靠性和美观度方面做一个全面的收尾，测试收尾，然后作为1.5版本的一个发布。 |
| 24 | `24-digits.wav` | digits | 图片中这个版本的排版是最好的，请你做一个参考，然后增加一个市级立项。原图没有体现实体立项，然后参考之后画一个，咱们是V2。 |
| 25 | `25-long.wav` | long | 今天在软测待了半天，跟蔡伟、王威还有肜豪峰讨论关于专家、关于OKR的事。会后回来我有一点感受：软测现在缺一个"议事"的流程。很多工作推进时，都不是一个通过... |
| 26 | `26-long.wav` | long | 不是的，我是觉得现在是缺少一个酝酿的过程。还不只是开会，就是大家没有一个方法论，没有一个共识去形成一件事情从问题的提出到最后找到答案、形成解决方案这个共识... |
| 27 | `27-long.wav` | long | 以后不再把所有事挤在一个会里，分三类：  1. 低经通报会：按阅读财务和业务数据，会前书面发，会上不念材料，只讨论异常项和需要决定的，按照各自分管线条做点... |
| 28 | `28-long.wav` | long | 就是念的时间稍微长一点之后，这个输入的动态它就卡住了，似乎往下流了。然后就是出现就是卡在那儿了，有时候会卡在那个输入点不动了，然后后面完整的一个句子出来，... |
| 29 | `29-noisy.wav` | noisy | 现在没有输入，再松开。 |
| 30 | `30-noisy.wav` | noisy | 绽放开之前没有任何输入，而且那个光标在不断地变化，不是吗？ |

## Per-item rows (engine × clip)

Full per-row data is in `eval/output/results.json` and `eval/output/report.md`. The auto-generated `report.md` next to this baseline has the same per-item table as the harness produced.

## Next steps (per RESEARCH-accuracy-perf-2026-04 §4)

This report locks the baseline that Actions 2 and 3 will diff against. Per §4:

- **Action 1 (S, ship first):** taskHint=.dictation, pre-warm SFSpeechRecognizer + Groq, cull `contextualStrings` to top-50, debounce 0.25s→0.10s, finishStreaming 5s→1.5s, typeText off main thread. Expected: first-token −500ms cold, end-of-utterance −150ms warm, no CER change. Re-run **this exact corpus** post-change and diff against this baseline.
- **Action 2 (M):** Deterministic post-processor + ITN — new `Services/DeterministicPostProcessor.swift`, gate AI call when input is short and untouched. Expected: end-of-utterance −500–1000ms on 30–40% of utterances. Diff CER on `digits` bucket here.
- **Action 3 (M):** Custom Language Model via `SFCustomLanguageModelData`. Expected: −2 to −4% CER on `code-switch` bucket here. Headline accuracy win.

**Protocol** (§5): for each action, run `asr-eval` with both configs (before/after), two passes warm. Commit `report.md` diff alongside the code change.

---

_Generated by `eval/scripts/build-corpus.py` + `swift run asr-eval`. Baseline data: `eval/output/results.json`._