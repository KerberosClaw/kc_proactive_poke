#!/usr/bin/env python3
"""
位置（讀某個位置來源倒好的本地 JSON；契約形狀見 examples/）。

🔴 **只取地名＋時間＋新鮮度，絕不餵原始座標**：決策模型零工具、看座標無意義，還多洩一份敏感資料。
座標留在 JSON 裡給未來的地圖用途。
"""
from __future__ import annotations

import json
from pathlib import Path

import poke_io as io
from poke_sources import Block, empty, error, ok

READER = "location_context"
ANGLE = "順著他此刻在哪、今天跑了哪些地方——**當調味、不是播報**（「在公司窩十小時了你還好嗎」可以，「你 14:32 抵達公司」不行）"
SCHEMA = {
    "file": {"kind": "abspath", "required": True},
    "now_within_min": {"kind": "int", "min": 1, "max": 1440},
    "drop_after_min": {"kind": "int", "min": 1, "max": 1440},
}


def read(src, ctx):
    fp = Path(src["file"])
    b = io.safe_read_bytes(fp.parent, fp, io.HARD_FILE_CAP)
    if b is None:
        # 檔不存在＝bridge 還沒跑（不吵）；存在卻讀不到＝真的有問題
        return error() if fp.exists() else empty()
    try:
        data = json.loads(io.decode(b))
    except (ValueError, TypeError):
        return error()
    if not isinstance(data, dict):
        return error()
    meta = data.get("meta")
    if not isinstance(meta, dict) or meta.get("schema_version") != 1:
        return error()      # 版本不符／壞 meta → 當來源不可用（別硬解未知格式）

    now = ctx.get("now")
    if now is not None and now.tzinfo is None:
        now = now.replace(tzinfo=io.TW_TZ)
    now_within = int(src.get("now_within_min", 15))
    drop_after = int(src.get("drop_after_min", 120))
    blocks = []

    # ---- 當前位置（只在有名字時講；太舊整句 drop）----
    cur = data.get("current")
    if isinstance(cur, dict):
        name = cur.get("resolved_name")
        if isinstance(name, str) and name.strip():
            name = name.strip()
            ct = io.parse_iso(cur.get("captured_at"))
            if ct is None or now is None:
                blocks.append(Block("當前位置", [f"現在大概在「{name}」（時間不明）。"]))
            else:
                age_min = max(0.0, (now - ct).total_seconds() / 60.0)
                if age_min <= drop_after:
                    when = "現在" if age_min <= now_within else f"稍早（約 {int(round(age_min))} 分前）"
                    blocks.append(Block("當前位置", [f"{when}大概在「{name}」。"]))
                # else 太舊 → 不下當前位置那句（足跡仍可能有）

    # ---- 今天足跡（只名字＋時間，低信心標 hedge）----
    today = data.get("today")
    if isinstance(today, dict):
        stays = today.get("stays")
        if isinstance(stays, list) and stays:
            lines = []
            for stv in stays:
                if not isinstance(stv, dict):
                    continue
                nm = stv.get("name")
                if not (isinstance(nm, str) and nm.strip()):
                    continue
                fh, th = io.fmt_hm(stv.get("from")), io.fmt_hm(stv.get("to"))
                span = f" {fh}–{th}" if fh and th else (f" {fh}~" if fh else "")
                conf = stv.get("confidence")
                hedge = "（不太確定）" if isinstance(conf, (int, float)) \
                    and not isinstance(conf, bool) and conf < 0.4 else ""
                lines.append(f"- {nm.strip()}{span}{hedge}")
            if lines:
                blocks.append(Block("今天足跡", lines))

    if not blocks:
        # 讀得到、格式也對，但今天就是沒東西可講（他把回報關掉、或還沒動過）。
        # 這是正常空白、不是故障——兩者必須分得開，否則 bridge 掛掉沒人會發現。
        return empty()
    return ok(blocks, fresh_at=meta.get("fetched_at"))
