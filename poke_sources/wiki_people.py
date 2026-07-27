#!/usr/bin/env python3
"""人物頁（最近更新的 n 頁）。排序看 frontmatter 的 updated:，缺了才退回 mtime。"""
from __future__ import annotations

import re
from datetime import datetime
from pathlib import Path

import poke_io as io
from poke_sources import Block, empty, error, ok

READER = "wiki_people_recent"
ANGLE = "問候他最近常互動的人、或接他跟某個人之間的近況"
SCHEMA = {
    "dir": {"kind": "abspath", "required": True},
    "n": {"kind": "int", "min": 1, "max": 100},
    "byte_cap": {"kind": "int", "min": 1, "max": io.HARD_FILE_CAP},
}

_UPDATED_RE = re.compile(r"^updated:\s*(\d{4}-\d{2}-\d{2})", re.M)


def _sort_key(root, p: Path):
    """排序鍵：frontmatter `updated:` 優先、缺／壞才退 mtime。
    （git／rsync 會弄亂 mtime，frontmatter 才是語意上的最後更新。）"""
    mt = io.safe_mtime(p)
    b = io.safe_read_bytes(root, p, 2048)
    if b is not None:
        txt = io.decode(b)
        if txt.startswith("---"):           # 只認開頭 frontmatter 區段內的 updated（c11）
            fm_end = txt.find("\n---", 3)
            fm = txt[:fm_end] if fm_end != -1 else txt
            m = _UPDATED_RE.search(fm)
            if m:
                try:
                    datetime.strptime(m.group(1), "%Y-%m-%d")   # 拒不合法日期（2099-13-45）
                    return (m.group(1), mt)
                except ValueError:
                    pass
    try:
        d = datetime.fromtimestamp(mt).strftime("%Y-%m-%d") if mt > 0 else "0000-00-00"
    except (OSError, OverflowError, ValueError):
        d = "0000-00-00"
    return (d, mt)


def read(src, ctx):
    root = Path(src["dir"])
    n, cap = int(src.get("n", 2)), int(src.get("byte_cap", 3072))
    files = io.list_md(root)
    if files is None:
        return error()
    if not files:
        return empty()
    files.sort(key=lambda p: _sort_key(root, p), reverse=True)
    picks = files[:n]
    per = max(1, cap // len(picks))      # 同 c10：不設硬 floor
    blocks, newest = [], None
    for p in picks:
        b = io.safe_read_bytes(root, p, per)
        if b is None:
            continue
        text = io.cap_bytes(io.decode(b), per).strip()
        if not text:
            continue
        blocks.append(Block(f"人物頁 {p.stem}", text.splitlines()))
        mt = io.safe_mtime(p)
        newest = mt if newest is None else max(newest, mt)
    if not blocks:
        return error()
    fresh = datetime.fromtimestamp(newest, io.TW_TZ).isoformat(timespec="seconds") if newest else None
    return ok(blocks, fresh_at=fresh)
