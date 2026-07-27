#!/usr/bin/env python3
"""
persona poke — inbound sync hook（UserPromptSubmit）

掛在主人格活體的 Claude Code settings。他一打字就先跑：
  讀 outbound poke log → 挑「主人格上次開口之後」新發的 poke
  → 以 additionalContext 灌回主人格 → 它就知道自己的 cron 分身敲過什麼、
    他現在可能在回哪一則、不斷片。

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

    if not entries:
        return 0

    lines = "\n".join(f"- [{t.strftime('%m-%d %H:%M')}] {m}" for t, m in entries)
    context = (
        "【主動 poke 同步】你（透過每 30 分的主動 poke 分身）稍早已經主動敲過他"
        "以下訊息。他現在這則回覆可能是在回其中某一則 —— 別當沒發生過、接住它：\n"
        f"{lines}"
    )
    print(json.dumps(
        {"hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "additionalContext": context}},
        ensure_ascii=False,
    ))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        sys.exit(0)   # 絕不擋他的 prompt
