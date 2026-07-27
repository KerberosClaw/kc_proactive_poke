#!/usr/bin/env bash
# persona poke — debug mode 測試（P1–P8）。ROADMAP §2：--force / --dry / --context。
# 驗收紅線：--force 只繞 pacing（不繞 ceiling/去重/fail-safe/at-most-once/熔斷）；
#           --dry 不送、不落任何持久標記；無 flag ＝ 現行行為一位元不變。
set -uo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAIL=0
export SRC

echo "===== debug mode（P1–P8）====="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, io, tempfile, contextlib
sys.path.insert(0, os.environ['SRC'])
import poke_tick as pt
from datetime import datetime, timezone, timedelta
TW = timezone(timedelta(hours=8))
DT = datetime(2026, 7, 22, 14, 0, tzinfo=TW)   # 白天、非安靜時段
fails = 0
def ck(name, cond, detail=""):
    global fails
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if not cond else ""))
    if not cond: fails += 1

_last_calls = None
def setup(ig=None, gate="POKE: 在幹嘛啦", pre=None):
    global _last_calls
    tmp = __import__("pathlib").Path(tempfile.mkdtemp())
    for attr, sub in [("STATE_DIR", ""), ("LOG_DIR", "logs"), ("LOCK_FILE", "poke.lock"),
                      ("ERR_FILE", "consecutive_errors"), ("TRIP_FILE", "circuit_tripped_at"),
                      ("LAST_SEND_FILE", "last_send_ts"), ("FIRST_RUN_FILE", "first_run_ts"),
                      ("LAST_EVAL_FILE", "last_eval_ts"), ("IG_REMIND_FILE", "ig_remind_count"),
                      ("FAIL_LOG", "delivery_failures.log"), ("WATCHDOG_FILE", ".floor"),
                      ("SETUP_ALERT_FILE", ".setup"), ("BLIND_ALERT_FILE", ".blind")]:
        setattr(pt, attr, tmp / sub if sub else tmp)
    pt.PERSONA_PROJECT_DIR = __import__("pathlib").Path("/nonexistent/PIN_ME")  # 含 PIN_ME → 不觸發 session 告警
    pt.POKE_CORPUS_CONFIG = "/fake/cfg.json"
    pt.POKE_EXTRA_CONTEXT = ""
    pt.now_tw = lambda: DT
    calls = {"claude": 0, "notify": [], "last_prompt": ""}
    def fake_claude(prompt):
        calls["claude"] += 1; calls["last_prompt"] = prompt; return gate
    pt.run_claude = fake_claude
    def fake_notify(emoji, text):
        calls["notify"].append((emoji, text)); return True
    pt.notify = fake_notify
    IG = ig or {"status": "UNKNOWN", "today_type": None}
    class FC:
        @staticmethod
        def load_config(p):
            return {"sources": [{"id": "ig", "reader": "ig_status", "file": "/x", "max_remind_per_day": 2}],
                    "total_budget_bytes": 1000}
        @staticmethod
        def gather(cfg, dt): return ("工作脈絡", IG, {"ig": "OK"}, False)
        @staticmethod
        def collect(cfg, dt):
            import poke_corpus as _pc
            return _pc.make_corpus("工作脈絡", ig=IG, health={"ig": "OK"}, blind=False)
    pt.poke_corpus = FC
    if pre is not None:
        tmp.mkdir(exist_ok=True); pt.write_ig_remind(DT, pre)
    _last_calls = calls
    return tmp, calls

def poke_notifs(calls):
    return [t for (e, t) in calls["notify"] if e == pt.POKE_EMOJI]

def run_capture(argv):
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        pt.main(argv)
    return buf.getvalue()

# ---- P1 argparse：無參數＝正常路徑 ----
ck("P1 無參數→(F,F,None)",       pt._parse_args([]) == (False, False, None))
ck("P1 --force",                 pt._parse_args(["--force"]) == (True, False, None))
ck("P1 --dry",                   pt._parse_args(["--dry"]) == (False, True, None))
ck("P1 --context",               pt._parse_args(["--context", "素材X"]) == (False, False, "素材X"))
ck("P1 全開",                    pt._parse_args(["--force", "--dry", "--context", "hi"]) == (True, True, "hi"))

# ---- P2 --dry：不送、不落任何持久標記、印 stdout ----
setup(ig={"status": "NOT_POSTED", "today_type": "教學文"}, gate="POKE: 測試訊息")
out = run_capture(["--dry", "--force", "--context", "逼你講話"])
ck("P2 dry 不送(notify 0)",       len(_last_calls["notify"]) == 0)
ck("P2 dry 不寫 last_send",       not pt.LAST_SEND_FILE.exists())
ck("P2 dry 不寫 last_eval",       not pt.LAST_EVAL_FILE.exists())
ck("P2 dry 不寫 ig_remind",       not pt.IG_REMIND_FILE.exists())
ck("P2 dry 不寫 first_run",       not pt.FIRST_RUN_FILE.exists())
ck("P2 dry 不建 log 目錄",        not pt.LOG_DIR.exists())
ck("P2 dry 印 DRY RUN",           "DRY RUN" in out)
ck("P2 dry 印決策模型輸出",           "測試訊息" in out)
ck("P2 dry --context 進 prompt",  "逼你講話" in _last_calls["last_prompt"])
ck("P2 dry 模擬 IG 保底句",       "對了 IG 今天那篇（教學文）還沒發喔" in out)

# ---- P3 --dry 無 --force：決策模型仍照常評估、pacing 只標示不擋 ----
tmp, _ = setup(gate="POKE: hi")
pt.write_last_send(DT)   # recent → 正常路徑 min-gap 會擋
out = run_capture(["--dry"])
ck("P3 dry 仍評估決策模型(pacing 擋也評)", _last_calls["claude"] == 1)
ck("P3 dry 標示 min-gap",         "min-gap" in out)

# ---- P4 --force（非 dry）：繞 min-gap 真送 + 落 last_send（at-most-once）----
setup(gate="POKE: 強制戳", ig={"status": "UNKNOWN", "today_type": None})
pt.write_last_send(DT)   # recent → 無 --force 會被 min-gap 擋
pt.main(["--force"])
ck("P4 force 繞 min-gap 真送",     len(poke_notifs(_last_calls)) == 1)
ck("P4 force 落 last_send",        pt.LAST_SEND_FILE.exists())

# ---- P5 --force 不繞 daily ceiling（安全紅線）----
setup(gate="POKE: x")
pt.LOG_DIR.mkdir(parents=True, exist_ok=True)
for i in range(pt.DAILY_CEILING):
    pt.append_poke(DT, f"poke{i}")
pt.main(["--force"])
ck("P5 force 不繞 ceiling → 不送",  len(poke_notifs(_last_calls)) == 0)
ck("P5 force ceiling → gate 未叫",  _last_calls["claude"] == 0)

# ---- P6 無 flag：正常路徑一位元不變（pacing 擋＝不送、暢通＝送）----
setup(gate="POKE: x")
pt.write_last_send(DT)   # recent → 擋
pt.main([])
ck("P6 no-flag pacing 擋 → 不送",   len(poke_notifs(_last_calls)) == 0)
ck("P6 no-flag pacing 擋 → 未叫 gate", _last_calls["claude"] == 0)
setup(gate="POKE: 正常戳", ig={"status": "UNKNOWN", "today_type": None})
pt.main([])              # 無 last_send、暢通
ck("P6b no-flag 暢通 → 正常送",     len(poke_notifs(_last_calls)) == 1)

# ---- P7 --context 注入 build_prompt + 覆寫 POKE_EXTRA_CONTEXT ----
IGU = {"status": "UNKNOWN", "today_type": None}
p = pt.build_prompt([], 0, None, DT, [], "脈絡", IGU, None, "注入素材ZZZ")
ck("P7 context 進 prompt",         "注入素材ZZZ" in p and "測試注入素材" in p)
f = tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False, encoding="utf-8")
f.write("檔案內容YYY"); f.close()
pt.POKE_EXTRA_CONTEXT = f.name
p2 = pt.build_prompt([], 0, None, DT, [], "脈絡", IGU, None, "注入素材ZZZ")
ck("P7 context 覆寫 EXTRA",         "注入素材ZZZ" in p2 and "檔案內容YYY" not in p2)
pt.POKE_EXTRA_CONTEXT = ""

# ---- P8 --dry：gate 已自然提到 IG → 模擬不補（免雙念）----
setup(ig={"status": "NOT_POSTED", "today_type": "教學文"}, gate="POKE: 欸 IG 發了沒")
out = run_capture(["--dry", "--force"])
ck("P8 dry gate提IG→模擬不補",     "對了 IG 今天那篇" not in out)

print("\nFAILS =", fails)
sys.exit(1 if fails else 0)
PY

if [ "$FAIL" -eq 0 ]; then
  echo "===================="
  echo "✅ debug mode 測試全綠（P1–P8）"
else
  echo "❌ debug mode 測試有失敗"
fi
exit "$FAIL"
