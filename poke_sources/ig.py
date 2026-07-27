#!/usr/bin/env python3
"""
IG 排程狀態（今天那篇發了沒）。

這支跟其他來源不一樣的地方：它不只是「話題」，還帶一個**可行動的提醒**——今天有排程
但還沒發，就該戳他一句。舊版把這件事拆在三個地方（來源回一個特殊形狀的狀態、決策模型提示詞
特判、送出前再補一句機械保底），所以 IG 是整層唯一不長得像其他來源的東西。

新版：**IG 的所有知識都住這一支**——怎麼解析、狀態怎麼判、提醒句怎麼寫、怎麼偵測決策模型
是不是已經自己講過了。核心只認一個通用概念：「這個來源有沒有提醒要送」。之後要加行事曆
提醒、待辦提醒，照抄這支的 reminder() 就好，核心一行都不用改。

🔴 隱私框界（對抗驗證 P0-5 / P1-6 / P2-2，別拆）：
- 起點＝**完全相等**的 H2 標題，終點＝下一個 `^## `。只 parse 這一段的單一表格，
  永遠掃不到底下的 backlog／個人朋友圈／NSFW 段。
- 平台欄精確 `== IG`；日期欄錨定 YYYY-MM-DD；狀態欄需完整 token `posted`。
- **只取日期與類型，絕不取內文／連結／備註**（防注入 + 防私密內容外洩）。
"""
from __future__ import annotations

import re
from pathlib import Path

import poke_io as io
from poke_sources import Out

READER = "ig_status"
SINGLETON = True          # 整份設定最多一個（否則兩個來源各報各的狀態、提醒會打架）
ANGLE = None              # 提醒不是「話題」，走 reminder() 這條路、不進選項清單
SCHEMA = {
    "file": {"kind": "abspath", "required": True},
    "section": {"kind": "str"},
    "max_remind_per_day": {"kind": "int", "min": 0, "max": 20},
}

DEFAULT_MAX_REMIND = 2


# ============================================================================
# 解析
# ============================================================================
def _cells(row):
    """切表格欄位。跳脫過的 `\\|` 先換佔位符再切、切完還原 → 欄位不位移。
    只去頭尾各一個框線 pipe：strip("|") 會把尾端空欄一起吃掉→欄數少一、誤判壞列（R5）。"""
    s = row.replace("\\|", "\x00")
    if s.startswith("|"):
        s = s[1:]
    if s.endswith("|"):
        s = s[:-1]
    return [c.replace("\x00", "|").strip() for c in s.split("|")]


def read(src, ctx):
    fp = Path(src["file"])
    mr = src.get("max_remind_per_day", DEFAULT_MAX_REMIND)
    max_remind = mr if isinstance(mr, int) and not isinstance(mr, bool) and 0 <= mr <= 20 \
        else DEFAULT_MAX_REMIND
    base = {"status": "UNKNOWN", "today_type": None, "max_remind_per_day": max_remind}

    b = io.safe_read_bytes(fp.parent, fp, io.HARD_FILE_CAP)
    if b is None:
        return Out("ERROR", (), base, None)
    try:
        truncated = fp.stat().st_size > io.HARD_FILE_CAP   # 檔超上限：今天那列可能落在視窗外
    except OSError:
        truncated = False

    lines = io.decode(b).splitlines()
    section = str(src.get("section", "## 公開（FB / IG）")).strip()
    start = next((i for i, ln in enumerate(lines) if ln.strip() == section), None)
    if start is None:
        return Out("ERROR", (), base, None)
    end = next((j for j in range(start + 1, len(lines)) if re.match(r"^##\s", lines[j])), len(lines))
    today = ctx["today_iso"]

    body = [ln.strip() for ln in lines[start + 1:end] if ln.strip().startswith("|")]
    if not body:      # 段內沒表格＝沒排程、不提醒
        return Out("OK", (), dict(base, status="NOT_POSTED"), None)

    # 由 header 欄名定位欄位；固定 index 在使用者插欄／重排後會讀錯欄、把已發誤判成未發（R3 R1）。
    # 精確比對而非 startswith：「狀態備註」排在「狀態」前面時會取錯欄（R4）。
    ci = None
    for row in body:
        c = _cells(row)
        if "日期" in c and "平台" in c and "狀態" in c:
            ci = {"date": c.index("日期"), "plat": c.index("平台"),
                  "stat": c.index("狀態"), "type": c.index("類型") if "類型" in c else None}
            break
    if ci is None:    # 有表格列卻找不到可辨識 header → 格式不明，別用固定 index 亂讀
        return Out("ERROR", (), base, None)
    need = max(ci["date"], ci["plat"], ci["stat"], ci["type"] if ci["type"] is not None else 0) + 1

    found_today = today_malformed = any_unposted = False
    unposted_type = None
    for row in body:
        c = _cells(row)
        if len(c) < need:        # 欄數不足＝疑似漂移／壞列
            m0 = io.ISO_DATE_RE.match(c[ci["date"]]) if len(c) > ci["date"] else None
            plat = c[ci["plat"]] if len(c) > ci["plat"] else ""
            if m0 and m0.group(1) == today and plat == "IG":
                today_malformed = True   # 只認「今天且確為 IG」的壞列（同段其他平台壞列不汙染，R4 A4）
            continue
        date_cell, plat_cell, status_cell = c[ci["date"]], c[ci["plat"]], c[ci["stat"]]
        type_cell = c[ci["type"]] if ci["type"] is not None else ""
        if plat_cell in ("平台", "") or set(date_cell) <= set("-: "):
            continue             # header／分隔列
        m = io.ISO_DATE_RE.match(date_cell)
        if not m or m.group(1) != today or plat_cell != "IG":
            continue
        found_today = True       # 今天的 IG 列全部聚合、不取任一（c5/a2）
        tt = "".join(ch for ch in type_cell if ch.isprintable()).strip()[:40]
        st = re.split(r"[（(]", status_cell.replace("*", ""), 1)[0].strip().lower()
        if re.sub(r"[^a-z]", "", st) == "posted":    # 完整 token；不吃 unposted／not posted
            continue
        if not any_unposted:
            any_unposted, unposted_type = True, (tt or "未標類型")

    if today_malformed:          # 今天有壞掉的 IG 列（可能是漏掉的未發）→ 別被合法列遮掩
        return Out("ERROR", (), base, None)
    if found_today and any_unposted:
        return Out("OK", (), dict(base, status="NOT_POSTED", today_type=unposted_type), None)
    if truncated and end >= len(lines):   # 檔截斷且該段延伸到視窗盡頭 → 別武斷（R4）
        return Out("ERROR", (), base, None)
    if found_today:              # 今天的 IG 列全部已發
        return Out("OK", (), dict(base, status="POSTED"), None)
    return Out("OK", (), dict(base, status="NOT_POSTED"), None)   # 沒今天的列＝沒排程


# ============================================================================
# 餵給決策模型的一行 + 框界（核心照抄進提示詞，不自己拼字）
# ============================================================================
def brief(facts):
    """回 (狀態行, 給決策模型的分寸提示)。facts 為 None 時當狀態未知。"""
    facts = facts or {}
    status, tt = facts.get("status"), facts.get("today_type")
    line = {
        "POSTED": "今天 IG 已發。",
        "NOT_POSTED": "今天 IG 還沒發" + (f"；今日排程：{tt}。" if tt else "。"),
    }.get(status, "今天 IG 狀態未知。")
    # 只有「今天有排程但還沒發」才邀決策模型自然織進去；其餘（已發／未知／沒排程）別提 IG。
    if status == "NOT_POSTED" and tt:
        hint = ("（今天這篇還沒發——順著話題自然提他一句「該發了喔」就好，像損友順口提醒；"
                "別硬塞、別每則都念，一天提一兩次就夠。你提了系統就不會再補；"
                "你沒提、他又還沒發，系統才補一句保底。）")
    else:
        hint = "（IG 狀態給你當背景參考、不用特別提。）"
    return line, hint


# ============================================================================
# 提醒（核心只認這個通用介面：該不該補、補什麼、決策模型是不是已經自己講了）
# ============================================================================
_KW_RE = re.compile(r"insta|限動|限時動態|貼文|發文|po\s*文", re.IGNORECASE)
# 「IG」token；CJK 沒有詞界，用左右非字母夾（避開 big／dig／signal 裡的 ig）
_TOKEN_RE = re.compile(r"(?<![a-z])ig(?![a-z])")
# 隱式「發那則貼文」：發/放/PO/上傳/貼 與 照片/相簿/圖/張/篇 相鄰（≤6 字、不跨句）。
# 涵蓋決策模型不帶關鍵字的說法（「要發哪張」——2026-07-22 實測到的軟性雙念）。
_POST_RE = re.compile(
    r"(?:發|放|po|post|上傳|貼)[^。！？!?\n]{0,6}(?:照片|相[簿本]|圖|張|篇)"
    r"|(?:照片|相[簿本]|圖|張|篇)[^。！？!?\n]{0,6}(?:發|放|po|post|上傳|貼)",
    re.IGNORECASE,
)


def mentioned(msg, facts=None):
    """決策模型這則有沒有自己把 IG 提醒織進去了。
    傾向「寧可判有提到（漏補保底）也別誤判沒提到（雙念）」——雙念比偶爾漏念惱人。"""
    if not msg:
        return False
    if _TOKEN_RE.search(msg.lower()) or _KW_RE.search(msg) or _POST_RE.search(msg):
        return True
    tt = (facts or {}).get("today_type")
    if tt:                                   # 決策模型原樣點名今日排程類型（非通用佔位）也算提到了
        t = tt.strip()
        if len(t) >= 2 and t not in ("未標類型", "未標", "未知") and t in msg:
            return True
    return False


def reminder(facts):
    """今天有排程且還沒發 → 回 (提醒句, 每日上限)；否則 None。"""
    facts = facts or {}
    if facts.get("status") != "NOT_POSTED" or not facts.get("today_type"):
        return None          # 沒排程的日子不提醒（排程表沒列 ≠ 漏發）
    return f"對了 IG 今天那篇（{facts['today_type']}）還沒發喔", facts.get(
        "max_remind_per_day", DEFAULT_MAX_REMIND)
