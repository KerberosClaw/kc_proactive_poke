#!/usr/bin/env python3
"""
persona_corpus —— 把「他現在的狀況」撈成一份給主人格看的東西。

## 為什麼有這支

主人格原本是被指示「去讀那份設定檔、看有哪些來源、再照每條的路徑自己把檔撈出來」。
於是同一批料有兩套讀法：決策模型走蒐料層（有路徑防護、新鮮度、預算、健康狀態），
主人格自己 cat 一個 JSON 然後自己解讀。兩套讀法就有兩個地方會各自漂掉——2026-07-26
「位置沒被用到」就是這樣，兩邊原因不同、得分別修。

這支讓主人格叫一句就拿到**跟決策模型一模一樣**的那份料，包含哪些來源這輪是壞的。

## 用法

    persona_corpus.py                 給人看的（主人格開聊前掃一眼就是跑這個）
    persona_corpus.py --json          結構化，要自己處理時用
    persona_corpus.py --source 位置    只看某一個來源（比對 id 或 reader 名）
    persona_corpus.py --list          有哪些來源、各自健康如何

設定檔預設走環境變數 `POKE_CORPUS_CONFIG`，也可以 `--config <路徑>` 指定。

## 這支不做什麼

不碰網路、不碰金鑰、不寫任何東西。它就是蒐料層的一個唯讀出口。
"""
from __future__ import annotations

import argparse
import json
import os
import sys
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import poke_corpus  # noqa: E402
from poke_io import parse_iso  # noqa: E402

TW = timezone(timedelta(hours=8))
_STATUS_LABEL = {"OK": "正常", "EXPECTED_ABSENT": "沒有資料（正常）", "ERROR": "讀不到（異常）"}


def _load(path):
    if not path:
        print("沒有設定檔：請設環境變數 POKE_CORPUS_CONFIG 或加 --config <路徑>", file=sys.stderr)
        return None
    cfg = poke_corpus.load_config(path)
    if cfg is None:
        print(f"設定檔讀不了或格式不合法：{path}", file=sys.stderr)
    return cfg


def _fresh_txt(fresh_at, now):
    """把新鮮度講成人話。時間戳壞掉就不講，別給錯的安全感。"""
    if not fresh_at:
        return ""
    dt = parse_iso(fresh_at)
    if dt is None:
        return ""
    mins = int((now - dt.astimezone(TW)).total_seconds() // 60)
    if mins < 0:
        return ""
    if mins < 60:
        return f"（{mins} 分鐘前的資料）"
    if mins < 60 * 24:
        return f"（{mins // 60} 小時前的資料）"
    return f"（{mins // 1440} 天前的資料）"


def render_human(c, now) -> str:
    out = []
    if c.context:
        out.append(c.context)
    if c.tail:
        out.append(c.tail)

    fresh_lines = []
    for r in c.sources:
        if r.out.status == "OK" and r.out.fresh_at:
            note = _fresh_txt(r.out.fresh_at, now)
            if note:
                fresh_lines.append(f"- {r.id} {note}")
    if fresh_lines:
        out.append("## 資料新鮮度\n" + "\n".join(fresh_lines))

    # 壞掉的來源一定要講。少一種料跟那種料壞掉，看起來一模一樣——
    # 不寫出來的話，偵測壞掉只能靠哪天有人覺得「它怎麼最近都不提位置」。
    broken = [r.id for r in c.sources if r.out.status == "ERROR"]
    if broken:
        out.append("## ⚠️ 這些來源讀不到（不是他今天沒這件事，是資料沒進來）\n"
                   + "\n".join(f"- {b}" for b in broken))
    if c.blind:
        out.append("## ⚠️ 所有語料來源都讀不到——現在等於沒有他的現況，別憑印象講")
    if not out:
        return "（這輪沒有任何可用的料）"
    return "\n\n".join(out)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(
        prog="persona_corpus.py",
        description="把他現在的狀況撈成一份給主人格看的東西（唯讀、不碰網路）。")
    ap.add_argument("--config", default=os.environ.get("POKE_CORPUS_CONFIG", ""),
                    help="蒐料設定檔路徑（預設讀環境變數 POKE_CORPUS_CONFIG）")
    ap.add_argument("--json", action="store_true", help="輸出結構化 JSON")
    ap.add_argument("--source", metavar="ID", help="只看某一個來源（比對 id 或 reader 名）")
    ap.add_argument("--list", action="store_true", help="列出有哪些來源與各自的健康狀態")
    a = ap.parse_args(argv)

    cfg = _load(a.config)
    if cfg is None:
        return 2
    now = datetime.now(TW)
    if a.source:
        cfg = dict(cfg, sources=[s for s in cfg.get("sources", [])
                                 if isinstance(s, dict)
                                 and a.source in (s.get("id"), s.get("reader"))])
        if not cfg["sources"]:
            print(f"找不到來源：{a.source}", file=sys.stderr)
            return 2
    try:
        c = poke_corpus.collect(cfg, now)
    except Exception as e:                      # noqa: BLE001 —— 這支是唯讀出口，壞了就講清楚、別噴 traceback
        print(f"蒐料失敗：{type(e).__name__}: {e}", file=sys.stderr)
        return 1

    if a.list:
        print(f"{'來源':<20}{'讀取方式':<28}{'狀態'}")
        for r in c.sources:
            print(f"{r.id:<20}{r.reader:<28}{_STATUS_LABEL.get(r.out.status, r.out.status)}")
        return 0
    if a.json:
        print(json.dumps({
            "generated_at": now.isoformat(timespec="seconds"),
            "context": c.context,
            "conversation": c.tail,
            "angles": c.angles,
            "health": c.health,
            "blind": c.blind,
            "facts": c.facts,
            "sources": [{"id": r.id, "reader": r.reader, "status": r.out.status,
                         "fresh_at": r.out.fresh_at,
                         "blocks": [{"title": b.title, "lines": list(b.lines)} for b in r.out.blocks]}
                        for r in c.sources],
        }, ensure_ascii=False, indent=2))
        return 0
    print(render_human(c, now))
    return 0


if __name__ == "__main__":
    sys.exit(main())
