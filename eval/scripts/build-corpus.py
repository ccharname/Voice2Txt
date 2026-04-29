#!/usr/bin/env python3
"""Build the eval corpus from real correction pairs via macOS `say` TTS.

Reads ~/Library/Application Support/Voice2Txt/corrections.jsonl, classifies the
`final` (AI-cleaned) text into buckets, picks 30 entries that satisfy the
distribution required by RESEARCH-accuracy-perf §1+§5, and synthesizes WAVs
with `say -v Tingting` (16 kHz Float32 LE mono). For 2 of the clips assigned to
the `noisy` bucket, the synthesized audio is mixed with white noise via ffmpeg.

The script is idempotent: each run wipes eval/corpus/audio/*.wav and
eval/corpus/transcripts/*.txt before regenerating (preserving .gitkeep).

Distribution target (30 clips total):
  - 10 pure Chinese (5-10s)
  - 8 zh+en code-switch (PE/AI vocab, 5-15s)
  - 6 numbers/dates/money (5-10s)
  - 4 long paragraphs (20-30s)
  - 2 noisy-environment (10s; TTS + white noise overlay)

Stdlib only. Tools: `say`, `afinfo`, `ffmpeg` (sox optional, not used).
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Dict, List, Optional, Tuple

# ---------- Configuration ----------

CORRECTIONS_PATH = Path.home() / "Library" / "Application Support" / "Voice2Txt" / "corrections.jsonl"
EVAL_ROOT = Path(__file__).resolve().parent.parent  # eval/
CORPUS_AUDIO = EVAL_ROOT / "corpus" / "audio"
CORPUS_TRANSCRIPTS = EVAL_ROOT / "corpus" / "transcripts"

VOICE = "Tingting"  # Mandarin Chinese voice
SAMPLE_RATE = 16000
DATA_FORMAT = f"LEF32@{SAMPLE_RATE}"  # Float32 LE little-endian 16 kHz mono

TARGET_DISTRIBUTION = [
    ("pure-zh", 10),
    ("code-switch", 8),
    ("digits", 6),
    ("long", 4),
    ("noisy", 2),  # synthesized then overlaid with white noise
]

ASCII_LETTER_RE = re.compile(r"[A-Za-z]")
DIGIT_RE = re.compile(r"[0-9]+|[一二三四五六七八九十百千万]+%|¥")

# ---------- Classification ----------


def classify(text: str) -> str:
    """Map a cleaned-final text to one of: pure-zh, code-switch, digits, long, short."""
    if len(text) > 120:
        return "long"
    if DIGIT_RE.search(text):
        return "digits"
    if ASCII_LETTER_RE.search(text):
        return "code-switch"
    if len(text) >= 10:
        return "pure-zh"
    return "short"


def is_garbage(text: str) -> bool:
    """Filter the placeholder `(无有效内容，已过滤)` entries and empties."""
    if not text:
        return True
    bad = ["无有效内容", "已过滤", "（无", "(无"]
    return any(b in text for b in bad)


# ---------- Tool availability ----------


def have_tool(name: str) -> bool:
    return shutil.which(name) is not None


# ---------- Corpus selection ----------


def load_corrections(path: Path) -> List[Tuple[int, str]]:
    """Returns list of (line_index, final_text) for non-garbage entries."""
    if not path.exists():
        print(f"[error] corrections file not found at {path}", file=sys.stderr)
        sys.exit(1)
    out: List[Tuple[int, str]] = []
    with path.open("r", encoding="utf-8") as f:
        for idx, line in enumerate(f, start=1):
            line = line.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except json.JSONDecodeError:
                continue
            text = (obj.get("final") or "").strip()
            if is_garbage(text):
                continue
            out.append((idx, text))
    return out


def pick_corpus(
    pool: List[Tuple[int, str]],
    distribution: List[Tuple[str, int]],
) -> Tuple[List[Tuple[str, int, str]], List[str]]:
    """Pick `count` entries per bucket. Returns (selected, substitution_notes).

    selected is a list of (bucket, original_line_index, text) ordered by
    distribution declaration, deduplicated by (line_index).

    For bucket "noisy" we draw from any bucket (preferring `pure-zh`) since the
    noisy property is added at audio synthesis time.
    """
    by_bucket: Dict[str, List[Tuple[int, str]]] = {}
    for idx, text in pool:
        b = classify(text)
        by_bucket.setdefault(b, []).append((idx, text))

    selected: List[Tuple[str, int, str]] = []
    used_idx: set = set()
    notes: List[str] = []

    fallback_chain = {
        "pure-zh": ["pure-zh", "short", "code-switch"],
        "code-switch": ["code-switch", "pure-zh"],
        "digits": ["digits", "code-switch", "pure-zh"],
        "long": ["long", "code-switch", "pure-zh"],
        "noisy": ["pure-zh", "code-switch", "digits", "short", "long"],
    }

    for bucket, want in distribution:
        chain = fallback_chain[bucket]
        picked = 0
        for src in chain:
            if picked >= want:
                break
            for idx, text in by_bucket.get(src, []):
                if idx in used_idx:
                    continue
                selected.append((bucket, idx, text))
                used_idx.add(idx)
                picked += 1
                if src != bucket and bucket != "noisy":
                    notes.append(f"  - bucket={bucket}: substituted from src={src} (line {idx})")
                if picked >= want:
                    break
        if picked < want:
            notes.append(f"  - bucket={bucket}: only filled {picked}/{want} (no candidates left)")

    return selected, notes


# ---------- Synthesis ----------


def clean_dir_keep_gitkeep(d: Path) -> None:
    d.mkdir(parents=True, exist_ok=True)
    for entry in d.iterdir():
        if entry.name == ".gitkeep":
            continue
        if entry.is_file() or entry.is_symlink():
            entry.unlink()


def synth_say(text: str, out_wav: Path) -> bool:
    """Synthesize a single text to WAV via macOS `say`. Returns True on success."""
    cmd = [
        "say",
        "-v", VOICE,
        "--data-format", DATA_FORMAT,
        "--file-format", "WAVE",
        "-o", str(out_wav),
        text,
    ]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
    except subprocess.TimeoutExpired:
        print(f"[warn] say timed out for: {text[:40]!r}", file=sys.stderr)
        return False
    if proc.returncode != 0:
        print(f"[warn] say failed (rc={proc.returncode}): {proc.stderr.strip()[:200]}", file=sys.stderr)
        return False
    if not out_wav.exists() or out_wav.stat().st_size == 0:
        print(f"[warn] say produced empty file for: {text[:40]!r}", file=sys.stderr)
        return False
    return True


def get_duration_seconds(wav: Path) -> Optional[float]:
    try:
        proc = subprocess.run(["afinfo", str(wav)], capture_output=True, text=True, timeout=10)
    except Exception:
        return None
    if proc.returncode != 0:
        return None
    m = re.search(r"estimated duration:\s*([0-9.]+)\s*sec", proc.stdout)
    if m:
        return float(m.group(1))
    return None


def overlay_white_noise(input_wav: Path, output_wav: Path, snr_db: float = 10.0) -> bool:
    """Mix `input_wav` with white noise so signal RMS exceeds noise RMS by snr_db.

    Uses ffmpeg's `anoisesrc` filter. Output stays Float32 LE 16 kHz mono.
    """
    if not have_tool("ffmpeg"):
        return False
    # Map SNR ~10dB roughly: amplitude 0.05 over speech amplitude ~0.3-0.5 = ~SNR 12-16dB.
    # Tune to ~0.08 for somewhat-aggressive but still intelligible mix.
    noise_amplitude = 0.08
    cmd = [
        "ffmpeg", "-y", "-loglevel", "error",
        "-i", str(input_wav),
        "-filter_complex",
        f"anoisesrc=color=white:amplitude={noise_amplitude}:sample_rate={SAMPLE_RATE}[n];"
        f"[0:a][n]amix=inputs=2:duration=first:dropout_transition=0:weights=1 1[mix]",
        "-map", "[mix]",
        "-ac", "1",
        "-ar", str(SAMPLE_RATE),
        "-c:a", "pcm_f32le",
        str(output_wav),
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    if proc.returncode != 0:
        print(f"[warn] ffmpeg overlay failed: {proc.stderr.strip()[:300]}", file=sys.stderr)
        return False
    return output_wav.exists() and output_wav.stat().st_size > 0


# ---------- Build pipeline ----------


def main() -> int:
    if not have_tool("say"):
        print("[error] `say` not found — required for TTS synthesis on macOS.", file=sys.stderr)
        return 1
    if not have_tool("afinfo"):
        print("[warn] `afinfo` not found — duration totals will be unavailable.", file=sys.stderr)
    ffmpeg_ok = have_tool("ffmpeg")
    if not ffmpeg_ok:
        print("[warn] `ffmpeg` not found — `noisy` bucket will fall back to clean clips.", file=sys.stderr)

    pool = load_corrections(CORRECTIONS_PATH)
    print(f"[info] loaded {len(pool)} non-garbage entries from {CORRECTIONS_PATH.name}")

    # Pre-survey
    bucket_pop: Dict[str, int] = {}
    for _, text in pool:
        b = classify(text)
        bucket_pop[b] = bucket_pop.get(b, 0) + 1
    print(f"[info] pool buckets: {bucket_pop}")

    selected, notes = pick_corpus(pool, TARGET_DISTRIBUTION)
    if notes:
        print("[info] selection notes:")
        for n in notes:
            print(n)

    # Wipe previous corpus.
    clean_dir_keep_gitkeep(CORPUS_AUDIO)
    clean_dir_keep_gitkeep(CORPUS_TRANSCRIPTS)

    written: List[Tuple[str, int, str, Path, Path, Optional[float]]] = []
    nn = 0
    skipped_synth: List[Tuple[int, str]] = []

    # Iterate; if `say` fails on a particular line, skip and pick replacement
    # from the same bucket pool (greedy fallback).
    by_bucket_remaining: Dict[str, List[Tuple[int, str]]] = {}
    for idx, text in pool:
        b = classify(text)
        by_bucket_remaining.setdefault(b, []).append((idx, text))
    used_idx = {idx for _, idx, _ in selected}

    def take_replacement(bucket: str) -> Optional[Tuple[int, str]]:
        chain_for = {
            "pure-zh": ["pure-zh", "short", "code-switch"],
            "code-switch": ["code-switch", "pure-zh"],
            "digits": ["digits", "code-switch", "pure-zh"],
            "long": ["long", "code-switch", "pure-zh"],
            "noisy": ["pure-zh", "code-switch", "digits", "short", "long"],
        }[bucket]
        for src in chain_for:
            for idx, text in by_bucket_remaining.get(src, []):
                if idx in used_idx:
                    continue
                used_idx.add(idx)
                return idx, text
        return None

    queue: List[Tuple[str, int, str]] = list(selected)
    while queue:
        bucket, idx, text = queue.pop(0)
        nn += 1
        stem = f"{nn:02d}-{bucket}"
        wav_path = CORPUS_AUDIO / f"{stem}.wav"
        txt_path = CORPUS_TRANSCRIPTS / f"{stem}.txt"

        # Synthesize raw TTS to a temp path first.
        with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tmp:
            tmp_wav = Path(tmp.name)
        try:
            ok = synth_say(text, tmp_wav)
            if not ok:
                # Roll back this slot, pull a replacement from same bucket.
                skipped_synth.append((idx, text))
                nn -= 1
                rep = take_replacement(bucket)
                if rep is None:
                    print(f"[warn] no replacement for slot {bucket}", file=sys.stderr)
                    continue
                queue.insert(0, (bucket, rep[0], rep[1]))
                continue

            if bucket == "noisy" and ffmpeg_ok:
                if not overlay_white_noise(tmp_wav, wav_path):
                    # Fallback to clean.
                    shutil.copy2(tmp_wav, wav_path)
            else:
                shutil.copy2(tmp_wav, wav_path)
        finally:
            try:
                tmp_wav.unlink()
            except FileNotFoundError:
                pass

        # Write transcript.
        txt_path.write_text(text + "\n", encoding="utf-8")
        dur = get_duration_seconds(wav_path)
        written.append((bucket, idx, text, wav_path, txt_path, dur))

    if len(written) != 30:
        print(f"[warn] only produced {len(written)}/30 clips — check log for synthesis failures.", file=sys.stderr)

    # Summary
    print("\n[corpus summary]")
    print(f"  total clips: {len(written)}")
    total_dur = sum((d or 0) for _, _, _, _, _, d in written)
    print(f"  total audio duration: {total_dur:.1f}s")
    bucket_count: Dict[str, int] = {}
    for b, _, _, _, _, _ in written:
        bucket_count[b] = bucket_count.get(b, 0) + 1
    for b, c in bucket_count.items():
        print(f"  bucket {b}: {c}")
    print("\n[corpus index]")
    for b, idx, text, wav, _, dur in written:
        snippet = text if len(text) <= 50 else text[:47] + "..."
        dur_str = f"{dur:.1f}s" if dur is not None else "?"
        print(f"  {wav.name:>26}  src=line{idx:>4}  ({dur_str})  {snippet}")

    if skipped_synth:
        print("\n[skipped synthesis failures]")
        for idx, text in skipped_synth:
            print(f"  line {idx}: {text[:60]!r}")

    return 0 if len(written) == 30 else 1


if __name__ == "__main__":
    sys.exit(main())
