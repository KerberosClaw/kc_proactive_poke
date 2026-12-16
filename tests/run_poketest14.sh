#!/usr/bin/env bash
# poketest14 — 決策模型的輸出契約（合成輸出、端到端）
#
# 契約：輸出去掉頭尾空白後，開頭必須正好是 `POKE:`（大小寫敏感），只取這一行的其餘部分；
# 其他任何形狀都不送。這份把「哪種輸出會送、送出什麼、哪種不送、算不算失敗」逐條寫死，
# 改提示詞（例如要模型先推理、或輸出多行格式）之前，先看這裡會發生什麼事。
#
# 每個案例都是真的跑 poke_tick.py / poke_event.py：假模型只把指定內容印出來，
# 假送出管道只寫檔。不裝排程、不連網、不碰真的 state 與家目錄。
set -euo pipefail
cd "$(dirname "$0")/.."

SRC="$(pwd)" python3 - <<'PY'
import json, os, subprocess, sys, tempfile
from datetime import datetime, timedelta, timezone
from pathlib import Path

SRC = Path(os.environ["SRC"])
TMP = Path(tempfile.mkdtemp(prefix="poketest14_"))
TW = timezone(timedelta(hours=8))          # 程式的日界固定在 UTC+8（poke_tick.TW）
EMOJI = "🐻"                                 # POKE_EMOJI 預設值
FAILS = 0


def ck(cond, label, detail=""):
    global FAILS
    print(("  ✅ " if cond else "  ❌ ") + label + (f"  [{detail}]" if not cond and detail else ""))
    if not cond:
        FAILS += 1


# 假模型：記一次呼叫、原樣印出 FAKE_OUT 檔的內容、用 FAKE_RC 當退出碼
CLAUDE = TMP / "claude"
CLAUDE.write_text('#!/bin/bash\necho x >> "$FAKE_CALLS"\ncat "$FAKE_OUT"\nexit "${FAKE_RC:-0}"\n')
# 每次呼叫保存一個 JSON 陣列，完整保留參數內的換行與定位字元。
NOTIFY = TMP / "notify"
NOTIFY.write_text('''#!/usr/bin/env python3
import json, os, sys
with open(os.environ["SENT"], "a", encoding="utf-8") as stream:
    print(json.dumps(sys.argv[1:], ensure_ascii=False), file=stream)
''', encoding="utf-8")
for p in (CLAUDE, NOTIFY):
    p.chmod(0o755)
PROJ = TMP / "proj"
PROJ.mkdir()
(PROJ / "s.jsonl").write_text(json.dumps({
    "type": "user", "isSidechain": False, "timestamp": "2026-01-01T02:00:00.000Z",
    "message": {"role": "user", "content": "合成對話"}}, ensure_ascii=False) + "\n", encoding="utf-8")

_case = 0


def fresh(rc=0):
    """一個案例一份乾淨的 state、家目錄與紀錄檔。環境從零組起，不繼承呼叫端的 POKE_* 設定。"""
    global _case
    _case += 1
    d = TMP / f"c{_case}"
    (d / "state").mkdir(parents=True)
    (d / "home").mkdir()
    (d / "events").mkdir()
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "HOME": str(d / "home"),
        "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8",
        "TMPDIR": str(d),
        "POKE_STATE_DIR": str(d / "state"),
        "POKE_EVENT_DIR": str(d / "events"),
        "PERSONA_PROJECT_DIR": str(PROJ),
        "POKE_SYSTEM_PROMPT": str(SRC / "poke_system_prompt.md"),
        "POKE_NOTIFY_CMD": str(NOTIFY),
        "CLAUDE_BIN": str(CLAUDE),
        "POKE_CLAUDE_CWD": str(d),
        "POKE_QUIET_START": "0", "POKE_QUIET_END": "0",    # 關掉安靜時段：結果不隨執行時刻改變
        "FAKE_OUT": str(d / "out.txt"),
        "FAKE_RC": str(rc),
        "FAKE_CALLS": str(d / "calls"),
        "SENT": str(d / "sent"),
    }
    return d, env


def run(script, out, rc=0, d_env=None):
    d, env = d_env or fresh(rc)
    Path(env["FAKE_OUT"]).write_bytes(out.encode("utf-8"))
    env["FAKE_RC"] = str(rc)
    r = subprocess.run([sys.executable, str(SRC / script)], env=env, capture_output=True, text=True)
    assert r.returncode == 0, (script, r.returncode, r.stderr[-300:])
    return d, env


def sent(d):
    """只算真正的 poke（🔴/🟡 是告警，不算敲人）。"""
    p = d / "sent"
    if not p.exists():
        return []
    rows = [json.loads(ln) for ln in p.read_text(encoding="utf-8").split("\n") if ln]
    return [text for emoji, text in rows if emoji == EMOJI]


def errors(d):
    p = d / "state" / "consecutive_errors"
    return p.read_text().strip() if p.exists() else "（無）"


def evaluated(d):
    return (d / "state" / "last_eval_ts").exists()


def logged(d):
    return "".join(p.read_text(encoding="utf-8") for p in (d / "state" / "logs").glob("pokes_*.log")) \
        if (d / "state" / "logs").exists() else ""


probe, probe_env = fresh()
sample = "一\nPOKE: 二\t三"
subprocess.run([str(NOTIFY), EMOJI, sample], env=probe_env, check=True)
ck(sent(probe) == [sample], "假通知保留完整多行參數")


print("== poketest14：決策模型輸出契約（輪詢 poke_tick.py）==")

d, _ = run("poke_tick.py", "POKE: 晚餐吃了沒")
ck(sent(d) == ["晚餐吃了沒"], "O1 `POKE: 訊息` → 送出 marker 之後的文字", sent(d))
ck("晚餐吃了沒" in logged(d) and errors(d) == "0", "O1 寫進當日 log、錯誤數歸零")

d, _ = run("poke_tick.py", "")
ck(sent(d) == [] and errors(d) == "0" and evaluated(d),
   "O2 空輸出（退出碼 0）→ 不送；算一次完成的評估，不算失敗", f"{sent(d)} err={errors(d)}")

d, _ = run("poke_tick.py", "  \n\n\t ")
ck(sent(d) == [] and errors(d) == "0" and evaluated(d), "O3 只有空白 → 同空輸出")

d, _ = run("poke_tick.py", "<<NO_POKE>>")
ck(sent(d) == [] and errors(d) == "0" and evaluated(d), "O4 哨兵 <<NO_POKE>> → 不送、不算失敗")

d, _ = run("poke_tick.py", "POKE: 第一行\n（理由：今天行程很滿，晚點再問）")
ck(sent(d) == ["第一行"], "O5 marker 後多出的行 → 只送第一行", sent(d))
ck("理由" not in logged(d) and "理由" not in (d / "sent").read_text(encoding="utf-8"),
   "O5 多出的行不進送出內容、也不進 log")

d, _ = run("poke_tick.py", "POKE: 一\nPOKE: 二")
ck(sent(d) == ["一"], "O6 兩行都帶 marker → 只送第一行、只送一次", sent(d))

d, _ = run("poke_tick.py", "先想一下再決定。\nPOKE: 晚安")
ck(sent(d) == [], "O7 推理在前、POKE: 在第二行 → 不送（不會往下找 marker）", sent(d))

d, _ = run("poke_tick.py", "<<NO_POKE>>\nPOKE: 晚安")
ck(sent(d) == [], "O8 哨兵在前、POKE: 在後 → 不送", sent(d))

d, _ = run("poke_tick.py", "POKE:\n訊息寫在下一行")
ck(sent(d) == [], "O9 marker 那行是空的、訊息在下一行 → 不送", sent(d))

d, _ = run("poke_tick.py", "\n\n   POKE:   前後   空白  \n")
ck(sent(d) == ["前後 空白"], "O10 頭尾空白先去掉、行內連續空白併成一個", sent(d))

d, _ = run("poke_tick.py", "POKE:沒有空格")
ck(sent(d) == ["沒有空格"], "O11 marker 後不必有空格", sent(d))

bad_shapes = ["Poke: x", "poke: x", "POKE：x", "POKE x", "**POKE:** x", "`POKE: x`",
              "> POKE: x", "「POKE: x」", "- POKE: x", "NO_POKE"]
leaked = []
for s in bad_shapes:
    d, _ = run("poke_tick.py", s)
    if sent(d):
        leaked.append(s)
ck(not leaked, f"O12 格式不對（大小寫、全形冒號、包裝、條列…共 {len(bad_shapes)} 種）→ 全部不送", leaked)

d, _ = run("poke_tick.py", "POKE: " + "字" * 300)
ck(sent(d) == ["字" * 300], "O13 剛好 300 字 → 送")
d, _ = run("poke_tick.py", "POKE: " + "字" * 301)
ck(sent(d) == [], "O13 301 字 → 整則丟掉（不截斷）", [len(x) for x in sent(d)])

d, _ = run("poke_tick.py", "POKE: 退出碼不是 0", rc=1)
ck(sent(d) == [] and errors(d) == "1" and not evaluated(d),
   "O14 模型呼叫失敗（非 0 退出）→ 就算有 POKE: 也不送；計入熔斷、不記評估", f"{sent(d)} err={errors(d)}")


print("== poketest14：事件路徑（poke_event.py）共用同一份契約，且重送不重講 ==")


def event_line(name, received_at, at):
    return json.dumps({"schema_version": 1, "kind": "arrival", "name": name,
                       "received_at": received_at.isoformat(timespec="seconds"),
                       "at": at.isoformat(timespec="seconds")}, ensure_ascii=False) + "\n"


def write_events(d, lines):
    now = datetime.now(TW)
    p = d / "events" / f"events_{now.strftime('%Y%m%d')}.jsonl"
    with open(p, "a", encoding="utf-8") as f:
        f.writelines(lines)


def calls(d):
    p = d / "calls"
    return len(p.read_text().splitlines()) if p.exists() else 0


def drop_event_pacing(d):
    """拿掉事件自己的間隔與同地點冷卻，只留下水位這一道，D2/D3 才是在測水位。"""
    for name in ("last_event_send_ts", "event_announced.json"):
        (d / "state" / name).unlink(missing_ok=True)


now = datetime.now(TW)
ev = event_line("合成地點", now - timedelta(seconds=5), now - timedelta(minutes=2))

d, env = fresh()
write_events(d, [ev, ev])                                   # 同一筆事件在一批裡出現兩次
run("poke_event.py", "POKE: 到了喔", d_env=(d, env))
ck(sent(d) == ["到了喔"] and calls(d) == 1, "D1 同一筆事件在同一批出現兩次 → 只問一次模型、只講一次", sent(d))
drop_event_pacing(d)
write_events(d, [ev])                                       # 事件來源重送同一筆（received_at 相同）
run("poke_event.py", "POKE: 到了喔", d_env=(d, env))
ck(sent(d) == ["到了喔"] and calls(d) == 1, "D2 處理過的事件被重送 → 不重講、不再問模型", f"{sent(d)} calls={calls(d)}")
drop_event_pacing(d)
write_events(d, [event_line("另一個合成地點", now - timedelta(minutes=10), now - timedelta(minutes=3))])
run("poke_event.py", "POKE: 又來了", d_env=(d, env))
ck(sent(d) == ["到了喔"] and calls(d) == 1, "D3 補進一筆 received_at 比水位還舊的事件 → 不處理", f"{sent(d)} calls={calls(d)}")

d, env = fresh()
write_events(d, [ev])
run("poke_event.py", "POKE: 到了喔\n（附註：這行不該送出）", d_env=(d, env))
ck(sent(d) == ["到了喔"], "D4 事件路徑也只取第一行", sent(d))

d, env = fresh()
write_events(d, [ev])
run("poke_event.py", "", d_env=(d, env))
ck(sent(d) == [] and errors(d) == "0", "D5 事件路徑空輸出 → 不送、不算失敗", f"{sent(d)} err={errors(d)}")

print("=" * 20)
print(f"FAILS = {FAILS}")
if FAILS:
    raise SystemExit(1)
__import__("shutil").rmtree(TMP, ignore_errors=True)    # 失敗時保留，方便查
print("✅ 決策模型輸出契約全綠（O1–O14、D1–D5）")
PY
