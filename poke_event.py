#!/usr/bin/env python3
"""
persona proactive poke — 事件決策模型（到達／離開命名地點）

跟心跳決策模型（poke_tick.py）的分工：
  心跳決策模型：每 30 分被 launchd 叫醒、自己找話題
  事件決策模型：被 event bridge 在「到達／離開命名地點」當下叫醒、只講這件事

**共用安全骨架、不共用判斷邏輯**：
  共用 → 同一把 poke.lock、同一份當日 log（ceiling 與去重的帳）、安靜時段、熔斷、
         at-most-once（送前先落 last_send）、`POKE:` fail-safe、送出管道、人格聲音
  自己的 → 事件新鮮度、同地點冷卻、自己的每日額度與最小間隔、事件專屬的提問框架
  **不吃** → 短窗密度（burst_blocked），理由見下

為什麼事件不吃短窗密度（BURST_WINDOW_H=4h／BURST_MAX=3）：那個籃子是心跳決策模型的節奏在填的。
心跳每 40 分就想講一次，四小時的窗裡它自己就把三格用滿——實測 2026-08-03 上午 06:03／07:04／
08:04 之後，09 點那格沒有 poke，正是同一道閘門把心跳自己也擋了一次。事件決策模型被迫共用同一個
籃子，位子就永遠是滿的：實測 `last_event_send_ts` 從 07-30 18:14 卡到 08-03 一動也沒動，
期間位置事件照常落檔、水位照常推進，每一則都停在這道閘門前，**連模型都沒被叫過**。
（那天 11:56 到達事件進來時，窗內是 08:04／10:05／11:06 剛好 3 則。）

拿掉它不等於沒有節制：事件本來就有自己的每日額度（EVENT_DAILY_MAX）與最小間隔
（EVENT_GAP_MIN），加上同地點冷卻（SAME_PLACE_MIN）與新鮮度（FRESH_MIN），共用的
DAILY_CEILING 也還在。burst 的 fail-safe 那一半（台帳讀不到就擋）也沒掉——上一道
`sends_today` 的 ERROR 分支已經涵蓋同一件事。

⚠️ 已知代價：短窗密度原本**順帶**擋住「事件緊接在心跳後面發出」。拿掉之後，事件有可能在
心跳剛講完的一分鐘內再送一則（EVENT_GAP_MIN 只比對事件自己上一則，比不到心跳那支）。
要收斂就是讓那道間隔改看共用的 last_send——但那會讓「不同地點可以立刻連發」不再成立
（`tests/run_poketest11.sh` 的 E4b 正是鎖這條），屬於另一次拍板，這次刻意沒做。

為什麼共用 log 不會造成「假 cooldown」：心跳決策模型從歷史拿三樣東西——今天發幾則（總量）、
今天講過什麼（去重素材）、上次有人發話是何時（min-gap）。前兩者共用是**我們要的**（免得
心跳決策模型等一下又講一次「你到公司啦」）；第三者共用也是對的（你剛被講過話）。

為什麼不在 log 行裡加「哪個決策模型發的」標記：`ENTRY_RE` 是 `^(ts)\t(.*)$`，第三個 tab 欄位
會被吃進訊息本文、污染餵給心跳決策模型的去重素材，還會被 append_poke 原樣重寫回檔案。
帳改走本檔自己的狀態檔，對既有解析器零風險。

為什麼不另立 system prompt：人格聲音是 SSOT（poke_system_prompt.md ＋ 人格那邊的
voice_spec.md），兩個決策模型該是同一隻熊；差異只在「這次要講什麼」，那屬於提問、不屬於人格。

🔴 永不持金鑰：event bridge 以 clearEnv 起這支，本檔開機再自己斷言一次（雙保險——
   不變式該自我防衛，不是靠上游的註解）。
"""
from __future__ import annotations

import fcntl
import json
import os
import sys
from datetime import datetime, timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import poke_tick as pt  # noqa: E402  —— 重用安全骨架，不複製

# ── 事件決策模型自己的設定 ───────────────────────────────────────────────────────
EVENT_DIR = Path(os.environ.get("POKE_EVENT_DIR", "~/.local/share/proactive-poke/events")).expanduser()
FRESH_MIN = pt._tune("event_fresh_min", "POKE_EVENT_FRESH_MIN", 30, 1, 1440)
SAME_PLACE_MIN = pt._tune("event_same_place_min", "POKE_EVENT_SAME_PLACE_MIN", 180, 0, 1440)
SCHEMA_VERSION = 1

# 自己的帳（刻意不進共用 log 行，見檔頭）
CURSOR_FILE = pt.STATE_DIR / "event_cursor"                 # 最後處理到的 received_at
COUNT_FILE = pt.STATE_DIR / "event_poke_count"              # "YYYYMMDD\tN"
LAST_SEND_FILE = pt.STATE_DIR / "last_event_send_ts"        # 事件決策模型自己的最小間隔用
ANNOUNCED_FILE = pt.STATE_DIR / "event_announced.json"      # {"kind:name": iso} 同地點冷卻用


def _assert_no_secrets() -> None:
    """不變式自我防衛：決策模型這一側永不持金鑰。上游用 clearEnv 起我們，但別靠上游記得。"""
    leaked = sorted(k for k in os.environ if k.startswith(("WHEREBEAR_", "SUPABASE_")))
    if leaked:
        pt.notify("🔴", f"persona event 決策模型：環境含不該有的金鑰變數 {', '.join(leaked[:3])} —— 已中止")
        sys.exit(3)


# ── 事件檔讀取 ───────────────────────────────────────────────────────────────
def _read_events(dt: datetime) -> list[dict]:
    """讀今天＋昨天的事件檔（跨午夜），回按 received_at 排序的清單。畸形行一律跳過、絕不拋。"""
    out: list[dict] = []
    for d in (dt, dt - timedelta(days=1)):
        p = EVENT_DIR / f"events_{pt.today_str(d)}.jsonl"
        try:
            text = p.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        for line in text.splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                ev = json.loads(line)
            except ValueError:
                continue
            if not isinstance(ev, dict) or ev.get("schema_version") != SCHEMA_VERSION:
                continue
            # 認得版本就處理。**刻意不寫死有哪些 kind** —— 寫死的話，接第二種事件源
            # （天氣、行事曆快到了、家裡電器狀態）就得回來改這支，而事件這條路本來的價值
            # 就是「外面寫一行檔、這裡零改動」。要求只有三個：有 kind、有名字、有時間。
            if not ev.get("kind") or not ev.get("name") or _recv(ev) is None:
                continue
            if _event_time(ev) is None:      # 沒有「事件發生在什麼時候」就沒辦法判新鮮度
                continue
            out.append(ev)
    # 🔴 用解析後的 datetime 排序／比對，不是字串：不同時區寫法（+08:00 vs Z）與不同精度
    # （秒 vs 毫秒）字串比大小會給錯答案，而事件檔的產生者未來未必只有一個。
    out.sort(key=_recv)
    return out


def _recv(ev: dict) -> datetime | None:
    return pt._parse_ts(str(ev.get("received_at", "")))


def _read_cursor() -> str:
    return (pt._read(CURSOR_FILE) or "").strip()


def _write_cursor(v: str) -> bool:
    return pt._write(CURSOR_FILE, v)


def _read_count(dt: datetime) -> int:
    raw = (pt._read(COUNT_FILE) or "").strip()
    if "\t" not in raw:
        return 0
    day, n = raw.split("\t", 1)
    if day != pt.today_str(dt):
        return 0
    try:
        return max(0, int(n))
    except ValueError:
        return 0


def _write_count(dt: datetime, n: int) -> bool:
    return pt._write(COUNT_FILE, f"{pt.today_str(dt)}\t{n}")


def _read_announced() -> dict:
    try:
        d = json.loads(pt._read(ANNOUNCED_FILE) or "{}")
        return d if isinstance(d, dict) else {}
    except ValueError:
        return {}


def _event_time(ev: dict) -> datetime | None:
    """事件所描述的那一刻——用來判新鮮度。

    刻意不用 received_at：離線佇列補傳會在幾小時後才把舊的到達寫進資料庫，那時候
    received_at 是「剛剛」，但事情其實是早上發生的。

    通用欄位是 `at`；`arrived_at` / `departed_at` 是位置事件的既有寫法，繼續認。
    新的事件源只要寫 `at` 就好，不用管這裡有哪些相容分支。"""
    for key in ("at", "departed_at" if ev.get("kind") == "departure" else "arrived_at"):
        t = pt._parse_ts(str(ev.get(key) or ""))
        if t is not None:
            return t
    return None


def _fmt_dwell(sec) -> str:
    if not isinstance(sec, (int, float)) or sec <= 0:
        return ""
    m = int(sec // 60)
    return f"{m // 60} 小時 {m % 60} 分" if m >= 60 else f"{m} 分鐘"


# ── 提問（人格聲音走共用 system prompt，這裡只給「這次要講什麼」）─────────────
def build_event_prompt(ev: dict, dt: datetime, count: int, prev_msgs: list[str],
                       y_msgs: list[str], corpus_text: str) -> str:
    when = _event_time(ev)
    ago = int((dt - when).total_seconds() // 60) if when else None
    # 事件可以自己帶一句話說發生了什麼（`headline`）——這樣接新的事件源不用回來改這裡。
    # 沒帶的話才走位置事件的內建說法（既有的到達／離開，維持原樣）。
    headline = ev.get("headline")
    if not isinstance(headline, str) or not headline.strip():
        if ev["kind"] == "arrival":
            headline = f"他剛到了「{ev['name']}」"
        elif ev["kind"] == "departure":
            d = _fmt_dwell(ev.get("dwell_s"))
            headline = f"他剛離開「{ev['name']}」" + (f"，在那待了 {d}" if d else "")
        else:
            headline = f"發生了一件事：{ev['kind']}／{ev['name']}"
    headline = headline.strip()
    if ago is not None:
        headline += f"（約 {ago} 分鐘前）"

    # 去重素材與心跳決策模型同一份、同一種排版（帶相對時間）——共用帳就該共用呈現
    dedup = "\n".join(pt._dedup_line(x, dt) for x in prev_msgs) or "（近期還沒敲過）"
    if y_msgs:
        dedup += "\n昨天敲過的：\n" + "\n".join(f"- {m}" for m in y_msgs[-6:])
    corpus = (corpus_text or "").strip() or "（本次沒有可用的額外脈絡）"

    return f"""現在時間（台灣）：{dt.strftime('%Y-%m-%d %H:%M %A')}

# 剛發生的事
{headline}

# 節奏 state
- 今天已主動敲：{count} 次（天花板 {pt.DAILY_CEILING}）
- 今天已經敲過這些（別重複、也別把同一件事換句話再講一次）：
{dedup}

# 其他脈絡（工作 / 生活 / 人物 / IG…）
{corpus}

---
你是被上面那件**剛發生的事**叫醒的，不是例行巡邏。
就這件事講一句——可以順著上面的脈絡調侃或關心，但**別報時、別當播報機**。
判斷要不要講：這件事本身無聊（例行通勤、剛講過類似的、沒什麼好說）就別講，寧可安靜。
要發 → 輸出**一行**、以 `{pt.SEND_MARKER}` 開頭（例：`{pt.SEND_MARKER} 又窩回家啦？`）。
不發 → 輸出 {pt.SENTINEL}。
🔴 只有整段輸出「開頭」就是 `{pt.SEND_MARKER}` 才會送；只取你這一行、後面別接說明。"""


# ── 主流程 ───────────────────────────────────────────────────────────────────
def run() -> int:
    _assert_no_secrets()
    dt = pt.now_tw()

    # 共用安全骨架（便宜的閘門全部排在模型呼叫之前）
    if pt.in_quiet_hours(dt):
        return 0
    if pt.circuit_open(dt):
        return 0

    events = _read_events(dt)
    if not events:
        return 0
    cursor = pt._parse_ts(_read_cursor())
    fresh_unseen = [e for e in events if cursor is None or _recv(e) > cursor]
    if not fresh_unseen:
        return 0

    # 水位一律推到最新（就算下面決定不講，也不要下次又從頭看一遍）
    newest = fresh_unseen[-1]
    _write_cursor(_recv(newest).isoformat())

    # 只回應最新那一則：連著三個事件擠進來時，講最舊的那個很怪
    ev = newest
    when = _event_time(ev)
    if when is None or (dt - when).total_seconds() > FRESH_MIN * 60:
        return 0                       # 過期事件（離線佇列補傳最常見）→ 靜靜吞掉

    # 同地點冷卻（這條刻意歸事件決策模型自己：邏輯跟心跳那套不一樣）
    ann = _read_announced()
    akey = f"{ev['kind']}:{ev['name']}"
    prev = pt._parse_ts(str(ann.get(akey, "")))
    if prev is not None and (dt - prev).total_seconds() < SAME_PLACE_MIN * 60:
        return 0

    # 自己的額度與間隔
    if _read_count(dt) >= pt.EVENT_DAILY_MAX:
        return 0
    my_last = pt._parse_ts((pt._read(LAST_SEND_FILE) or "").strip())
    if my_last is not None and 0 <= (dt - my_last).total_seconds() < pt.EVENT_GAP_MIN * 60:
        return 0

    # 共用總天花板（讀台帳、不讀 log —— 同心跳決策模型，理由見 poke_tick 台帳那段）
    count, acct = pt.sends_today(dt)
    if acct == "ERROR":
        pt.log_failure(dt, "[EVENT][LEDGER-UNREADABLE] 送出台帳讀不到 → 本輪停送")
        return 0
    if count >= pt.DAILY_CEILING:
        return 0
    # 🔴 刻意不吃 burst_blocked（短窗密度 BURST_WINDOW_H/BURST_MAX）—— 見檔頭「為什麼事件不吃短窗密度」。
    prev_msgs = [(ts, m) for ts, m in pt.read_recent(dt, pt.DEDUP_WINDOW_H)]

    # 蒐料：共用同一份 config、同一個 gather（不另開來源、不進註冊表）
    corpus_text, ig, _ = pt._gather_dry(dt) if pt.POKE_CORPUS_CONFIG else ("", {}, 2)

    out = pt.run_claude(build_event_prompt(ev, dt, count, prev_msgs, None, corpus_text))
    if out is None:
        pt.bump_error_and_maybe_alert(dt)
        return 0
    msg = pt.parse_gate(out)
    if msg is None:
        pt.set_errors(0)
        return 0

    # 長流程可能跨午夜／跨進安靜時段 → 過期就 drop（同輪詢決策模型）
    send_dt = pt.now_tw()
    if pt.in_quiet_hours(send_dt) or pt.today_str(send_dt) != pt.today_str(dt):
        return 0

    # at-most-once：兩個標記都落下才送（共用的 last_send 讓輪詢決策模型退讓、自己的管自己的間隔）
    if not pt.write_last_send(send_dt) or not pt._write(LAST_SEND_FILE, send_dt.isoformat(timespec="seconds")):
        pt.log_failure(send_dt, f"[EVENT][NO-MARKER-SKIP] {msg}")
        pt.bump_error_and_maybe_alert(send_dt)
        return 0

    if pt.notify(pt.POKE_EMOJI, msg):
        pt.set_errors(0)
        ann[akey] = send_dt.isoformat(timespec="seconds")
        pt._write(ANNOUNCED_FILE, json.dumps(ann, ensure_ascii=False))
        _write_count(send_dt, _read_count(send_dt) + 1)
        if not pt.append_poke(send_dt, msg):     # 寫進共用 log：輪詢決策模型的 ceiling／去重才吃得到
            pt.log_failure(send_dt, "[EVENT][LOG-APPEND-FAIL] 已送出但寫不進當日 log（ceiling/dedup 失準）")
    else:
        pt.log_failure(send_dt, f"[EVENT] {msg}")
        pt.bump_error_and_maybe_alert(send_dt)
    return 0


def main() -> int:
    pt._ensure_state_dir()
    try:
        lf = pt.open_lock(pt.LOCK_FILE)
    except OSError:
        return 0
    try:
        try:
            fcntl.flock(lf, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            # 另一個決策模型正在講話。事件已落在檔案裡、水位沒推進 → 下次事件來時自然重看。
            # 刻意不等：等待會在連發時堆出一排行程，而且此刻對方多半正在講同一個時空的事。
            return 0
        try:
            return run()
        finally:
            fcntl.flock(lf, fcntl.LOCK_UN)
    finally:
        lf.close()


if __name__ == "__main__":
    sys.exit(main())
