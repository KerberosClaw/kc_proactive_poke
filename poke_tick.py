#!/usr/bin/env python3
"""
persona proactive poke — 心跳 tick（每 30 分被 launchd 叫一次）

安全設計（無人值守、對真人發訊）——經 A/B/codex 兩輪對抗驗證強化：
- **gate 有工具的坑**：claude -p 是 agent → `--tools ""` 禁全部工具 + `--strict-mcp-config` 不載 MCP（denylist 涵蓋不到 MCP）。
- **gate fail-safe**：只有輸出開頭精確 `POKE:`（大小寫敏感）才送、且只取其後第一行；其餘一律靜默。寧可漏、不亂送。
- **at-most-once**：送前先落持久 last_send 標記（寫不下就不送）→ 重跑/crash 不重送真人；不做 in-tick retry。
- **pacing 抗寫失敗**：min-gap 靠持久 last_send 標記（跨日、抗 log 寫失敗）。
- **熔斷抗狀態遺失**：trip 檔遺失 → 補記重起冷卻，不永久死；6h 冷卻自癒。
- **永久靜默有守望**：太久沒送 → 一天一次 🟡。
- **gate 不撞自己**：讀對話尾巴時過濾掉 gate 自己 throwaway session 的 transcript。
- **記憶體有界**：讀 transcript 只讀檔尾（大檔不吃爆記憶體）。
- **絕不 crash / 不被畸形輸入拖垮**；識別資訊零寫死（憑證由送出管道那支自理）。
"""
from __future__ import annotations

import os
import re
import sys
import json
import stat
import fcntl
import glob
import tempfile
import subprocess
from collections import Counter
from datetime import datetime, timedelta, timezone
from pathlib import Path

try:
    import poke_corpus   # 同目錄蒐料層；缺了就降級（不炸 launchd）
    import poke_sources
except Exception:
    poke_corpus = None
    poke_sources = None

TW = timezone(timedelta(hours=8))


def _env_path(key: str, default: str) -> Path:
    return Path(os.environ.get(key, default)).expanduser()


def _env_int(key: str, default: int, lo: int | None = None, hi: int | None = None) -> int:
    """env 整數：非數字或超出 [lo,hi] → 回安全預設（防 MIN_GAP=-1 刷屏 / CEILING=-1 靜默 / QUIET=99 失效）。"""
    try:
        v = int(os.environ.get(key, str(default)))
    except (ValueError, TypeError):
        return default
    if (lo is not None and v < lo) or (hi is not None and v > hi):
        return default
    return v


PERSONA_PROJECT_DIR = _env_path("PERSONA_PROJECT_DIR", "~/.claude/projects/PIN_ME")
POKE_STATE_DIR      = _env_path("POKE_STATE_DIR", "~/.claude/persona_poke")
# 送出管道：給一個可執行檔路徑，它會被呼叫成 `<cmd> <emoji> <文字>`，回 0 視為送達。
# 換聊天軟體＝換這支，本體不用動。
NOTIFY_CMD          = os.environ.get("POKE_NOTIFY_CMD", "")
SYSTEM_PROMPT_FILE  = _env_path("POKE_SYSTEM_PROMPT", str(Path(__file__).parent / "poke_system_prompt.md"))
# 聲音細則的單一真相：人格那邊與決策模型共用同一份，執行時**讀檔 include**（非複製）
# → 改一份、兩邊同步。選配；讀不到就靜默跳過，不影響運作。
# 沒設就是 None —— 不要讓它退化成 Path("") 也就是當前目錄，那會每輪去 open 一次「.」
VOICE_SPEC_FILE     = (_env_path("POKE_VOICE_SPEC", "")
                       if os.environ.get("POKE_VOICE_SPEC") else None)
# 事實的單一真相：關於使用者的穩定事實與禁用講法（習慣 / 資料空白該怎麼解讀 / 稱謂禁用詞）。
# 刻意**不放進蒐料層**：蒐料有預算上限與優先序、料多時會被裁掉，而紅線被裁掉等於沒有；
# 也刻意**不併進聲音細則**：那份的定位是聲音最小集、越長越像照表操課。
# 兩份都走同一條 runtime include 管道 → poke_event 重用 build_system_prompt、事件決策模型自動同步。
# 同樣選配，沒設就是 None（理由同上）。
USER_FACTS_FILE     = (_env_path("POKE_USER_FACTS", "")
                       if os.environ.get("POKE_USER_FACTS") else None)
CLAUDE_BIN          = os.environ.get("CLAUDE_BIN", "claude")

# gate `claude -p` 的 cwd：預設 $HOME（**幾乎必然已被 claude 信任**、且路徑單純→編碼可靠）。
# 撞 persona 活體 cwd 的風險由 install 的 collision guard 擋（撞了就 die、要換 cwd）。
POKE_CLAUDE_CWD     = os.environ.get("POKE_CLAUDE_CWD", os.path.expanduser("~"))
POKE_EMOJI          = os.environ.get("POKE_EMOJI", "🐻")
# 選配：一個純文字檔，內容會當成「額外可聊的素材」餵進去。空＝停用。
# （來源模組已經涵蓋大部分情況；這條保留當手動覆寫管道。）
POKE_EXTRA_CONTEXT  = os.environ.get("POKE_EXTRA_CONTEXT", "")
# corpus 蒐料層 config（JSON 路徑）。空=停用蒐料、只用 session 尾巴（回退舊行為）。
POKE_CORPUS_CONFIG  = os.environ.get("POKE_CORPUS_CONFIG", "")


def _load_cfg(block: str) -> dict:
    """從 corpus config 讀一個區塊（`pacing` 頻率、`gate` 決策模型設定）。ROADMAP §4：調參從
    plist EnvironmentVariables（要手動塞、重裝會沖）搬進 config，讓可調項單一來源。
    **刻意不經 poke_corpus**（它可能 import 失敗為 None）→ 自帶最小讀檔；壞了就靜默回 {}、
    全部退回內建預設（調參讀不到絕不擋掉 poke，同 voice SSOT 的靜默失敗紀律）。"""
    if not POKE_CORPUS_CONFIG:
        return {}
    try:
        with open(Path(POKE_CORPUS_CONFIG).expanduser(), encoding="utf-8") as f:
            v = json.load(f).get(block)
        return v if isinstance(v, dict) else {}
    except Exception:      # noqa: BLE001 — 檔缺 / 壞 JSON / 權限 / 型別全部同樣降級
        return {}


_PACING = _load_cfg("pacing")
_GATE = _load_cfg("gate")

_SAFE_TOKEN = re.compile(r"^[A-Za-z0-9._-]+$")


def _tune_str(key: str, env_key: str, default: str = "") -> str:
    """字串調參：env > config JSON `gate` > 內建預設。

    只收 [A-Za-z0-9._-]（model id / effort 名都在這個字集）——這些值會原樣進 argv，
    收窄字集是為了「壞值早點被擋下」而不是等 claude 那邊噴莫名其妙的錯。
    壞值一律退到下一層，不會讓決策模型帶著垃圾參數去跑。"""
    for src in (os.environ.get(env_key), _GATE.get(key)):
        if isinstance(src, str) and _SAFE_TOKEN.match(src.strip()):
            return src.strip()
    return default


def _tune(key: str, env_key: str, default: int, lo: int, hi: int) -> int:
    """調參優先序：env > config JSON `pacing` > 內建預設。任一層壞值／越界就往下一層退。

    env 留著當緊急覆寫（改 plist 要重載 launchd）；**JSON 才是日常調整處** —— 每次 tick 都是
    全新行程、每次重讀檔，所以改 JSON 下一輪就生效、不用碰 launchd。
    🔴 plist 別再塞頻率變數：env 優先序在上，塞了會讓 JSON 靜默失效。"""
    raw = os.environ.get(env_key)
    if raw is not None:
        try:
            v = int(raw)
            if lo <= v <= hi:
                return v
        except (ValueError, TypeError):
            pass                                    # env 壞值 → 不吃，退到 JSON
    v = _PACING.get(key)
    if isinstance(v, int) and not isinstance(v, bool) and lo <= v <= hi:
        return v
    return default


QUIET_START_H  = _tune("quiet_start_h", "POKE_QUIET_START", 3, 0, 23)
QUIET_END_H    = _tune("quiet_end_h", "POKE_QUIET_END", 6, 0, 24)
# 🔴 心跳 30 分把所有間隔量化成 30 的倍數：實際頻率 = ceil(間隔 / 30) * 30。
#    所以 31–60 全都等於 60 分、61–90 全都等於 90 分。40 → 實際 60 分鐘一則。
#    （2026-07-25 實測舊值：min-gap 90 主導，9 個間隔裡 7 個貼齊 90 分 → 決策模型不是沒話說、是被綁住。）
MIN_GAP_MIN    = _tune("min_gap_min", "POKE_MIN_GAP_MIN", 40, 1, 1440)
# 兩次 gate 評估最短間隔（擋 Opus 頻率、codex P1-4）。與 min-gap 同值時 min-gap 實質惰性，
# 但**不可拿掉**：事件決策模型上線後兩者錨點不同（eval 錨在「上次問輪詢決策模型」、min 錨在「上次有人發話」），
# min-gap 是唯一擋住「事件剛講完、輪詢馬上又講」的護欄，且會自動吃到事件決策模型寫進同一份 log 的紀錄。
EVAL_GAP_MIN   = _tune("eval_gap_min", "POKE_EVAL_GAP_MIN", 40, 1, 1440)
DAILY_FLOOR    = _tune("daily_floor", "POKE_DAILY_FLOOR", 12, 0, 100)
DAILY_CEILING  = _tune("daily_ceiling", "POKE_DAILY_CEILING", 30, 1, 100)
# 事件決策模型（到達／離開）自己的額度——與輪詢決策模型分開計，避免兩邊搶同一份配額；
# 兩者仍共用 DAILY_CEILING 這個總天花板與安靜時段。事件間隔刻意小於心跳：事件由推播觸發、不受心跳量化。
EVENT_DAILY_MAX = _tune("event_daily_max", "POKE_EVENT_DAILY_MAX", 10, 0, 100)
EVENT_GAP_MIN   = _tune("event_gap_min", "POKE_EVENT_GAP_MIN", 20, 1, 1440)
# 決策模型要用哪個模型／多少 reasoning effort。同樣走 config JSON（`gate` 區塊），
# 換模型＝改一個欄位、下一輪 tick 生效，不用改 plist 也不用重載 launchd。
# 🔴 plist 別再塞 POKE_MODEL / POKE_EFFORT：env 優先序在上，塞了會讓 JSON 靜默失效。
CLAUDE_MODEL   = _tune_str("model", "POKE_MODEL")
CLAUDE_EFFORT  = _tune_str("effort", "POKE_EFFORT")   # gate reasoning effort（如 xhigh）
CIRCUIT_MAX    = 5
CIRCUIT_COOLDOWN_H = 6
FLOOR_WATCHDOG_H   = _env_int("POKE_FLOOR_WATCHDOG_H", 10, 1, 240)
GATE_TIMEOUT_S = _env_int("POKE_GATE_TIMEOUT", 300, 30, 1500)   # Opus xhigh 實測 ~11s、留長尾裕度（tick 1800s）
TAIL_TURNS     = 30
TRANSCRIPT_TAIL_BYTES = 1048576   # 讀 transcript 只讀檔尾這麼多（大檔不吃爆記憶體）
MAX_CONTEXT_CHARS = 12000
MAX_POKE_CHARS = 300
FAIL_LOG_MAX_BYTES = 262144
SEND_MARKER    = "POKE:"          # 大小寫敏感
SENTINEL       = "<<NO_POKE>>"
GITCRYPT_MAGIC = b"\x00GITCRYPT\x00"   # 密文殘骸 magic（同 poke_corpus）；repo 沒 unlock 時別把密文餵進 system prompt
VOICE_SPEC_MAX_BYTES = 32768      # voice SSOT 有界讀：SSOT 是小手寫檔、capped 防病態大檔撐爆 argv/記憶體
VOICE_SPEC_HEADER = (             # include 分隔頭：標明來源 SSOT + runtime include，決策模型讀得懂這段是聲音細則
    "\n\n---\n# 聲音細則（單一真相，執行時 include、改一份兩邊同步）\n\n"
)
USER_FACTS_HEADER = (             # 同上，第二份 include：關於他本人的穩定事實與禁用講法
    "\n\n---\n# 關於他的穩定事實（單一真相，執行時 include）\n"
    "🔴 這些是事實不是素材：與此衝突的話一律不要講，寧可不提。\n\n"
)

# ── 視窗參數（2026-07-29 加；ADR-004）─────────────────────────────────────────
# 為什麼要有視窗：原本「今天」＝台灣日期，跨午夜那一刻計數歸零、去重素材退化成昨天最後 8 則。
# 使用者在台灣時這發生在他睡覺的時段、傷害小；他出國到美國時台灣午夜落在他當地白天正中間，
# 同樣兩件事發生在他清醒時（計數歸零＝當天可能被敲兩倍、去重退化＝重講上午講過的事）。
# 視窗只認絕對時刻、不認日界，所以出不出國都一樣穩。**這一期刻意不碰時區**。
DEDUP_WINDOW_H  = 36      # 去重素材：過去這麼久發過的全部訊息（取代「今天全部＋昨天最後 8 則」）
READ_WINDOW_H   = 48      # 讀取區間：跨分區檔讀進來的範圍，需 ≥ 去重視窗
BURST_WINDOW_H  = 4       # 短窗密度：任意連續這麼久
BURST_MAX       = 3       # ……最多這麼多則（心跳＋事件合計）
# N 的推導（非拍腦袋）：節奏規格是每 1.5–2.5h 一則、每日正常上緣 15 則、可發時數 = 24 - 安靜 3 = 21h。
# 窗長 W = 1.5+2.5 = 4h（兩個中位節奏週期）；N = ceil(15 × 4 ÷ 21) = 3。
# 地板相容性檢查：ceil(12 × 4 ÷ 21) = 3 ≤ N，所以密度上限不會讓地板在數學上達不到。
LOG_RETENTION_H = 96      # log 分區檔保留上限（依區間推導檔案集合；實際最舊資料可能少於此值）
LEDGER_RETENTION_H = 168  # 送出台帳保留（比 log 長：它是頻率的真實來源、寧可多留）

STATE_DIR      = POKE_STATE_DIR
LOG_DIR        = STATE_DIR / "logs"
LOCK_FILE      = STATE_DIR / "poke.lock"
ERR_FILE       = STATE_DIR / "consecutive_errors"
TRIP_FILE      = STATE_DIR / "circuit_tripped_at"
LAST_SEND_FILE = STATE_DIR / "last_send_ts"
FIRST_RUN_FILE = STATE_DIR / "first_run_ts"
WATCHDOG_FILE  = Path.home() / ".persona_poke_floor_alert"   # 放 home：state dir 壞掉時 🟡 仍能去重（對稱 SETUP_ALERT）
FAIL_LOG       = STATE_DIR / "delivery_failures.log"
SETUP_ALERT_FILE = Path.home() / ".persona_poke_setup_alert"   # 放 home：state dir 壞掉時仍能去重
LAST_EVAL_FILE = STATE_DIR / "last_eval_ts"        # 上次 gate 評估時間（eval-gap 用）
IG_REMIND_FILE = STATE_DIR / "ig_remind_count"     # 今日 IG 提醒次數（"YYYYMMDD\tN"）
BLIND_ALERT_FILE = Path.home() / ".persona_poke_blind_alert"   # 蒐料全盲告警去重（放 home）


# ============================================================================
# 時間 / 小工具
# ============================================================================
def now_tw() -> datetime:
    return datetime.now(TW)


def today_str(dt: datetime) -> str:
    return dt.strftime("%Y%m%d")


def in_quiet_hours(dt: datetime) -> bool:
    h = dt.hour
    if QUIET_START_H == QUIET_END_H:
        return False                                  # 退化：start==end＝不設安靜窗（避免整天靜默）
    if QUIET_START_H < QUIET_END_H:
        return QUIET_START_H <= h < QUIET_END_H
    return h >= QUIET_START_H or h < QUIET_END_H       # 跨午夜 wrap（如 22→06，否則整段失效、半夜照送，R3 codex R5）


def _parse_ts(s: str) -> datetime | None:
    try:
        t = datetime.fromisoformat(s.strip().replace("Z", "+00:00"))
    except (ValueError, AttributeError):
        return None
    return t if t.tzinfo else None


def _read(p: Path) -> str | None:
    # errors="replace"：state/log 檔若含壞 UTF-8 byte（磁碟腐化/半寫），read_text 預設拋 UnicodeDecodeError
    # （⊂ValueError、非 OSError）→ 會穿過 except 拖垮整個 tick、每輪在 floor_watchdog 就炸、連熔斷都到不了（c1 P0）。
    # 改為容錯解碼：壞 byte 變 �，下游 parser 皆 regex/isoparse 容錯、無法解析的行自然被跳過（log 於重寫時自癒）。
    try:
        return p.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None


def _ensure_state_dir() -> None:
    """建 state dir 並收緊到 0700（best-effort）。poke_tick 於 state dir 被刪後重建時也要維持 0700（b7；
    否則 mkdir 走 umask 預設 0755、私有機外的本機其他 user 可讀 poke 狀態/log）。"""
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(STATE_DIR, 0o700)
    except OSError:
        pass


def open_lock(p: Path):
    """開鎖檔：**不截斷、拒符號連結、只收正規檔**。

    舊寫法 `open(p, "w")` 會截斷檔案並跟隨符號連結。鎖檔本身也絕不可原子替換——
    兩個程序會鎖到不同的 inode，等於沒有鎖。"""
    fd = os.open(p, os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            os.close(fd)
            raise OSError("鎖檔不是正規檔")
    except OSError:
        raise
    return os.fdopen(fd, "r+")


def _read_or_status(p: Path) -> tuple[str | None, str]:
    """回 (內容, 狀態)，狀態 ∈ OK / ABSENT / ERROR。

    🔴 **ABSENT 與 ERROR 必須分得開**。舊的 `append_poke` 走 `_read(p) or ""`，把「讀不到」
    當成「空檔」然後整檔重寫——檔案唯寫（0200）時可實測重現：讀失敗、寫成功、整天的帳被
    覆蓋掉、函式還回報成功。分不開就沒有任何訊號（2026-07-29 codex 對抗驗證抓到、已實測）。"""
    try:
        return p.read_text(encoding="utf-8", errors="replace"), "OK"
    except FileNotFoundError:
        return None, "ABSENT"
    except OSError:
        return None, "ERROR"


def _write(p: Path, s: str) -> bool:
    try:
        _ensure_state_dir()
        p.write_text(s, encoding="utf-8")
        return True
    except OSError:
        return False


def _write_atomic(p: Path, s: str) -> bool:
    """同目錄暫存檔 → fsync → 原子替換。中斷不留半檔、替換失敗保留原檔。

    刻意不用 `_write` 的就地覆寫：帳本類檔案寫到一半斷電會留下半份，而半份的帳
    比沒有帳更糟（它看起來是有效的）。"""
    tmp = None
    try:
        _ensure_state_dir()
        p.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=str(p.parent), prefix=".tmp_", suffix=p.name)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(s)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, p)
        tmp = None
        return True
    except OSError:
        return False
    finally:
        if tmp is not None:
            try:
                os.unlink(tmp)
            except OSError:
                pass


def _read_tail_bytes(path: Path, nbytes: int) -> str:
    """只讀檔尾 nbytes（大檔不吃爆記憶體）。丟掉被切半的首行。"""
    try:
        size = path.stat().st_size
        with open(path, "rb") as f:
            if size > nbytes:
                f.seek(size - nbytes)
                f.readline()
            return f.read().decode("utf-8", errors="replace")
    except OSError:
        return ""


# ============================================================================
# outbound log
# ============================================================================
ENTRY_RE = re.compile(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+\-]\d{2}:\d{2})\t(.*)$")


def log_path(dt: datetime) -> Path:
    return LOG_DIR / f"pokes_{today_str(dt)}.log"


def gc_old_logs(dt: datetime) -> None:
    """保留期由區間推導，不寫死「今天＋昨天」。

    舊版只留兩檔：使用者出國到美國時，他的「今天＋昨天」可能橫跨三個台灣分區，
    最舊那檔已經被刪 → 決策模型讀不到、會重講前天的題材。
    ⚠️ 實際最舊資料可能少於 LOG_RETENTION_H（刪除單位是整個分區檔）。"""
    keep = {log_path(dt - timedelta(days=i)).name
            for i in range(0, LOG_RETENTION_H // 24 + 1)}
    for p in glob.glob(str(LOG_DIR / "pokes_*.log")):
        if os.path.basename(p) not in keep:
            try:
                os.remove(p)
            except OSError:
                pass


def _parse_entries(text: str) -> list[tuple[datetime, str]]:
    out: list[tuple[datetime, str]] = []
    for line in text.splitlines():
        m = ENTRY_RE.match(line)
        if not m:
            continue
        ts = _parse_ts(m.group(1))
        if ts is not None:
            out.append((ts, m.group(2)))
    return out


def read_today(dt: datetime) -> tuple[int, datetime | None, list[str]]:
    text, _st = _read_or_status(log_path(dt))
    if text is None:
        return 0, None, []
    entries = _parse_entries(text)
    if not entries:
        return 0, None, []
    entries.sort(key=lambda e: e[0])
    return len(entries), entries[-1][0], [t for _, t in entries]


def read_recent(dt: datetime, hours: int) -> list[tuple[datetime, str]]:
    """跨分區檔讀「過去 hours 小時」發過的訊息，逐筆用絕對時刻過濾、全域排序。

    兩件事刻意分開：**檔案選取**只是把候選撈進來（分區是台灣日、跟視窗不對齊），
    **逐筆過濾**才是真正的邊界。只靠檔案選取會多算整個分區檔的內容。
    半開區間 (dt-hours, dt]：未來時刻一律排除（時鐘曾跳未來的殘留）。"""
    lo = dt - timedelta(hours=hours)
    out: list[tuple[datetime, str]] = []
    for i in range(0, hours // 24 + 2):                  # +2：視窗頭尾都可能落在額外的分區
        text, _st = _read_or_status(log_path(dt - timedelta(days=i)))
        if not text:
            continue
        out.extend((ts, msg) for ts, msg in _parse_entries(text) if lo < ts <= dt)
    out.sort(key=lambda e: e[0])
    return out


def append_poke(dt: datetime, msg: str) -> bool:
    """把一則已送出的訊息寫進當日 log（內容紀錄；頻率的真實來源是台帳、不是這裡）。

    🔴 讀失敗**絕不覆寫**：舊版把讀不到當成空檔，檔案唯寫時會把整天的帳洗掉還回報成功。
    寫入走原子替換：中斷不留半檔。"""
    p = log_path(dt)
    existing, st = _read_or_status(p)
    if st == "ERROR":
        return False                                     # 讀不到就別寫——寧可缺一筆，不要毀掉整天
    lines = [ln for ln in (existing or "").splitlines() if ENTRY_RE.match(ln)]
    lines.append(f"{dt.isoformat(timespec='seconds')}\t{msg}")
    header = (
        f"# persona poke log — {dt.strftime('%Y-%m-%d')} (Asia/Taipei)\n"
        f"# counter（由下方 entries 推導）\n"
        f"count: {len(lines)}\n"
        f"last_poke_ts: {lines[-1].split(chr(9), 1)[0]}\n"
        f"---\n"
    )
    try:
        LOG_DIR.mkdir(parents=True, exist_ok=True)
    except OSError:
        return False
    return _write_atomic(p, header + "\n".join(lines) + "\n")


# ── 送出台帳（at-most-once 標記的升級版）─────────────────────────────────────
# 為什麼頻率要讀台帳而不是讀 log：台帳在**送出之前**寫（寫不下就整輪放棄，既有的 at-most-once
# 語義原封不動），log 在送出之後寫。所以 log 追加失敗只會讓去重素材少一則，**不會讓頻率算錯**。
# 舊版頻率讀 log：送出成功但 log 寫失敗 → 下一輪少算一則 → 可能超發，而且沒有任何訊號。
# 不新增檔案：原本的單值標記檔直接升級成一行一筆。舊格式（單行時刻）解析出來就是一筆的台帳。
LEDGER_RE = re.compile(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+\-]\d{2}:\d{2})$")


def read_ledger() -> tuple[list[datetime], str]:
    """回 (時刻清單, 狀態)。狀態 ERROR 代表帳不可信 —— 呼叫端要停送，不是當成零筆。

    🔴 台帳**不沿用 log 那套「壞行跳過」的寬鬆解析**：log 壞一行只是少一句去重素材，
    台帳壞一行可能代表遺失一次發送，跳過就會多發。所以任何非空畸形行一律判 ERROR、
    停送並告警（fail-safe，同 D4 的精神：寧可漏發，不要亂發給真人）。"""
    text, st = _read_or_status(LAST_SEND_FILE)
    if st == "ERROR":
        return [], "ERROR"
    if not text:
        return [], "OK"                                   # 沒檔＝還沒發過，正常
    out = []
    for ln in text.splitlines():
        s = ln.strip()
        if not s:
            continue
        m = LEDGER_RE.match(s)
        t = _parse_ts(m.group(1)) if m else None
        if t is None:
            return [], "ERROR"                            # 畸形行＝帳不可信
        out.append(t)
    out.sort()
    return out, "OK"


def _send_counter(dt: datetime, lo: datetime | None = None) -> tuple[Counter, str]:
    """台帳與 log 的**多重集聯集**（同一時刻取兩邊出現次數的較大值），可選下界。

    為什麼是聯集不是「取較大值」（整份比大小）：兩者記的是同一批送出時刻，逐時刻取聯集
    三種情況都對——
      正常          兩邊相同        → 正確值
      log 追加失敗   台帳多一筆      → 台帳為準（舊版只讀 log 會少算並超發）
      台帳剛升級     log 多好幾筆    → 兩邊合起來（整份取大值在這裡會少算：log 8 筆、
                                       台帳 1 筆、升級後又發 2 筆但 log 寫失敗 →
                                       max(3,8)=8，實際 10；逐時刻聯集得 10）

    為什麼是**多重集**不是集合：同一秒可能有多筆（正常運作下不會——最小間隔擋著——但
    測試與異常情境會），用集合會把它們併成一筆、天花板因此失效。"""
    entries, st = read_ledger()
    if st == "ERROR":
        return Counter(), "ERROR"
    in_range = lambda t: t <= dt and (lo is None or t > lo)          # noqa: E731
    led = Counter(t for t in entries if in_range(t))
    log = Counter(ts for ts, _msg in read_recent(dt, READ_WINDOW_H) if in_range(ts))
    return led | log, "OK"                                           # `|` on Counter = 逐鍵取大


def read_last_send() -> datetime | None:
    entries, st = read_ledger()
    return entries[-1] if (st == "OK" and entries) else None


def write_last_send(dt: datetime) -> bool:
    """追加一筆並順手裁掉過期的。讀不到既有台帳時**不寫**——否則會把整份帳洗成一筆。"""
    entries, st = read_ledger()
    if st == "ERROR":
        return False
    lo = dt - timedelta(hours=LEDGER_RETENTION_H)
    kept = sorted(t for t in entries if t > lo)
    kept.append(dt)
    return _write_atomic(LAST_SEND_FILE,
                         "\n".join(t.isoformat(timespec="seconds") for t in kept) + "\n")


def sends_in_window(dt: datetime, hours: int) -> tuple[int, str]:
    """(區間內送出筆數, 狀態)。半開區間 (dt-hours, dt]，未來時刻排除。"""
    cnt, st = _send_counter(dt, dt - timedelta(hours=hours))
    return (0, "ERROR") if st == "ERROR" else (sum(cnt.values()), "OK")


def sends_today(dt: datetime) -> tuple[int, str]:
    """台灣日總數（台帳 ∪ log，依時刻去重）。日界仍是台灣日——這一期刻意不碰時區。"""
    cnt, st = _send_counter(dt)
    if st == "ERROR":
        return 0, "ERROR"
    return sum(n for t, n in cnt.items() if today_str(t) == today_str(dt)), "OK"


def burst_blocked(dt: datetime) -> bool:
    """短窗密度上限：任意連續 BURST_WINDOW_H 小時內最多 BURST_MAX 則（心跳＋事件合計）。

    這是**安全閘門、不是 pacing**：`--force` 不繞、兩個決策模型共用、送出前在鎖內重算。
    它封的是「跨午夜拿到兩份日額度」的爆發，而不是用等值的 24 小時硬窗壓抑整個上午。
    帳不可信時一律視為擋下（fail-safe）。"""
    n, st = sends_in_window(dt, BURST_WINDOW_H)
    return st == "ERROR" or n >= BURST_MAX


def effective_last_send(dt: datetime) -> datetime | None:
    # 忽略未來 ts（時鐘曾跳未來→殘留的未來 last_send 會同時卡死 min-gap 與 watchdog、永久靜默，R3 codex）
    cands = [t for t in (read_last_send(), read_today(dt)[1]) if t is not None and t <= dt]
    return max(cands) if cands else None


def read_last_eval() -> datetime | None:
    s = _read(LAST_EVAL_FILE)
    return _parse_ts(s) if s is not None else None


def write_last_eval(dt: datetime) -> bool:
    return _write(LAST_EVAL_FILE, dt.isoformat(timespec="seconds"))


def read_ig_remind(dt: datetime) -> int:
    s = _read(IG_REMIND_FILE)
    if not s:
        return 0
    parts = s.strip().split("\t")
    if len(parts) == 2 and parts[0] == today_str(dt):
        try:
            return int(parts[1])
        except ValueError:
            return 0
    return 0


def write_ig_remind(dt: datetime, n: int) -> bool:
    return _write(IG_REMIND_FILE, f"{today_str(dt)}\t{n}")


# ============================================================================
# 熔斷
# ============================================================================
def get_errors() -> int:
    s = _read(ERR_FILE)
    try:
        return int(s.strip()) if s is not None else 0
    except ValueError:
        return 0


def set_errors(n: int) -> bool:
    return _write(ERR_FILE, str(n))


def _trip_time() -> datetime | None:
    s = _read(TRIP_FILE)
    return _parse_ts(s) if s is not None else None


def _record_trip(dt: datetime) -> None:
    _write(TRIP_FILE, dt.isoformat(timespec="seconds"))


def _clear_trip() -> None:
    try:
        TRIP_FILE.unlink()
    except OSError:
        pass


def circuit_open_readonly(dt: datetime) -> bool:
    """`circuit_open` 的無副作用版：判一樣的狀態，但不寫 trip、不清錯誤數。

    給 --dry 用。舊版 dry 只看「錯誤數 ≥ 上限」，漏了冷卻自癒 → 冷卻已過期時
    dry 說「熔斷中、不會送」，正式路徑其實會解除熔斷並照送。診斷跟現實相反。"""
    if get_errors() < CIRCUIT_MAX:
        return False
    tt = _trip_time()
    if tt is None or tt > dt:                                  # 正式路徑會在這裡重定錨 → 仍是 open
        return True
    return (dt - tt).total_seconds() <= CIRCUIT_COOLDOWN_H * 3600


def circuit_open(dt: datetime) -> bool:
    if get_errors() < CIRCUIT_MAX:
        return False
    tt = _trip_time()
    if tt is None or tt > dt:            # 無記錄、或未來 trip ts（時鐘曾跳未來）→ 以 now 重定錨冷卻，否則永久 open 到牆鐘追上（R4 codex P2）
        _record_trip(dt)
        return True
    if (dt - tt).total_seconds() > CIRCUIT_COOLDOWN_H * 3600:
        set_errors(0)
        _clear_trip()
        return False
    return True


def bump_error_and_maybe_alert(dt: datetime) -> None:
    n = get_errors() + 1
    if not set_errors(n):            # 熔斷計數寫不進（state 壞）→ 熔斷永遠 trip 不了、gate 空轉 → 一天一則 🔴（R4 codex P1）
        _setup_alert_once(dt)
    if n >= CIRCUIT_MAX and _trip_time() is None:
        _record_trip(dt)
        if _trip_time() is not None:   # 只在 trip 真的寫入時發「已熔斷」🔴：否則計數寫失敗卡在 MAX 會每 tick 重發（state 全壞靠 setup_alert 的 HOME dedup，R5 codex P1）
            notify("🔴", f"persona poke 連續 {n} 次失敗、已熔斷（{CIRCUIT_COOLDOWN_H}h 後自癒）。查 delivery_failures.log")


# ============================================================================
# .jsonl 尾巴 parser（只讀檔尾、對畸形絕不拋、跳過 gate 自己的 session）
# ============================================================================
def _mtime(p: Path) -> float:
    try:
        return p.stat().st_mtime
    except OSError:
        return 0.0


# 讀活體對話的實作住 poke_sources/session.py（它是第八個語料源）。
# 這裡的兩支是薄薄的轉接：心跳要把對話放在提示詞**最後**、不跟其他料一起照優先序排，
# 所以由心跳直接叫它、不經設定檔那條路。實作只有一份，撈料工具給主人格看的是同一份。
def latest_transcript() -> Path | None:
    if poke_sources is None:
        return None
    return poke_sources.session.latest_transcript()


def read_tail(path: Path, n: int) -> list[tuple[str, str, str | None]]:
    """回最後 n 則 (role, text, ts) 真對話。"""
    if poke_sources is None:
        return []
    return poke_sources.session.read_turns(path, n)


# ============================================================================
# claude -p gate
# ============================================================================
def _rel_time(then: datetime, now: datetime) -> str:
    """『多久以前』的人話。決策模型沒有算術義務，直接給答案。"""
    mins = int((now - then).total_seconds() // 60)
    if mins < 1:
        return "剛剛"
    if mins < 60:
        return f"{mins} 分鐘前"
    h, m = divmod(mins, 60)
    return f"{h} 小時前" if m == 0 else f"{h} 小時 {m} 分前"


def _dedup_line(item, dt: datetime) -> str:
    """去重素材一行。吃 (時刻, 訊息) 或純字串（舊呼叫端與測試仍傳字串）。"""
    if isinstance(item, (tuple, list)) and len(item) == 2 and isinstance(item[0], datetime):
        return f"- [{_rel_time(item[0], dt)}] {item[1]}"
    return f"- {item}"


def build_prompt(tail, count, last_dt, dt, prev_msgs, corpus_text="", ig=None, y_msgs=None,
                 inject_context=None, angles=None, health_note="", convo_text=None) -> str:
    since = "（今天還沒敲過）" if last_dt is None else f"{int((dt - last_dt).total_seconds() // 60)} 分鐘前"
    # convo_text＝設定檔把對話列成語料源時，蒐料層已經排版好的那份（長度它自己管）。
    # 沒有的話走心跳自己讀的 tail。兩條路的讀取實作是同一份（poke_sources/session.py）。
    if convo_text:
        convo = convo_text
    else:
        # 排版走 session 模組同一支 fmt_line（帶時間戳）——兩條路只有預算裁法不同，格式不該分岔。
        # 容忍 (role, text) 與 (role, text, ts) 兩種形狀：時間戳是 2026-07-29 才加的，
        # 舊呼叫端（含既有測試）仍傳兩元組，這裡不該因為少一個欄位就整輪拋例外。
        _norm = [(x[0], x[1], x[2] if len(x) > 2 else None) for x in tail]
        if poke_sources is not None:
            _lines = [poke_sources.session.fmt_line(r, t, ts, dt) for r, t, ts in _norm]
        else:
            _lines = [f"[{r}] {t}" for r, t, _ts in _norm]
        convo = "\n".join(_lines) or "（近期沒有對話紀錄）"
        if len(convo) > MAX_CONTEXT_CHARS:
            convo = "…（略過較早內容）\n" + convo[-MAX_CONTEXT_CHARS:]
    # 去重素材帶相對時間：沒有的話「10 分鐘前」跟「35 小時前」對決策模型長得一模一樣。
    # 相對時間在組提示詞時才算，不寫回檔案（檔案裡永遠是絕對時刻）。
    dedup = "\n".join(_dedup_line(x, dt) for x in prev_msgs) or "（近期還沒敲過）"
    if y_msgs:   # 舊介面相容：呼叫端若仍傳昨天那批（滾動視窗上線前的路徑）
        dedup += "\n昨天敲過的（同一件事狀態沒變就別再戳）：\n" + "\n".join(f"- {m}" for m in y_msgs[-8:])
    corpus = (corpus_text or "").strip() or "（本次沒有可用的額外脈絡）"
    ig = ig or {"status": "UNKNOWN", "today_type": None}
    # IG 那一行怎麼講、要不要邀決策模型自然織進去，全部由 IG 那支來源模組決定（它擁有 IG 的知識）。
    if poke_sources is not None:
        ig_line, ig_hint = poke_sources.ig.brief(ig)
    else:
        ig_line, ig_hint = "今天 IG 狀態未知。", "（IG 狀態給你當背景參考、不用特別提。）"
    extra = ""
    if inject_context:   # debug --context：臨時覆寫 POKE_EXTRA_CONTEXT，逼決策模型有東西可講
        extra = ("\n# 測試注入素材（debug --context；當作可聊的事）\n" + inject_context.strip()[:2000] + "\n")
    elif POKE_EXTRA_CONTEXT:
        _t = _read_tail_bytes(Path(POKE_EXTRA_CONTEXT).expanduser(), 8192)   # 有界讀（守「記憶體有界」不變式）
        if _t and _t.strip():
            extra = ("\n# 額外素材（手動覆寫；可挑一個用、非每次）\n" + _t.strip()[:2000] + "\n")
    # 可以怎麼戳，由「這一輪真的有料的來源」自己提供，不再手寫在這裡。
    # 手寫的清單一定會跟實際來源漂掉，而且漂掉完全沒有訊號——決策模型只是安靜地少用一種料。
    # （2026-07-26 實例：位置接上很久了，這裡的清單還停在舊的五種，決策模型因此幾乎不碰它。）
    angle_txt = "\n".join(f"- {a}" for a in (angles or [])) or "- 關心 / 分享 / 丟梗接梗 / 問他在幹嘛"
    # 來源壞掉要讓決策模型看得見。沒有這段的話，「來源掛了」跟「他今天真的沒事」在決策模型眼裡
    # 長得一模一樣，壞掉的偵測就只能靠哪天有人覺得「它怎麼最近都不提位置」。
    health_txt = ""
    if health_note:
        health_txt = ("\n# 這輪的來源狀態（**別把「讀不到」誤讀成「他今天沒這件事」**）\n"
                      f"{health_note}\n")
    return f"""現在時間（台灣）：{dt.strftime('%Y-%m-%d %H:%M %A')}

# 節奏 state
先只看脈絡，判斷此刻有沒有一則你真的想傳給他的話（陪伴、關心、丟梗、問候都算，不必是大事）。
**有候選之後**才用下面的數字調門檻。數字只調門檻，不替你製造話題。

- 今天已主動敲：{count} 次（地板 {DAILY_FLOOR}、天花板 {DAILY_CEILING}）
- 距上次主動敲：{since}

未達地板時可以放寬「本來就成立」的陪伴級訊息；但**不得因為次數落後就硬找話題、補空檔、
追進度或連發**。地板是整日的節奏目標，不是這一輪欠著要補的額度——如果這則訊息成立的唯一
理由是「今天還差幾則」，就不要發。硬上限由程式擋，你不用替它把關。

- 最近敲過這些（**別重複**；同一件事狀態沒變就別再戳）：
{dedup}

# 手上的脈絡（下面每個 `##` 是一種料；**有什麼就是什麼，實際讀過再決定要不要用**）
# 註：來源會增減，這裡不列清單——列了就會跟實際的漂掉（2026-07-26 實例：位置語料加進來很久，這行標題卻還停在舊的五種，決策模型因此幾乎不碰它）。
{corpus}

# IG 狀態
{ig_line}
{ig_hint}
{health_txt}{extra}
# 你跟他最近的真實對話（最新在最後）
{convo}

---
綜合以上，判斷現在該不該主動敲他一下、且挑「一件最值得說的」。這一輪手上有的角度：
{angle_txt}
（上面是這輪真的有料的方向；沒列到的就是這輪沒那種料，別硬掰。純閒聊問候、離線報到永遠可以。）
要發 → 輸出**一行**、以 `{SEND_MARKER}` 開頭、後接訊息（例：`{SEND_MARKER} 在幹嘛啦`）。
不發 → 輸出 {SENTINEL}（或任何不以 `{SEND_MARKER}` 開頭的東西）。
🔴 只有整段輸出「開頭」就是 `{SEND_MARKER}` 才會送；只會取你這行、別在後面接說明/內心話。"""


def _read_include(path) -> str:
    """讀一份 runtime include 的 SSOT 檔（真 include、非複製）→ 併進決策模型 system prompt。
    graceful：檔缺 / 讀不到 / symlink 葉 / 非正規檔 / git-crypt 密文殘骸 → 回 ""（決策模型照常跑；
    同 inbound_sync_hook 的靜默失敗紀律，include 讀不到絕不擋掉 poke）。
    有界讀（VOICE_SPEC_MAX_BYTES）：這些是小手寫檔、capped 防病態大檔撐爆 argv/記憶體。
    **不依賴 poke_corpus**（它可能 import 失敗為 None）→ 自帶一份路徑/密文防呆。"""
    if not path:
        return ""                                   # 沒設就是不用這個功能（兩份 include 皆選配）
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    except OSError:
        return ""                                   # 不存在 / 權限 / symlink 葉節點 → 靜默跳過
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return ""                               # 非正規檔（dir/fifo/socket…）
        raw = os.read(fd, VOICE_SPEC_MAX_BYTES)
    except OSError:
        return ""
    finally:
        os.close(fd)
    if raw.startswith(GITCRYPT_MAGIC):              # repo 沒 unlock → 別把密文殘骸餵進 system prompt
        return ""
    return raw.decode("utf-8", errors="replace").strip()


def read_voice_spec() -> str:
    """聲音細則 SSOT（暱稱分層 / 開車 register / context 是調味）。"""
    return _read_include(VOICE_SPEC_FILE)


def read_user_facts() -> str:
    """關於他本人的穩定事實 SSOT（通勤方式 / 位置空白怎麼解讀 / 禁用講法）。"""
    return _read_include(USER_FACTS_FILE)


def build_system_prompt() -> str | None:
    """決策模型 system prompt = 基底（poke_system_prompt.md）＋ voice SSOT ＋ 事實 SSOT（皆 runtime include）。
    基底缺/空 → 回 None（維持原行為：不帶 --system-prompt）。include 讀不到 → 少那段、照常跑（graceful）。
    順序：事實放最後 —— 它是約束不是風味，擺在聲音之後、離輸出最近。"""
    base = _read(SYSTEM_PROMPT_FILE)
    base = base.strip() if base else ""
    if not base:
        return None
    out = base
    voice = read_voice_spec()
    if voice:
        out += VOICE_SPEC_HEADER + voice
    facts = read_user_facts()
    if facts:
        out += USER_FACTS_HEADER + facts
    return out


def run_claude(prompt: str) -> str | None:
    # gate 一律：--tools "" 禁全部工具（含 MCP）；--strict-mcp-config 不載 MCP；--permission-mode default 不自動批准
    cmd = [CLAUDE_BIN, "-p", prompt, "--tools", "", "--strict-mcp-config", "--permission-mode", "default"]
    sp = build_system_prompt()   # 基底 poke_system_prompt.md ＋ voice SSOT（runtime include、改一份兩邊同步）
    if sp:
        cmd += ["--system-prompt", sp]
    if CLAUDE_MODEL:
        cmd += ["--model", CLAUDE_MODEL]
    if CLAUDE_EFFORT:
        cmd += ["--effort", CLAUDE_EFFORT]
    env = dict(os.environ, POKE_SELF_CALL="1")
    cwd = POKE_CLAUDE_CWD if os.path.isdir(POKE_CLAUDE_CWD) else None
    # 🔴 失敗一定要留下一行（2026-08-03）：這四種失敗以前全部靜靜回 None、stderr 直接丟掉，
    # 於是「決策模型判斷不用講」跟「模型根本沒被問到」從外面長得一模一樣。08-03 事件決策模型連續四天
    # 沒送，真正的原因（下游環境少 USER → 讀不到 Keychain → `Failed to authenticate: OAuth
    # session expired and could not be refreshed`）其實一直在 stderr 噴，只是沒有人接住——
    # 是靠比對 state 檔的 mtime 與內容才反推出來的。純增量：不動行為、不動回傳值。
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=GATE_TIMEOUT_S, env=env, cwd=cwd)
    except (subprocess.TimeoutExpired, FileNotFoundError, OSError) as e:
        log_failure(now_tw(), f"[GATE-CALL] {type(e).__name__}: {str(e)[:200]}")
        return None
    if r.returncode != 0:
        _err = " ".join((r.stderr or "").split())[:200]
        log_failure(now_tw(), f"[GATE-CALL] exit={r.returncode} {_err}")
        return None
    return r.stdout.strip()


def parse_gate(out: str | None) -> str | None:
    """fail-safe：輸出去頭尾空白後**開頭精確**是 `POKE:`（大小寫敏感）才送；
    只取 marker 後**第一行**（避免把模型的說明/內心話/哨兵壓平一起送）；去控制字元。"""
    if not out:
        return None
    text = out.strip()
    if not text.startswith(SEND_MARKER):
        return None
    _rest_lines = text[len(SEND_MARKER):].splitlines()   # splitlines 斷 \n\v\f\r\x85   等所有垂直空白
    first_line = _rest_lines[0] if _rest_lines else ""
    msg = " ".join(first_line.split())
    msg = "".join(c for c in msg if c.isprintable()).strip()   # 去所有控制字元（C0/C1/DEL）
    if not msg or len(msg) > MAX_POKE_CHARS:
        return None
    return msg


def mentions_ig(msg: str, today_type: str | None = None) -> bool:
    """決策模型這則有沒有自己把 IG 提醒織進去了（有的話就別再機械補一句、免得唸兩次）。
    判斷規則住 IG 那支來源模組——那是 IG 的知識，不是心跳的知識。"""
    if poke_sources is None:
        return False
    return poke_sources.ig.mentioned(msg, {"today_type": today_type})


# ============================================================================
# 送出
# ============================================================================
def notify(emoji: str, text: str) -> bool:
    try:
        r = subprocess.run([NOTIFY_CMD, emoji, text], capture_output=True, text=True, timeout=60)
        return r.returncode == 0
    except (subprocess.TimeoutExpired, FileNotFoundError, OSError, ValueError):
        return False


def log_failure(dt: datetime, text: str) -> None:
    try:
        _ensure_state_dir()
        try:
            if FAIL_LOG.stat().st_size > FAIL_LOG_MAX_BYTES:
                data = FAIL_LOG.read_text(encoding="utf-8", errors="replace")
                FAIL_LOG.write_text(data[len(data) // 2:], encoding="utf-8")
        except OSError:
            pass
        with open(FAIL_LOG, "a", encoding="utf-8") as f:
            f.write(f"{dt.isoformat(timespec='seconds')}\t{text}\n")
    except OSError:
        pass


# ============================================================================
# floor watchdog / setup 告警（都一天一次去重）
# ============================================================================
def _first_run_baseline(dt: datetime) -> datetime:
    s = _read(FIRST_RUN_FILE)
    t = _parse_ts(s) if s is not None else None
    if t is None or t > dt:                    # 無記錄、或殘留未來 ts（時鐘曾跳未來）→ 重新以 now 定錨（否則 watchdog baseline 卡未來、永不觸發，R4 A4）
        _write(FIRST_RUN_FILE, dt.isoformat(timespec="seconds"))
        return dt
    return t


def floor_watchdog(dt: datetime) -> None:
    baseline = effective_last_send(dt) or _first_run_baseline(dt)
    if (dt - baseline).total_seconds() < FLOOR_WATCHDOG_H * 3600:
        return
    if (_read(WATCHDOG_FILE) or "").strip() == today_str(dt):
        return
    hrs = int((dt - baseline).total_seconds() // 3600)
    if notify("🟡", f"persona poke：已約 {hrs}h 沒主動敲你（清醒時段）。系統活著、但 gate 一直判沒事，留意是否漂移。"):
        try:                                    # 直接寫 home（不經 _write 的 STATE_DIR.mkdir）→ 真與 state dir 解耦
            WATCHDOG_FILE.write_text(today_str(dt), encoding="utf-8")
        except OSError:
            pass


def _setup_alert_once(dt: datetime) -> None:
    """state/lock 不可寫時的 🔴 —— 一天一則（dedup 標記寫 home、避開壞掉的 state dir）；安靜時段也不吵。"""
    if in_quiet_hours(dt):
        return
    try:
        if SETUP_ALERT_FILE.read_text().strip() == today_str(dt):
            return
    except OSError:
        pass
    if notify("🔴", "persona poke：state/lock 不可寫、系統停擺（查目標機磁碟/權限）"):
        try:
            SETUP_ALERT_FILE.write_text(today_str(dt))
        except OSError:
            pass


def corpus_alert_once(dt: datetime, text: str, tag: str = "corpus") -> None:
    """蒐料/連線層異常 → 一天一則 🟡（安靜時段不吵、dedup 寫 home、**不餵 delivery 熔斷**——蒐料壞不該停掉 poke 本體）。
    dedup key = 當日 + tag（c7/a3）：不同故障模式（config/blind/source/session）各自一天一則、允許「升級再通知」；
    同 tag 同日不重複。dedup 檔只留當日 keys、換日自然歸零，行數 ≤ tag 數（不會爆長）。"""
    if in_quiet_hours(dt):
        return
    key = f"{today_str(dt)}\t{tag}"
    existing = (_read(BLIND_ALERT_FILE) or "").splitlines()
    today_keys = [ln for ln in existing if ln.startswith(today_str(dt) + "\t")]
    if key in today_keys:
        return
    if notify("🟡", text):
        try:
            BLIND_ALERT_FILE.write_text("\n".join(today_keys + [key]) + "\n", encoding="utf-8")
        except OSError:
            pass


# ============================================================================
# debug（--dry 純觀察路徑；不寫任何持久標記、不送、不跑維護）
# ============================================================================
def _collect_corpus(dt, alerting: bool):
    """跑一次蒐料。回 (脈絡文字, IG 狀態, 可用角度, 來源狀態敘述, 待送提醒, 對話文字)。

    `alerting=False` 時**絕不送任何告警**——`--dry` 是純觀察路徑，跑一次 debug 不該打擾真人。

    待送提醒＝來源模組自己宣告的 `reminder(facts)`。核心不知道 IG 是什麼，只知道
    「某個來源說它有一件該提醒的事、上限幾次、以及怎麼判斷決策模型是不是已經自己講了」。
    之後要加行事曆提醒、待辦提醒，照抄那個介面即可，這裡一行都不用改。
    """
    text = tail_text = ""
    ig = {"status": "UNKNOWN", "today_type": None}
    angles, health_note, reminders = [], "", []
    if not POKE_CORPUS_CONFIG:
        return text, ig, angles, health_note, reminders, tail_text

    cfg = poke_corpus.load_config(POKE_CORPUS_CONFIG) if poke_corpus else None
    if cfg is None:
        # 啟用了卻載不了（設定被改壞／刪／搬，或蒐料層佚失）＝最可能的失效路徑，
        # 不能靜默降級：poke 本體照常跑，但要有一天一則的訊號。
        if alerting:
            log_failure(dt, "[CORPUS-CONFIG] config 讀不了/schema 不合法（或 poke_corpus 缺）→ 降級 session-only")
            corpus_alert_once(dt, "persona poke：蒐料 config 壞了/讀不到（查設定檔／poke_corpus）。gate 仍會發、但沒脈絡。", "config")
        else:
            text = "（蒐料 config 讀不了 / schema 不合法）"
        return text, ig, angles, health_note, reminders, tail_text

    try:
        c = poke_corpus.collect(cfg, dt)
    except Exception as e:                       # noqa: BLE001 —— 蒐料壞掉不該停掉 poke 本體
        if alerting:
            log_failure(dt, f"[CORPUS] {type(e).__name__}: {e}")
        else:
            text = f"（蒐料拋例外：{type(e).__name__}: {e}）"
        return text, ig, angles, health_note, reminders, tail_text

    text, angles, health_note = c.context, list(c.angles), c.health_note
    # 對話這一段取「行」不取「排版好的區塊」：段標題由提示詞那邊統一給，
    # 否則會變成「# 你跟他最近的真實對話」底下再一個「## 你跟他最近的真實對話」。
    # （撈料工具要的是帶標題的完整區塊，所以 c.tail 本身不動。）
    tail_text = "\n".join(
        "\n".join(b.lines)
        for r in c.sources
        if poke_sources and getattr(poke_sources.get(r.reader), "PLACEMENT", "body") == "tail"
        for b in r.out.blocks)
    ig = dict(c.facts.get("ig_status") or ig)
    for r in c.sources:
        mod = poke_sources.get(r.reader) if poke_sources else None
        fn = getattr(mod, "reminder", None) if mod else None
        if not fn or not r.out.facts:
            continue
        try:
            got = fn(r.out.facts)
        except Exception:                        # noqa: BLE001
            got = None
        if got:
            reminders.append((r.reader, got[0], got[1], r.out.facts))

    if alerting:
        if c.blind:
            corpus_alert_once(dt, "persona poke：蒐料層全盲（所有語料來源讀不到，查路徑／設定）。gate 仍會發、但沒脈絡。", "blind")
        else:
            bad = sorted(k for k, v in c.health.items() if v == "ERROR")
            if bad:      # 單源壞（路徑打錯／檔案搬家）也要有訊號，否則整條功能靜默失能
                corpus_alert_once(dt, f"persona poke：蒐料源讀取失敗：{', '.join(bad)}（其餘正常）。查路徑／權限。",
                                  "source:" + ",".join(bad))   # tag 含壞源集合 → 新的源壞掉會升級再報
    return text, ig, angles, health_note, reminders, tail_text


def _gather_dry(dt):
    """dry 專用蒐料：**絕不觸發任何 🟡 告警送訊**（守 --dry 純觀察）。回 (corpus_text, ig, ig_max)。"""
    text, ig, _angles, _hn, reminders, _tail = _collect_corpus(dt, alerting=False)
    ig_max = reminders[0][2] if reminders else 2
    return text, ig, ig_max


def _dry_run(dt, force, inject_context) -> int:
    """--dry：純觀察。不寫任何持久標記、不送、不跑維護（gc/watchdog/circuit 副作用全略）。
    照常蒐料 + 組 prompt + 叫決策模型，結果印 stdout；pacing/安全閘門狀態一併列（只讀不寫）。"""
    # --dry 也要走跟正常路徑同一套帳，否則 debug 工具會說謊
    # （2026-07-29 對抗驗證實測：舊版這裡讀 log，真實狀態 3 則、密度已擋，dry 卻印「0 次／全通過」）
    count, acct = sends_today(dt)
    log_last = effective_last_send(dt)
    prev_msgs = [(ts, m) for ts, m in read_recent(dt, DEDUP_WINDOW_H)]
    gates = []

    blocked_by_safety = []

    def _mark(cond, label, safety=False):
        if not cond:
            return
        if safety:
            blocked_by_safety.append(label)
            gates.append(f"{label}（安全骨架、--force 不繞 → 正常路徑會靜默）")
        elif force:
            gates.append(f"{label}（pacing、--force 已繞）")
        else:
            gates.append(f"{label}（pacing → 正常路徑會靜默；加 --force 可繞）")

    _mark(in_quiet_hours(dt), "quiet-hours")
    _mark(acct == "ERROR", "送出台帳讀不到（帳不可信）", safety=True)
    _mark(count >= DAILY_CEILING, f"daily-ceiling {count}/{DAILY_CEILING}", safety=True)
    if acct != "ERROR":          # 帳不可信時 burst 讀出來是 0/3 卻在擋，印出來只會誤導；上一行已說明
        _burst, _ = sends_in_window(dt, BURST_WINDOW_H)
        _mark(burst_blocked(dt), f"burst {_burst}/{BURST_MAX}（{BURST_WINDOW_H}h 內）", safety=True)
    ls = effective_last_send(dt)
    _mark(ls is not None and (dt - ls).total_seconds() < MIN_GAP_MIN * 60, "min-gap 未到")
    le = read_last_eval()
    _mark(le is not None and 0 <= (dt - le).total_seconds() < EVAL_GAP_MIN * 60, "eval-gap 未到")
    _mark(circuit_open_readonly(dt), "circuit 已熔斷", safety=True)   # 與正式路徑同判定（含冷卻自癒）

    corpus_text, ig, ig_max = _gather_dry(dt)
    tp = latest_transcript()
    tail = read_tail(tp, TAIL_TURNS) if tp else []
    out = run_claude(build_prompt(tail, count, log_last, dt, prev_msgs, corpus_text, ig, None, inject_context))

    _igt = ig.get("today_type")
    print("===== persona poke — DRY RUN（不送、不寫狀態）=====")
    print(f"時間：{dt.strftime('%Y-%m-%d %H:%M %A')}（台灣）／今天已敲 {count} 次")
    print(f"IG 狀態：{ig.get('status')}" + (f"（今日排程：{_igt}）" if _igt else ""))
    print("閘門：" + ("、".join(gates) if gates else "全通過"))
    print("---- 決策模型原始輸出 ----")
    print(out if out is not None else "（run_claude 失敗：claude 不可用 / 逾時 / 非零退出）")
    msg = parse_gate(out)
    print("---- fail-safe 解析 + 模擬送出 ----")
    if msg is None:
        print("NO_POKE → 正常路徑不會送（非 POKE: 開頭 / 空 / 超長）")
    else:
        final = msg
        if (ig.get("status") == "NOT_POSTED" and ig.get("today_type")
                and not mentions_ig(msg, ig.get("today_type"))
                and read_ig_remind(dt) < ig_max):
            r = f"對了 IG 今天那篇（{ig['today_type']}）還沒發喔"
            if len(msg) + len(r) + 4 <= MAX_POKE_CHARS:
                final = f"{msg} —— {r}"
        # 安全閘門已經擋下時不能印「會送出」——那正是 --dry 說謊的另一種形狀
        # （2026-07-29 對抗驗證：帳不可信時，上面列了阻擋原因、下面照樣印「會送出」）。
        if blocked_by_safety:
            print(f"正常路徑**不會送**（被安全骨架擋下：{'、'.join(blocked_by_safety)}）")
            print(f"（決策模型這輪的候選內容：{final}）")
        else:
            print(f"會送出：{final}")
        if final != msg:
            print("（↑含 code 端 IG 保底句；gate 若已自然提到 IG 就不會有這句）")
    print("=================================================")
    return 0


# ============================================================================
# main
# ============================================================================
def _main(force=False, dry=False, inject_context=None) -> int:
    dt = now_tw()
    if dry:                       # 純觀察：不跑維護、不寫標記、不送；照常蒐料 + 叫決策模型 → 印 stdout
        return _dry_run(dt, force, inject_context)
    _first_run_baseline(dt)

    if in_quiet_hours(dt) and not force:   # --force 繞 quiet（pacing）
        return 0
    floor_watchdog(dt)          # 最後防線先跑：熔斷卡開（磁碟壞）時仍能續報靜默（R3 attack-5）
    if circuit_open(dt):
        return 0

    gc_old_logs(dt)
    count, acct = sends_today(dt)              # 頻率讀台帳（送出前寫）、不讀 log（送出後寫）
    log_last = effective_last_send(dt)         # 「距上次」也走台帳：log 追加失敗時它才不會失準
    recent = read_recent(dt, DEDUP_WINDOW_H)   # 去重素材：過去 36h 全部，取代「今天＋昨天最後 8 則」
    prev_msgs = [(ts, m) for ts, m in recent]

    if acct == "ERROR":                        # 帳不可信 → 停送（fail-safe），別當成零筆繼續發
        log_failure(dt, "[LEDGER-UNREADABLE] 送出台帳讀不到 → 本輪停送（查 state dir 權限）")
        _setup_alert_once(dt)
        return 0
    if count >= DAILY_CEILING:
        return 0
    if burst_blocked(dt):                      # 安全閘門：--force 也不繞
        return 0
    last_send = effective_last_send(dt)
    if last_send is not None and (dt - last_send).total_seconds() < MIN_GAP_MIN * 60 and not force:
        return 0

    # eval-gap：擋 gate 評估頻率（NO_POKE 也算一次評估，否則每 tick 都叫 Opus；codex P1-4）
    # last_eval 只在「成功評估」後才寫（見下）→ claude 失敗不 throttle、讓熔斷快偵測 outage。
    last_eval = read_last_eval()
    # 0 <= delta：未來 last_eval（時鐘曾跳未來）不擋評估、讓 gate 跑並改寫成 now 自癒（R4 A4：補完 R3 只做了 last_send 的未來過濾）
    if last_eval is not None and 0 <= (dt - last_eval).total_seconds() < EVAL_GAP_MIN * 60 and not force:
        return 0

    # 蒐料（純本地、無 git）
    corpus_text, ig, angles, health_note, reminders, corpus_convo = _collect_corpus(dt, alerting=True)

    # 對話尾巴：設定檔若列了 session_tail 就用蒐料層那份，否則心跳自己讀（既有安裝走這條）。
    tail = []
    if not corpus_convo:
        tp = latest_transcript()
        if tp is None and "PIN_ME" not in str(PERSONA_PROJECT_DIR):
            # pin 已設真實路徑卻讀不到對話（專案目錄被搬／改名、或活體換工作目錄）→ 一天一則 🟡。
            # 還是佔位符（未配置／測試）不吵：那是「還沒接上」、不是「斷鏈」。
            corpus_alert_once(dt, "persona poke：讀不到 persona 對話（pin 斷鏈？查 PERSONA_PROJECT_DIR / 活體 cwd）。gate 仍會發、但沒對話脈絡。", "session")
        tail = read_tail(tp, TAIL_TURNS) if tp else []
    # y_msgs 已由 36h 滾動視窗取代（prev_msgs 本身就跨午夜）→ 不再另外讀昨天那一檔。
    out = run_claude(build_prompt(tail, count, log_last, dt, prev_msgs, corpus_text, ig, None,
                                  inject_context, angles, health_note, corpus_convo))
    if out is None:
        bump_error_and_maybe_alert(dt)   # 失敗不記 last_eval → 下個 heartbeat 重試（熔斷快偵測 outage）
        return 0
    if not write_last_eval(dt):           # 成功評估（POKE/NO_POKE）才記 → throttle 貴的 Opus
        log_failure(dt, "[STATE] last_eval 寫不進（eval-gap 失效、Opus 將每 tick 重跑）")
        _setup_alert_once(dt)             # R3 codex：state 寫失敗但 lock 可開時、熔斷/watchdog/eval-gap 全失效→否則靜默空轉，一天一則 🔴
    msg = parse_gate(out)
    if msg is None:
        set_errors(0)
        return 0

    # 重取 send_dt：長流程（Opus xhigh）可能跨午夜/跨進安靜時段 → 過期就 drop（codex P1-5）
    send_dt = now_tw()
    if in_quiet_hours(send_dt) or today_str(send_dt) != today_str(dt):
        return 0
    if burst_blocked(send_dt):         # 鎖內重算：長流程期間事件決策模型可能已經發過（安全閘門）
        return 0

    if not write_last_send(send_dt):   # at-most-once：寫不下標記就不送
        log_failure(send_dt, f"[NO-MARKER-SKIP] {msg}")
        _setup_alert_once(send_dt)     # R3 codex：state 寫失敗→熔斷計數也寫不進、無此 🔴 就靜默停擺
        bump_error_and_maybe_alert(send_dt)
        return 0

    # 提醒：以決策模型自然織進去為主，程式只在「這則它沒自己提」時補一句保底（避免同一件事唸兩次）。
    # 哪個來源有提醒、提醒句怎麼寫、怎麼判斷決策模型提過了——全部由來源模組決定，這裡只跑通用流程。
    # 計數放在送達成功之後：送失敗不吃額度（否則連幾次送不出去，額度被吃光、真人整天零提醒）。
    # 不做回滾（與 at-most-once 精神衝突）；能走到這裡代表狀態目錄可寫，計數幾乎必成。
    reminder = ""
    for reader, text, max_per_day, facts in reminders:
        mod = poke_sources.get(reader) if poke_sources else None
        already = getattr(mod, "mentioned", None)
        if already and already(msg, facts):
            continue                                   # 決策模型自己講了 → 不補、也不吃額度
        if read_ig_remind(send_dt) >= max_per_day:
            continue
        if len(msg) + len(text) + 4 <= MAX_POKE_CHARS:
            reminder = text
            break                                      # 一則 poke 最多補一個提醒，別變成公告欄
    final_msg = f"{msg} —— {reminder}" if reminder else msg
    if notify(POKE_EMOJI, final_msg):
        set_errors(0)
        if reminder and not write_ig_remind(send_dt, read_ig_remind(send_dt) + 1):   # 確認送達才計數
            log_failure(send_dt, "[IG-COUNT-FAIL] IG 提醒已送出但計數寫不進（quota 可能超發；min-gap 仍封頂 ~14/日）")
        if not append_poke(send_dt, final_msg):  # c3：已送出但寫不進當日 log → 出信號（否則 ceiling/dedup 本輪靜默失準）
            log_failure(send_dt, "[LOG-APPEND-FAIL] poke 已送出但寫不進當日 log（ceiling/dedup 本輪失準；查狀態目錄）")
    else:
        log_failure(send_dt, final_msg)
        bump_error_and_maybe_alert(send_dt)
    return 0


def _parse_args(argv):
    """無參數 → (False, False, None)＝launchd 正常路徑（行為與現行一致）。"""
    import argparse
    p = argparse.ArgumentParser(
        prog="poke_tick.py",
        description="persona proactive poke 心跳。無參數＝launchd 正常路徑（行為與現行完全一致）。",
    )
    p.add_argument("--force", action="store_true",
                   help="繞 pacing 閘門（quiet-hours / min-gap / eval-gap）；不繞安全骨架（ceiling / 去重 / POKE: fail-safe / at-most-once / 熔斷）。")
    p.add_argument("--dry", action="store_true",
                   help="純觀察：照常評估但不送 Telegram、不寫任何持久標記，把決策模型輸出印到 stdout。")
    p.add_argument("--context", default=None, metavar="TEXT",
                   help="注入一段測試素材（臨時覆寫 POKE_EXTRA_CONTEXT），逼決策模型有東西可講。")
    a = p.parse_args(argv)
    return a.force, a.dry, a.context


def main(argv=None) -> int:
    force, dry, inject = _parse_args(argv)
    if dry:                          # --dry 純觀察：不搶 lock（不寫任何東西、與正常 tick 併跑無害）
        try:
            return _main(force=force, dry=True, inject_context=inject)
        except Exception as e:       # dry 不落任何持久標記 → 例外只印 stderr、不 bump 熔斷
            print(f"[dry] 例外：{type(e).__name__}: {e}", file=sys.stderr)
            return 0
    try:
        _ensure_state_dir()
        lf = open_lock(LOCK_FILE)
    except OSError:
        _setup_alert_once(now_tw())   # 一天一則、不 48/日 風暴
        return 0
    try:
        fcntl.flock(lf, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        lf.close()
        if force:
            print("[force] 另一個 tick 正持有 lock、稍後再試。", file=sys.stderr)
        return 0
    try:
        return _main(force=force, inject_context=inject)
    except Exception as e:
        try:
            log_failure(now_tw(), f"[UNCAUGHT] {type(e).__name__}: {e}")
            bump_error_and_maybe_alert(now_tw())
        except Exception:
            pass
        return 0
    finally:
        try:
            fcntl.flock(lf, fcntl.LOCK_UN)
        finally:
            lf.close()


if __name__ == "__main__":
    sys.exit(main())
