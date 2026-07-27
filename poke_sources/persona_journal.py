#!/usr/bin/env python3
"""決策模型自己那條人格 journal 的近況（只取每天的第一個有意義行＝摘要行）。"""
from __future__ import annotations

from datetime import datetime
from pathlib import Path

import poke_io as io
from poke_sources import Block, empty, error, ok

READER = "persona_journal_summaries"
ANGLE = "接上你們最近的敘事（前幾天在忙什麼、長出什麼梗）"
SCHEMA = {
    "dir": {"kind": "abspath", "required": True},
    "n": {"kind": "int", "min": 1, "max": 100},
    "byte_cap": {"kind": "int", "min": 1, "max": io.HARD_FILE_CAP},
}


def read(src, ctx):
    root = Path(src["dir"])
    n, cap = int(src.get("n", 5)), int(src.get("byte_cap", 1024))
    files = io.list_md(root)
    if files is None:
        return error()
    names = sorted(p.name for p in files if io.DATE8_RE.match(p.name))
    picks = names[-n:]
    if not picks:
        return empty()

    summaries, newest = [], None
    for nm in picks:
        b = io.safe_read_bytes(root, root / nm, 4096)
        if b is None:
            continue
        for ln in io.decode(b).splitlines():   # 第一個非空、非 `---` 的有意義行
            s = ln.strip()
            if s and s != "---":
                summaries.append(s)
                break
        mt = io.safe_mtime(root / nm)
        newest = mt if newest is None else max(newest, mt)
    if not summaries:
        return error()
    text = io.cap_bytes("\n".join(summaries), cap)
    fresh = datetime.fromtimestamp(newest, io.TW_TZ).isoformat(timespec="seconds") if newest else None
    return ok([Block("人格 journal 近況摘要", text.splitlines())], fresh_at=fresh)
