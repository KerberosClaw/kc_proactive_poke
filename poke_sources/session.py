#!/usr/bin/env python3
"""
活體對話尾巴（主人格那隻 Claude 跟他最近講了什麼）。

**這支是這次改版收編進來的第八個來源。** 舊版它的名字掛在註冊表裡、實際卻走後門：
設定檔寫了沒有作用、路徑走環境變數、讀取邏輯散在心跳腳本裡、壞掉的告警也是另外一段。
收編之後它跟其他來源一樣有設定、有健康狀態、有新鮮度，沒有例外。

兩個跟其他來源不同的宣告，都是真實差異、不是為了偷懶：
- `PLACEMENT = "tail"`：對話要放在提示詞**最後**。決策模型讀完所有料之後，最後看到的應該是
  「你們剛剛在講什麼」——那是接住餘韻的依據，不是又一種可以挑的題材。
- `SHARED_BUDGET = False`：對話有自己的長度上限，不跟其他料搶同一份預算。它是背景、
  不是題材；讓它跟七種料互相排擠，只會變成「今天日記寫比較長所以決策模型忘了你們在聊什麼」。
"""
from __future__ import annotations

import json
import os
from datetime import datetime
from pathlib import Path

import poke_io as io
from poke_sources import Block, empty, error, ok

READER = "session_tail"
ANGLE = None                 # 對話不是「題材」，是接住餘韻的底；不進選項清單
PLACEMENT = "tail"
SHARED_BUDGET = False
SCHEMA = {
    "project_dir": {"kind": "abspath"},          # 沒填就退回環境變數（相容既有安裝）
    "n": {"kind": "int", "min": 1, "max": 200},
    "byte_cap": {"kind": "int", "min": 1, "max": io.HARD_FILE_CAP},
}

DEFAULT_TURNS = 30
DEFAULT_CAP = 36000          # 約當舊版 MAX_CONTEXT_CHARS 12000 個中文字
TRANSCRIPT_TAIL_BYTES = 1048576   # 讀 transcript 只讀檔尾這麼多（檔可達數十 MB）
PIN_PLACEHOLDER = "PIN_ME"        # 還沒設定過的佔位符


def project_dir(src=None):
    """設定優先、環境變數其次（既有安裝把路徑放在 plist 的環境變數裡）。"""
    d = (src or {}).get("project_dir")
    if isinstance(d, str) and d:
        return Path(d).expanduser()
    return Path(os.environ.get("PERSONA_PROJECT_DIR", "~/.claude/projects/PIN_ME")).expanduser()


def latest_transcript(src=None):
    """pin 的專案目錄裡最新的 root .jsonl。

    決策模型自己的 throwaway session 不會落在這個目錄（它用專屬工作目錄、安裝時有防撞檢查），
    所以**不**靠提示詞內文特徵去猜哪個是決策模型的——那會誤傷真的在討論這套系統的對話。"""
    root = project_dir(src)
    if not root.is_dir():
        return None
    cands = [p for p in root.glob("*.jsonl")
             if p.is_file() and not p.is_symlink() and "subagents" not in p.parts]
    return max(cands, key=io.safe_mtime) if cands else None


def _read_tail_bytes(path: Path, nbytes: int) -> str:
    """只讀檔尾（大檔不吃爆記憶體）。丟掉被切半的首行。"""
    try:
        size = path.stat().st_size
        with open(path, "rb") as f:
            if size > nbytes:
                f.seek(size - nbytes)
                f.readline()
            return f.read().decode("utf-8", errors="replace")
    except OSError:
        return ""


def _extract_text(content) -> str:
    if isinstance(content, str):
        return content.strip()
    if isinstance(content, list):
        parts = []
        for b in content:
            if isinstance(b, dict) and b.get("type") == "text":
                t = b.get("text", "")
                if isinstance(t, str) and t:
                    parts.append(t)
        return "\n".join(parts).strip()
    return ""


def fmt_line(role, text, ts, now=None) -> str:
    """組一行對話。**帶時間戳**：決策模型 prompt 開頭有「現在幾點」，但每一則講於何時原本被丟掉，
    它因此只能靠印象猜（2026-07-28 把 18:22 的訊息說成「中午」）。

    當天只印 `HH:MM`、非當天補 `MM-DD`：對話 tail 動輒橫跨數小時到隔天，這種跨度下絕對時間
    比相對時間好讀（事件 sidecar 那側跨度小、選了相對時間，見 c9e7807——兩邊差異是刻意的）。
    時區固定台灣：prompt 第一行已經把台灣時間釘死，同一個 prompt 裡不該出現第二種時區。
    時間戳缺／壞 → 標明「時間不明」，**不要猜**（猜出來的時間正是這次要修的錯）。"""
    t = io.parse_iso(ts) if ts else None
    if t is None:
        return f"[{role} 時間不明] {text}"
    t = t.astimezone(io.TW_TZ)
    same_day = now is not None and t.date() == now.astimezone(io.TW_TZ).date()
    stamp = t.strftime("%H:%M") if same_day else t.strftime("%m-%d %H:%M")
    return f"[{role} {stamp}] {text}"


def read_turns(path: Path, n: int):
    """回最後 n 則 (role, text, ts) 真對話（ts＝該則的 RFC3339 字串，缺就 None）。畸形一律跳過、絕不拋。
    濾掉 subagent 回合（isSidechain），只留真的 user／assistant 文字。"""
    turns = []
    for line in _read_tail_bytes(path, TRANSCRIPT_TAIL_BYTES).splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            o = json.loads(line)
            if not isinstance(o, dict) or o.get("type") not in ("user", "assistant"):
                continue
            if o.get("isSidechain") is True:
                continue
            msg = o.get("message")
            if not isinstance(msg, dict):
                continue
            text = _extract_text(msg.get("content"))
            if not text:
                continue
            ts = o.get("timestamp")
            turns.append((msg.get("role", o["type"]), text, ts if isinstance(ts, str) else None))
        except (ValueError, TypeError, KeyError, AttributeError):
            continue
    return turns[-n:]


def read(src, ctx):
    root = project_dir(src)
    configured = PIN_PLACEHOLDER not in str(root)
    tp = latest_transcript(src)
    if tp is None:
        # 已設真實路徑卻讀不到＝斷鏈（專案目錄被搬／改名、活體換工作目錄）→ 要有訊號。
        # 還是佔位符＝根本沒配置過（測試／還沒接上）→ 不吵。
        return error() if configured else empty()

    n = int(src.get("n", DEFAULT_TURNS))
    cap = int(src.get("byte_cap", DEFAULT_CAP))
    turns = read_turns(tp, n)
    if not turns:
        return empty()
    lines = [fmt_line(r, t, ts, ctx.get("now") if ctx else None) for r, t, ts in turns]
    # 超長就從**最舊的**開始丟（保留最近幾輪；餘韻在尾巴、不在開頭）
    if len("\n".join(lines).encode("utf-8")) > cap:
        kept, used = [], 0
        for ln in reversed(lines):
            size = len(ln.encode("utf-8")) + 1
            if used + size > cap:
                break
            kept.append(ln)
            used += size
        lines = ["…（略過較早內容）"] + list(reversed(kept))
    fresh = datetime.fromtimestamp(io.safe_mtime(tp), io.TW_TZ).isoformat(timespec="seconds")
    return ok([Block("你跟他最近的真實對話（最新在最後）", lines)],
              facts={"turns": len(turns)}, fresh_at=fresh)
