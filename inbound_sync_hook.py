#!/usr/bin/env python3
"""
persona poke — inbound sync hook（UserPromptSubmit）

掛在主人格活體的 Claude Code settings。他一打字就先跑：
  讀 outbound poke log → 挑「主人格上次開口之後」新發的 poke
  → 以 additionalContext 灌回主人格 → 它就知道自己的 cron 分身敲過什麼、
    他現在可能在回哪一則、不斷片。

第二段（2026-07-27 加）：**分身「看到但沒說」的事件**。
  poke log 只記錄「說了什麼」，不記錄「看到什麼」——判官決定不講的時候整條管線是空的，
  主人格連「有事情發生過但被吞掉」都不知道。他被問「怎麼沒動靜」時只剩下編一個，
  而那正是我們在修的失效模式（拿不到資料卻給了斷言）。
  所以這裡直接讀事件 sidecar 落的 jsonl，把「看到什麼」也一起灌 —— 包含上游判不出名字的那種
  （`decision_status = unresolved`），它們刻意不喚醒判官（不吃每日額度），但主人格該知道。

坑：主人格是 headless `--bg worker`。UserPromptSubmit 到底 fire 不 fire、
additionalContext 的確切契約，需在 install 時於該 runtime 實測（見 README_handoff）。
本 hook 任何情況都**靜默失敗**（exit 0、不輸出）—— 絕不擋掉他的 prompt。

防誤觸：poke 自己的 gate `claude -p` 會帶 POKE_SELF_CALL=1；偵測到就 no-op
（否則 poke 的判斷 prompt 會被灌進「你在回他」的 context、偏了 gate、review #3）。

契約（現行 Claude Code）：
  stdin  = JSON，含 transcript_path / session_id / cwd / prompt / hook_event_name
  stdout = JSON：{"hookSpecificOutput":{"hookEventName":"UserPromptSubmit",
                                        "additionalContext":"..."}}
"""
from __future__ import annotations

import os
import re
import sys
import json
from datetime import datetime, timedelta, timezone
from pathlib import Path

TW = timezone(timedelta(hours=8))
POKE_STATE_DIR = Path(os.environ.get("POKE_STATE_DIR", "~/.claude/persona_poke")).expanduser()
LOG_DIR = POKE_STATE_DIR / "logs"
# 與 poke_tick 一致：timestamp 必帶 offset（naive 一律不收）
ENTRY_RE = re.compile(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+\-]\d{2}:\d{2})\t(.*)$")
TAIL_BYTES = 1048576   # 找最後 assistant ts 只讀檔尾這麼多 bytes（主 session 熱路徑、不全檔掃）
FALLBACK_MAX = 8       # 抓不到 cutoff 時最多注入幾筆（免每次 prompt 重灌整天）

# ── 事件 sidecar（看到什麼）─────────────────────────────────────────────────
# 路徑走 env，與判官那側同一個變數名；預設值與事件 sidecar 的預設輸出對齊。
EVENT_DIR = Path(os.environ.get("POKE_EVENT_DIR", "~/.local/share/proactive-poke/events")).expanduser()
EVENT_MAX = 6            # 最多注入幾則（hook 在主人格每次打字的阻塞熱路徑上，寧可少）
EVENT_FILE_CAP = 262144  # 單一事件檔最多讀這麼多 bytes（壞掉/被灌爆時不拖垮打字）


def _log_for(dt: datetime) -> Path:
    return LOG_DIR / f"pokes_{dt.strftime('%Y%m%d')}.log"


def read_entries(p: Path) -> list[tuple[datetime, str]]:
    out: list[tuple[datetime, str]] = []
    try:
        text = p.read_text(encoding="utf-8")
    except OSError:
        return out
    for line in text.splitlines():
        m = ENTRY_RE.match(line)
        if not m:
            continue
        try:
            ts = datetime.fromisoformat(m.group(1))
        except ValueError:
            continue
        if ts.tzinfo is None:
            continue
        out.append((ts, m.group(2)))
    return out


# 上游的原因碼 → 給主人格看的白話。認不得的原因碼原樣帶過去（別吃掉新來的種類）。
REASON_TEXT = {
    "insufficient_live_evidence": "證據不足",
    "conflicting_landmark_evidence": "證據互相打架",
    "no_landmark_candidate": "不是你命名過的地方",
}


def _event_file_for(dt: datetime) -> Path:
    return EVENT_DIR / f"events_{dt.strftime('%Y%m%d')}.jsonl"


def _event_ts(ev: dict) -> datetime | None:
    """事件「發生」的時刻。刻意不用 received_at —— 離線佇列補傳會讓它是「剛剛」，
    但事情是早上發生的（事件檔契約第一條）。"""
    for k in ("departed_at" if ev.get("kind") == "departure" else "arrived_at", "at", "arrived_at"):
        raw = ev.get(k)
        if isinstance(raw, str) and raw:
            try:
                t = datetime.fromisoformat(raw.replace("Z", "+00:00"))
            except ValueError:
                continue
            # naive 才補預設時區（實測事件檔都帶 offset，這只是防呆）。
            # **不轉成任何固定時區** —— 顯示走相對時間，見 _ago()。
            return t if t.tzinfo else t.replace(tzinfo=TW)
    return None


def _ago(now: datetime, ts: datetime) -> str:
    """相對時間。

    🔴 **刻意不印絕對時鐘時間。** 他人在哪個時區是會變的（去日本就 +9），而這整套
    poke 系統的時鐘是寫死 +8 的。寫死的地方在他出國時會整份對不上他手上的錶，
    而且錯得很安靜 —— 主人格只會照著講，不會發現。相對時間沒有這個問題：
    「約 40 分鐘前」在地球上任何地方都成立。

    （註：讀哪一天的檔仍然吃 +8，因為**寫檔那側**就是用 +8 切日的 —— 那是檔案格式的
    一部分、不是顯示選擇。要改得從寫入端一起改。）"""
    mins = int((now - ts).total_seconds() // 60)
    if mins < 0:
        return "剛剛"
    if mins < 60:
        return "剛剛" if mins < 1 else f"約 {mins} 分鐘前"
    hrs = mins / 60.0
    if hrs < 24:
        return f"約 {hrs:.1f} 小時前".replace(".0 ", " ")
    return f"約 {int(hrs // 24)} 天前"


def read_events(p: Path) -> list[tuple[datetime, str]]:
    """讀事件檔，回 (發生時刻, 一行白話)。畸形行一律跳過、絕不拋。"""
    out: list[tuple[datetime, str]] = []
    try:
        if p.stat().st_size > EVENT_FILE_CAP:
            return out                      # 檔案異常肥 → 放棄這一份，不拖垮打字
        text = p.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return out
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            ev = json.loads(line)
        except ValueError:
            continue
        if not isinstance(ev, dict):
            continue
        ts = _event_ts(ev)
        if ts is None:
            continue
        kind = ev.get("kind")
        verb = {"arrival": "到達", "departure": "離開"}.get(kind, str(kind))
        name = ev.get("name")
        if isinstance(name, str) and name.strip():
            desc = f"{verb}「{name.strip()}」"
        else:
            # 上游有看到一段停留，但裁決判不出名字 —— 這正是原本會整個消失的那一種
            rc = ev.get("reason_code")
            why = REASON_TEXT.get(rc, rc if isinstance(rc, str) and rc else "原因不明")
            n = ev.get("evidence_count")
            n_txt = f"、證據 {n} 筆" if isinstance(n, int) else ""
            desc = f"{verb}某處 —— 系統判不出是哪裡（{why}{n_txt}）"
        out.append((ts, desc))
    return out


def last_persona_turn_ts(transcript_path: str) -> datetime | None:
    """主人格上次開口（assistant）的時間。**只讀檔尾 TAIL_BYTES**——這 hook 跑在主人格
    每次 UserPromptSubmit 的阻塞熱路徑，長 session 全檔掃會讓每次打字都變慢（review F5/B-P1a）。"""
    if not transcript_path:
        return None
    p = Path(transcript_path).expanduser()
    try:
        size = p.stat().st_size
        with open(p, "rb") as f:
            if size > TAIL_BYTES:
                f.seek(size - TAIL_BYTES)
                f.readline()          # 丟掉可能被切半的首行
            chunk = f.read()
    except OSError:
        return None
    last: datetime | None = None
    for line in chunk.decode("utf-8", errors="replace").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            o = json.loads(line)
        except (ValueError, TypeError):
            continue
        if isinstance(o, dict) and o.get("type") == "assistant":
            ts = o.get("timestamp")
            if ts:
                try:
                    last = datetime.fromisoformat(str(ts).replace("Z", "+00:00"))
                except (ValueError, TypeError):
                    pass
    return last


def main() -> int:
    # 防誤觸：poke 自己的 gate call 不注入（見檔頭）
    if os.environ.get("POKE_SELF_CALL") == "1":
        return 0

    try:
        payload = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError):
        payload = {}

    now = datetime.now(TW)
    cutoff = last_persona_turn_ts(payload.get("transcript_path", ""))
    if cutoff is not None and cutoff.tzinfo is None:
        cutoff = cutoff.replace(tzinfo=timezone.utc)

    if cutoff is None:
        # 抓不到基準 → 只給今天最近 FALLBACK_MAX 筆（有界、免每次 prompt 重灌整天）
        entries = read_entries(_log_for(now))
        entries.sort(key=lambda e: e[0])
        entries = entries[-FALLBACK_MAX:]
    else:
        # 有基準 → 今天 + 昨天，濾出「上次開口之後」的（跨午夜不斷；舊的自然被 cutoff 濾掉）
        entries = read_entries(_log_for(now)) + read_entries(_log_for(now - timedelta(days=1)))
        entries = [(t, m) for t, m in entries if t > cutoff]
        entries.sort(key=lambda e: e[0])

    # 分身「看到什麼」——與上面「說了什麼」是兩回事，且沒說的時候只有這裡有紀錄
    events = read_events(_event_file_for(now)) + read_events(_event_file_for(now - timedelta(days=1)))
    if cutoff is not None:
        events = [(t, m) for t, m in events if t > cutoff]
    events.sort(key=lambda e: e[0])
    events = events[-EVENT_MAX:]

    if not entries and not events:
        return 0

    blocks: list[str] = []
    if entries:
        lines = "\n".join(f"- [{t.strftime('%m-%d %H:%M')}] {m}" for t, m in entries)
        blocks.append(
            "【主動 poke 同步】你（透過每 30 分的主動 poke 分身）稍早已經主動敲過他"
            "以下訊息。他現在這則回覆可能是在回其中某一則 —— 別當沒發生過、接住它：\n"
            f"{lines}"
        )
    if events:
        elines = "\n".join(f"- [{_ago(now, t)}] {m}" for t, m in events)
        blocks.append(
            "【看到但不一定說了】以下是這段期間進來的位置事件。**有進來不等於你講過** —— "
            "判官可能判斷無聊或撞到節奏限制而沒發。他要是問「怎麼沒動靜」，"
            "照這份講讀數就好；**判不出名字的那幾則，原因就寫在括號裡，不要自己補一套解釋**：\n"
            f"{elines}"
        )

    print(json.dumps(
        {"hookSpecificOutput": {"hookEventName": "UserPromptSubmit",
                                "additionalContext": "\n\n".join(blocks)}},
        ensure_ascii=False,
    ))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        sys.exit(0)   # 絕不擋他的 prompt
