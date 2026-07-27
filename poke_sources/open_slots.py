#!/usr/bin/env python3
"""筆記裡還沒填的欄位（掃指定目錄的筆記，把標了「待補」之類的行挑出來當話題種子）。

示範用途：人物筆記裡「這個人跟我什麼關係」還沒寫，那就是一個可以順口問的題目。
要掃什麼關鍵字走設定（`patterns`），跟「待補」這兩個字沒有綁定。"""
from __future__ import annotations

from datetime import datetime
from pathlib import Path

import poke_io as io
from poke_sources import Block, empty, error, ok

READER = "notes_open_slots"
ANGLE = "拿一個筆記裡還沒填的欄位當話題順口問（別每次都挑這種）"
SCHEMA = {
    "dir": {"kind": "abspath", "required": True},
    "patterns": {"kind": "patterns"},
    "n": {"kind": "int", "min": 1, "max": 100},
    "byte_cap": {"kind": "int", "min": 1, "max": io.HARD_FILE_CAP},
}


def read(src, ctx):
    root = Path(src["dir"])
    n, cap = int(src.get("n", 2)), int(src.get("byte_cap", 3072))
    patterns = src.get("patterns", ["待補"])
    if not isinstance(patterns, list) or not patterns \
            or not all(isinstance(x, str) and x for x in patterns):
        return error()
    files = io.list_md(root)
    if files is None:
        return error()

    matched = []
    for p in files:
        b = io.safe_read_bytes(root, p, io.HARD_FILE_CAP)
        if b is None:
            continue
        txt = io.decode(b)
        if any(pat in txt for pat in patterns):
            matched.append((p, txt))
    if not matched:
        return empty()

    matched.sort(key=lambda t: io.safe_mtime(t[0]), reverse=True)
    picks = matched[:n]
    per = max(1, cap // len(picks))      # 同 c10：不設硬 floor
    blocks, newest = [], None
    for p, txt in picks:
        hits = [ln.strip() for ln in txt.splitlines() if any(pat in ln for pat in patterns)]
        gap = io.cap_bytes("\n".join(hits), per).strip()
        if not gap:
            continue
        blocks.append(Block(f"待補的欄位（{p.stem}）", gap.splitlines()))
        mt = io.safe_mtime(p)
        newest = mt if newest is None else max(newest, mt)
    if not blocks:
        return empty()
    fresh = datetime.fromtimestamp(newest, io.TW_TZ).isoformat(timespec="seconds") if newest else None
    return ok(blocks, fresh_at=fresh)
