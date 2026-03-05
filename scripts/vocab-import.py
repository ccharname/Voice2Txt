#!/usr/bin/env python3
"""
vocab-import.py — 从 Obsidian vault + macOS 联系人提取词汇，写入 imports.json。
Voice2Txt App 启动时自动合并到 vocabulary.json。

用法:
  python3 vocab-import.py                          # 默认 vault 路径
  python3 vocab-import.py --vault ~/obsidian/2024  # 指定 vault
  python3 vocab-import.py --dry-run                # 只打印，不写文件
"""

import json
import re
import subprocess
import sys
from pathlib import Path
from argparse import ArgumentParser

DEFAULT_VAULT = Path.home() / "obsidian" / "2024"
OUTPUT_DIR = Path.home() / "Library" / "Application Support" / "Voice2Txt"
OUTPUT_FILE = OUTPUT_DIR / "imports.json"

# 过滤规则：跳过这些 wikilink 目标
SKIP_PATTERNS = [
    re.compile(r"/"),                 # 路径
    re.compile(r"^Recording "),       # 录音
    re.compile(r"\.\w{2,4}$", re.I), # 带扩展名
    re.compile(r"^\d"),              # 数字开头
    re.compile(r"@"),                # 含 @
    re.compile(r"[，。！？、]"),       # 含标点（句子不是词）
    re.compile(r"\["),               # 嵌套 wikilink 语法残留
    re.compile(r"\*"),               # markdown 格式
    re.compile(r"^Sum-"),            # 聚合页
    re.compile(r"^p-\d"),           # 项目编号
    re.compile(r"#"),                # 含锚点
    re.compile(r"\s{2,}"),           # 含多个空格
    re.compile(r"^[a-z]"),           # 小写字母开头的英文（变量/文件名，非专有名词）
    re.compile(r"[\u4e00-\u9fff]{5,}"),  # ≥5 个连续汉字（笔记标题，非词汇）
]

# 长度限制
MAX_WIKILINK_LEN = 12

# 人名文件过滤
PEOPLE_SKIP = {"花名册", "过程", "deathnote", "Sum-people", "人脉网络项目"}


def extract_people_names(vault: Path) -> set[str]:
    """从 Work/people/ 目录提取人名。"""
    people_dir = vault / "Work" / "people"
    if not people_dir.exists():
        return set()

    names = set()
    for f in people_dir.iterdir():
        if not f.suffix == ".md":
            continue
        stem = f.stem
        # 跳过非人名文件
        if stem in PEOPLE_SKIP:
            continue
        # 跳过日期开头的会议记录文件（如 "0731 张姝娜 0930"）
        if re.match(r"^\d{4}\s", stem):
            continue
        names.add(stem)
    return names


def extract_wikilinks(vault: Path) -> dict[str, int]:
    """从 vault 扫描 [[wikilink]]，返回 {目标: 出现次数}。"""
    counts: dict[str, int] = {}
    md_files = list(vault.rglob("*.md"))

    for md in md_files:
        # 跳过系统目录
        try:
            rel = md.relative_to(vault)
        except ValueError:
            continue
        if str(rel).startswith("99-System/"):
            continue

        try:
            text = md.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue

        for match in re.finditer(r"\[\[([^\]|]+?)(?:\|[^\]]+)?\]\]", text):
            target = match.group(1).strip()
            if not target or len(target) > MAX_WIKILINK_LEN:
                continue
            if any(p.search(target) for p in SKIP_PATTERNS):
                continue
            counts[target] = counts.get(target, 0) + 1

    return counts


def extract_contacts() -> set[str]:
    """从 macOS 联系人提取姓名（通过 contacts CLI）。"""
    try:
        result = subprocess.run(
            ["contacts", "-lf", "%n"],
            capture_output=True, text=True, timeout=10
        )
        if result.returncode != 0:
            return set()
        names = set()
        for line in result.stdout.splitlines():
            name = line.strip()
            if name and len(name) >= 2 and len(name) <= 20:
                names.add(name)
        return names
    except (FileNotFoundError, subprocess.TimeoutExpired):
        return set()


def build_entries(
    people: set[str],
    wikilinks: dict[str, int],
    contacts: set[str],
) -> list[dict]:
    """合并所有来源，去重，构建 VocabularyEntry 格式。"""
    seen: set[str] = set()
    entries: list[dict] = []

    def add(term: str):
        if term in seen or len(term) < 2:
            return
        seen.add(term)
        entries.append({
            "term": term,
            "misheard": [],
            "source": "import",
            "weight": 1.0,
            "hitCount": 0,
            "lastSeen": "",
        })

    # 人名优先（最有价值）
    for name in sorted(people):
        add(name)

    # 高频 wikilink（≥3 次引用才算有价值的术语）
    for target, count in sorted(wikilinks.items(), key=lambda x: -x[1]):
        if count >= 3:
            add(target)

    # 联系人补充
    for name in sorted(contacts):
        add(name)

    return entries


def main():
    parser = ArgumentParser(description="Voice2Txt vocabulary importer")
    parser.add_argument("--vault", type=Path, default=DEFAULT_VAULT)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    vault = args.vault
    if not vault.exists():
        print(f"Vault not found: {vault}", file=sys.stderr)
        sys.exit(1)

    print(f"Scanning vault: {vault}")

    people = extract_people_names(vault)
    print(f"  People names: {len(people)}")

    wikilinks = extract_wikilinks(vault)
    print(f"  Wikilinks (unique): {len(wikilinks)}")

    contacts = extract_contacts()
    print(f"  Contacts: {len(contacts)}")

    entries = build_entries(people, wikilinks, contacts)
    print(f"  Total entries: {len(entries)}")

    if args.dry_run:
        for e in entries:
            print(f"    {e['term']}")
        return

    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    with open(OUTPUT_FILE, "w", encoding="utf-8") as f:
        json.dump(entries, f, ensure_ascii=False, indent=2)
    print(f"Written to: {OUTPUT_FILE}")


if __name__ == "__main__":
    main()
