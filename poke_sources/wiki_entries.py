#!/usr/bin/env python3
"""生活日記（wiki raw/entries，只收嚴格日期檔名、取最新 n 天）。"""
from __future__ import annotations

from pathlib import Path

import poke_io as io
from poke_sources import Block, empty, error, ok

READER = "wiki_entries_latest"
ANGLE = "接住他最近生活裡發生的事、順著那個餘韻聊"
SCHEMA = {
    "dir": {"kind": "abspath", "required": True},
    "n": {"kind": "int", "min": 1, "max": 100},
    "byte_cap": {"kind": "int", "min": 1, "max": io.HARD_FILE_CAP},
}


def read(src, ctx):
    root = Path(src["dir"])
    n, cap = int(src.get("n", 2)), int(src.get("byte_cap", 3072))
    files = io.list_md(root)
    if files is None:
        return error()
    names = sorted(p.name for p in files if io.DATE8_RE.match(p.name))
    picks = names[-n:]
    if not picks:
        return empty()
    # 不設硬 floor：floor 會突破 byte_cap 且餓死後段來源（c10）
    per = max(1, cap // len(picks))
    blocks, newest = [], None
    for nm in picks:
        b = io.safe_read_bytes(root, root / nm, per)
        if b is None:
            continue
        text = io.cap_bytes(io.decode(b), per).strip()
        if not text:
            continue
        blocks.append(Block(f"生活日記 {nm}", text.splitlines()))
        mt = io.safe_mtime(root / nm)
        newest = mt if newest is None else max(newest, mt)
    if not blocks:
        return error()
    from datetime import datetime
    fresh = datetime.fromtimestamp(newest, io.TW_TZ).isoformat(timespec="seconds") if newest else None
    return ok(blocks, fresh_at=fresh)
