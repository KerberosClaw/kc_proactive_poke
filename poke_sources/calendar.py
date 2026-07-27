#!/usr/bin/env python3
"""
行事曆（今天／明天有什麼事）。

讀的是外部腳本倒好的本地 JSON，**不自己叫 osascript**——那會讓蒐料層變成「會啟動 app、
可能卡住整個心跳」，而且 TCC 的請求者會變成另一支程式、要再授權一次。
照 ADR-001：外部腳本寫檔、蒐料層只讀檔（跟位置那條一樣的形狀）。

決策模型只看**今天與明天**。再遠的事現在講沒有溫度，只是報行程。

每本行事曆帶一個 `label`（「他自己的提醒」「伴侶的班表」…）——決策模型不知道「排班表」是誰的班，
不講明它會以為是他自己要上班。
"""
from __future__ import annotations

import json
from datetime import timedelta
from pathlib import Path

import poke_io as io
from poke_sources import Block, empty, error, ok

READER = "calendar_events"
ANGLE = ("順著他行事曆上的事（今天／明天有什麼、伴侶上不上班）——"
         "**當背景、不是報行程**（「你 b 明天早班喔，那你今晚別又搞到三點」可以，"
         "「你明天 09:00 有排班」不行）")
SCHEMA = {
    "file": {"kind": "abspath", "required": True},
    # 倒檔的腳本死掉之後，這個檔會停在原地、內容看起來完全正常。
    # 沒有這道門檻，決策模型會拿著三天前的行事曆講得像今天的事。
    "stale_after_min": {"kind": "int", "min": 1, "max": 10080},
}

DEFAULT_STALE_MIN = 240      # 倒檔預期每半小時跑一次；四小時沒動就是那支掛了


def read(src, ctx):
    fp = Path(src["file"])
    b = io.safe_read_bytes(fp.parent, fp, io.HARD_FILE_CAP)
    if b is None:
        # 檔不存在＝倒檔的還沒跑過（不吵）；存在卻讀不到＝真的有問題
        return error() if fp.exists() else empty()
    try:
        data = json.loads(io.decode(b))
    except (ValueError, TypeError):
        return error()
    if not isinstance(data, dict):
        return error()
    meta = data.get("meta")
    if not isinstance(meta, dict) or meta.get("schema_version") != 1:
        return error()          # 版本不符／壞 meta → 當來源不可用，別硬解未知格式

    now = ctx.get("now")
    generated = io.parse_iso(meta.get("generated_at"))
    if now is not None and generated is not None:
        stale_after = int(src.get("stale_after_min", DEFAULT_STALE_MIN))
        age_min = (now - generated).total_seconds() / 60.0
        if age_min > stale_after:
            # 舊到不能用。當 ERROR 不當「沒事」——這樣它會進來源狀態、決策模型看得到，
            # 而不是安靜地少一種料。
            return error()

    today = ctx["today_iso"]
    tomorrow = (now + timedelta(days=1)).strftime("%Y-%m-%d") if now is not None else None

    buckets = {today: [], tomorrow: []}
    cals = data.get("calendars")
    if not isinstance(cals, list):
        return error()
    for c in cals:
        if not isinstance(c, dict):
            continue
        label = c.get("label") or c.get("name") or "行事曆"
        for e in c.get("events") or []:
            if not isinstance(e, dict):
                continue
            start, title = e.get("start"), e.get("title")
            if not isinstance(start, str) or not isinstance(title, str) or not title.strip():
                continue
            day, _, hm = start.partition(" ")
            if day not in buckets or buckets[day] is None:
                continue
            buckets[day].append(f"- [{label}] {hm.strip()} {title.strip()}")

    blocks = []
    for day, name in ((today, "今天"), (tomorrow, "明天")):
        lines = buckets.get(day) or []
        if lines:
            blocks.append(Block(f"行事曆（{name}）", sorted(lines)))
    if not blocks:
        # 讀得到、也夠新，就是今明兩天沒事。這是正常空白、不是故障。
        return empty()
    return ok(blocks, fresh_at=meta.get("generated_at"))
