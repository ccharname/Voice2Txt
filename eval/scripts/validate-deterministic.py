#!/usr/bin/env python3
"""validate-deterministic.py

Mirror of `DeterministicPostProcessor` (Voice2Txt/Services/TextProcessor.swift)
used to evaluate skip-rate and similarity against the existing AI-corrected
final on the live corrections.jsonl. Stdlib-only so it runs anywhere.

Inputs:
    ~/Library/Application Support/Voice2Txt/corrections.jsonl
    (override with --path)

Output: a 5-line summary suitable for human eyeballing.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path
from typing import List, Tuple


# ─────────────────────────────────────────────────────────────────────────────
# Mirror of DeterministicPostProcessor
# ─────────────────────────────────────────────────────────────────────────────

FILLER_BOUNDARY = r"[\s，。！？、；：,.!?;:]"
FILLER_WORDS = ["嗯", "呃", "啊", "那个", "就是说"]

FILLER_REGEXES = [
    re.compile(rf"(^|{FILLER_BOUNDARY}){re.escape(w)}({FILLER_BOUNDARY}|$)")
    for w in FILLER_WORDS
]

# Repeated single CJK chars: "我我我想" → "我想".
# Python's re does not support \x{...}, use direct unicode range.
REPEAT_REGEX = re.compile(r"([一-鿿])\1+")

# ITN rules — mirror of itnRules in Swift, in the same order.
ITN_RULES: List[Tuple[re.Pattern, str]] = [
    (re.compile(r"(?:20)?二零二四年"), "2024年"),
    (re.compile(r"(?:20)?二零二五年"), "2025年"),
    (re.compile(r"(?:20)?二零二六年"), "2026年"),
    (re.compile(r"百分之(\d+)"), r"\1%"),
    (re.compile(r"每股(\d+)\.(\d+)"), r"每股¥\1.\2"),
    (re.compile(r"(\d+)块钱"), r"¥\1"),
]


def remove_fillers(s: str) -> str:
    for rgx in FILLER_REGEXES:
        prev = None
        while prev != s:
            prev = s
            s = rgx.sub(r"\1\2", s)
    s = s.replace("  ", " ")
    return s.strip()


def collapse_repeats(s: str) -> str:
    return REPEAT_REGEX.sub(r"\1", s)


def apply_vocab(s: str, pairs: List[Tuple[str, str]]) -> str:
    # pairs are (variant, canonical), longest variant first
    for variant, canonical in pairs:
        if variant and variant in s:
            s = s.replace(variant, canonical)
    return s


def apply_itn(s: str) -> str:
    for rgx, tmpl in ITN_RULES:
        s = rgx.sub(tmpl, s)
    return s


def deterministic_process(raw: str, vocab_pairs: List[Tuple[str, str]]) -> Tuple[str, bool, bool]:
    text = raw
    text = remove_fillers(text)
    text = collapse_repeats(text)
    text = apply_vocab(text, vocab_pairs)
    text = apply_itn(text)
    changed = text != raw
    has_ascii_letter = any(c.isascii() and c.isalpha() for c in text)
    can_skip = (len(text) <= 40) and (not has_ascii_letter) and (not changed)
    return text, changed, can_skip


# ─────────────────────────────────────────────────────────────────────────────
# Levenshtein (stdlib)
# ─────────────────────────────────────────────────────────────────────────────

def levenshtein(a: str, b: str) -> int:
    if a == b:
        return 0
    if len(a) < len(b):
        a, b = b, a
    if not b:
        return len(a)
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        curr = [i] + [0] * len(b)
        for j, cb in enumerate(b, 1):
            cost = 0 if ca == cb else 1
            curr[j] = min(curr[j - 1] + 1, prev[j] + 1, prev[j - 1] + cost)
        prev = curr
    return prev[-1]


def normalized_similarity(a: str, b: str) -> float:
    if not a and not b:
        return 1.0
    d = levenshtein(a, b)
    return 1.0 - d / max(len(a), len(b), 1)


# ─────────────────────────────────────────────────────────────────────────────
# Vocabulary loader
# ─────────────────────────────────────────────────────────────────────────────

def load_vocab(path: Path) -> List[Tuple[str, str]]:
    if not path.exists():
        return []
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return []
    pairs: List[Tuple[str, str]] = []
    for entry in data:
        canonical = entry.get("term", "")
        for variant in entry.get("misheard", []) or []:
            if variant:
                pairs.append((variant, canonical))
    pairs.sort(key=lambda p: len(p[0]), reverse=True)
    return pairs


# ─────────────────────────────────────────────────────────────────────────────
# Main
# ─────────────────────────────────────────────────────────────────────────────

def main() -> int:
    parser = argparse.ArgumentParser()
    default_corr = Path(os.path.expanduser(
        "~/Library/Application Support/Voice2Txt/corrections.jsonl"
    ))
    default_vocab = Path(os.path.expanduser(
        "~/Library/Application Support/Voice2Txt/vocabulary.json"
    ))
    parser.add_argument("--path", type=Path, default=default_corr)
    parser.add_argument("--vocab", type=Path, default=default_vocab)
    args = parser.parse_args()

    if not args.path.exists():
        print(f"corrections.jsonl not found at {args.path}", file=sys.stderr)
        return 1

    vocab_pairs = load_vocab(args.vocab)

    total = 0
    skipped = 0
    changed_count = 0
    sims: List[float] = []
    pure_match_with_final = 0  # det.text == final exactly

    with args.path.open("r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except Exception:
                continue
            raw = obj.get("raw", "")
            final = obj.get("final", "")
            if not raw:
                continue
            total += 1
            det_text, changed, can_skip = deterministic_process(raw, vocab_pairs)
            if can_skip:
                skipped += 1
            if changed:
                changed_count += 1
            sims.append(normalized_similarity(det_text, final))
            if det_text == final:
                pure_match_with_final += 1

    if total == 0:
        print("no entries", file=sys.stderr)
        return 1

    skip_pct = 100.0 * skipped / total
    chg_pct = 100.0 * changed_count / total
    avg_sim = sum(sims) / len(sims)

    # Histogram buckets for similarity
    buckets = [0, 0, 0, 0, 0]  # <0.5, 0.5–0.7, 0.7–0.85, 0.85–0.95, >=0.95
    for s in sims:
        if s < 0.5:
            buckets[0] += 1
        elif s < 0.7:
            buckets[1] += 1
        elif s < 0.85:
            buckets[2] += 1
        elif s < 0.95:
            buckets[3] += 1
        else:
            buckets[4] += 1

    print(f"entries: {total}  vocab-pairs: {len(vocab_pairs)}")
    print(f"canSkipLLM: {skipped}/{total} ({skip_pct:.1f}%)   det.changed: {changed_count}/{total} ({chg_pct:.1f}%)")
    print(f"avg similarity(det.text, final): {avg_sim:.3f}   exact-match-with-final: {pure_match_with_final}/{total} ({100.0*pure_match_with_final/total:.1f}%)")
    print(f"sim histogram  <0.5: {buckets[0]}   0.5–0.7: {buckets[1]}   0.7–0.85: {buckets[2]}   0.85–0.95: {buckets[3]}   ≥0.95: {buckets[4]}")
    print(f"interpretation: rows where canSkipLLM=true would bypass the LLM entirely; high similarity to `final` means deterministic alone got close to AI output")

    return 0


if __name__ == "__main__":
    sys.exit(main())
