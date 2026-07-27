#!/usr/bin/env python3
"""工作 journal（今天／明天各一檔，檔名 YYYYMMDD.md）。"""
from __future__ import annotations

from pathlib import Path

import poke_io as io
from poke_sources import Block, empty, error, ok

READER = "local_journal_daily"
ANGLE = "工作同仇敵愾：關心進度、一起罵、幫他打氣、或提醒某條線該收尾了"
SCHEMA = {
    "dir": {"kind": "abspath", "required": True},
    "days": {"kind": "days"},
    "head_lines": {"kind": "int", "min": 0, "max": 100},
    "tail_bytes": {"kind": "int", "min": 1, "max": io.HARD_FILE_CAP},
}

_LABEL = {"today": "今天", "tomorrow": "明天"}


def read(src, ctx):
    root = Path(src["dir"])
    if not root.is_dir():          # 目錄本身缺（typo／搬家）＝硬 ERROR，不是「今天沒寫」
        return error()
    head_lines = int(src.get("head_lines", 3))
    tail_bytes = int(src.get("tail_bytes", 3072))
    days = src.get("days", ["today"])
    if not isinstance(days, list):
        return error()

    blocks, any_err, newest = [], False, None
    for d in days:
        ymd = ctx["today8"] if d == "today" else ctx["tomorrow8"] if d == "tomorrow" else None
        if ymd is None:
            continue
        f = root / f"{ymd}.md"
        # 單一 fd 同快照讀 head+tail（c8），head 夾到 tail 起點前不重疊（a5）
        win = io.safe_read_window(root, f, 4096, tail_bytes)
        if win is None:
            if f.exists():         # 存在卻讀不到（權限／密文／不穩）＝ERROR；不存在＝正常缺
                any_err = True
            continue
        head_b, tail_b, size = win
        tail_txt = io.decode(tail_b).strip()
        if size <= tail_bytes:     # 小檔：tail 已含全文
            lines = tail_txt.splitlines()
        else:
            head = io.decode(head_b).splitlines()[:head_lines]
            lines = [ln for ln in head if ln.strip()] + ["…"] + tail_txt.splitlines()
        lines = [ln for ln in lines if ln.strip()] or []
        if not lines:              # 檔存在但空（editor 建了沒寫）→ 當缺、不塞空 block（R3 A3）
            continue
        blocks.append(Block(f"工作 journal（{_LABEL.get(d, d)} {ymd}）", lines))
        mt = io.safe_mtime(f)
        newest = mt if newest is None else max(newest, mt)

    if blocks:
        from datetime import datetime
        fresh = datetime.fromtimestamp(newest, io.TW_TZ).isoformat(timespec="seconds") if newest else None
        return ok(blocks, fresh_at=fresh)
    return error() if any_err else empty()
