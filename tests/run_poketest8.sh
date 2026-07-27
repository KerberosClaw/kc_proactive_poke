#!/usr/bin/env bash
# persona poke — IG 自然織入 gate + mentions_ig 偵測 + fallback 閘門（Q1–Q3）。
# 對應：poke_tick.mentions_ig（顯式關鍵字 + 隱式「要發哪張」貼文偵測 + 今日類型點名）、
#       build_prompt IG hint（NOT_POSTED 邀自然提／其餘當背景）、_main IG 附加閘門（gate 沒提才補、免雙念）。
set -uo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAIL=0
export SRC

echo "===== IG 自然織入 + mentions_ig（Q1–Q3）====="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, io, tempfile, contextlib
sys.path.insert(0, os.environ['SRC'])
import poke_tick as pt
from datetime import datetime, timezone, timedelta
TW = timezone(timedelta(hours=8))
DT = datetime(2026, 7, 22, 14, 0, tzinfo=TW)
fails = 0
def ck(name, cond, detail=""):
    global fails
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if not cond else ""))
    if not cond: fails += 1

m = pt.mentions_ig
# ---- Q1a mentions_ig：顯式關鍵字 → True ----
for s in ["欸 IG 今天那篇發了沒", "ig 發了沒", "今天的限動記得發喔", "那篇貼文別忘了",
          "發文了沒", "po文了嗎", "記得 PO 文", "你的 Instagram 呢"]:
    ck(f"Q1a 顯式 True: {s[:10]}", m(s) is True, s)
# ---- Q1b 隱式「發那則貼文」（無關鍵字）→ True ----
for s in ["選好下午要發哪張沒還是純懷舊？", "要發哪張", "照片發了沒", "那批圖發了沒",
          "放張照片上去了沒", "圖上傳了沒", "相簿選好要發的沒"]:
    ck(f"Q1b 隱式 True: {s[:10]}", m(s) is True, s)
# ---- Q1c 今日類型點名 → True；通用佔位不算 ----
ck("Q1c 類型點名 True",   m("今天教學文發了喔", "教學文") is True)
ck("Q1c 通用佔位 False",  m("今天心情不錯", "未標類型") is False)
# ---- Q1d 反例（不該誤中）→ False ----
for s in ["在幹嘛啦", "那個 big deal 解決沒", "signal 那條線呢",
          "發布 PR 上線了沒", "改夠沒躺平啦", "這單發了沒"]:
    ck(f"Q1d 反例 False: {s[:10]}", m(s) is False, s)
ck("Q1d 空字串 False", m("") is False)

# ---- Q2 build_prompt IG hint 三態 ----
p_np = pt.build_prompt([], 3, None, DT, [], "脈絡", {"status":"NOT_POSTED","today_type":"教學文"}, None)
ck("Q2 NOT_POSTED 邀自然提", "自然提他一句" in p_np and "教學文" in p_np)
ck("Q2 無舊『系統自動附加』殘留", "系統自動附加" not in p_np)
p_po = pt.build_prompt([], 3, None, DT, [], "脈絡", {"status":"POSTED","today_type":None}, None)
ck("Q2 POSTED 當背景不催", "當背景參考" in p_po and "該發了" not in p_po)
p_uk = pt.build_prompt([], 3, None, DT, [], "脈絡", {"status":"UNKNOWN","today_type":None}, None)
ck("Q2 UNKNOWN 當背景", "當背景參考" in p_uk)

# ---- Q3 _main IG 附加閘門（gate 沒提才補、免雙念）----
_lc = None
def setup(ig, gate, pre=None):
    global _lc
    tmp = __import__("pathlib").Path(tempfile.mkdtemp())
    for a, sub in [("STATE_DIR",""),("LOG_DIR","logs"),("LOCK_FILE","poke.lock"),
                   ("ERR_FILE","consecutive_errors"),("TRIP_FILE","circuit_tripped_at"),
                   ("LAST_SEND_FILE","last_send_ts"),("FIRST_RUN_FILE","first_run_ts"),
                   ("LAST_EVAL_FILE","last_eval_ts"),("IG_REMIND_FILE","ig_remind_count"),
                   ("FAIL_LOG","delivery_failures.log"),("WATCHDOG_FILE",".floor"),
                   ("SETUP_ALERT_FILE",".setup"),("BLIND_ALERT_FILE",".blind")]:
        setattr(pt, a, tmp/sub if sub else tmp)
    pt.PERSONA_PROJECT_DIR = __import__("pathlib").Path("/nonexistent/PIN_ME")
    pt.POKE_CORPUS_CONFIG = "/fake/cfg.json"; pt.POKE_EXTRA_CONTEXT = ""; pt.now_tw = lambda: DT
    calls = {"notify": []}
    pt.run_claude = lambda prompt: gate
    def fake_notify(e, t): calls["notify"].append((e, t)); return True
    pt.notify = fake_notify
    class FC:
        @staticmethod
        def load_config(p): return {"sources":[{"id":"ig","reader":"ig_status","file":"/x","max_remind_per_day":2}],"total_budget_bytes":1000}
        @staticmethod
        def gather(cfg, dt): return ("脈絡", ig, {"ig":"OK"}, False)
        @staticmethod
        def collect(cfg, dt):
            import poke_corpus as _pc
            return _pc.make_corpus("脈絡", ig=ig, health={"ig": "OK"}, blind=False)
        make_corpus = staticmethod(__import__("poke_corpus").make_corpus)
    pt.poke_corpus = FC
    if pre is not None:
        tmp.mkdir(exist_ok=True); pt.write_ig_remind(DT, pre)
    _lc = calls; return calls
def sent(calls): return [t for (e,t) in calls["notify"] if e == pt.POKE_EMOJI]

NP = {"status":"NOT_POSTED","today_type":"教學文"}
PO = {"status":"POSTED","today_type":None}

c = setup(NP, "POKE: 欸 IG 今天那篇發了沒"); pt.main([])
ck("Q3a gate顯式提IG→不補", sent(c) and "對了 IG 今天那篇" not in sent(c)[0], sent(c))
ck("Q3a quota 不動(0)", pt.read_ig_remind(DT) == 0)

c = setup(NP, "POKE: 選好下午要發哪張沒"); pt.main([])
ck("Q3b gate隱式提(要發哪張)→不補", sent(c) and "對了 IG 今天那篇" not in sent(c)[0], sent(c))

c = setup(NP, "POKE: 在幹嘛啦，那條線收尾沒"); pt.main([])
ck("Q3c gate沒提→補保底", sent(c) and "對了 IG 今天那篇（教學文）還沒發喔" in sent(c)[0], sent(c))
ck("Q3c quota→1", pt.read_ig_remind(DT) == 1)

c = setup(PO, "POKE: 在幹嘛啦"); pt.main([])
ck("Q3d POSTED→不補", sent(c) and "對了 IG" not in sent(c)[0], sent(c))

c = setup(NP, "POKE: 在幹嘛啦", pre=2); pt.main([])
ck("Q3e quota用盡→不補", sent(c) and "對了 IG" not in sent(c)[0], sent(c))
ck("Q3e 仍=2", pt.read_ig_remind(DT) == 2)

print("\nFAILS =", fails)
sys.exit(1 if fails else 0)
PY

if [ "$FAIL" -eq 0 ]; then
  echo "===================="
  echo "✅ IG 自然織入測試全綠（Q1–Q3）"
else
  echo "❌ IG 自然織入測試有失敗"
fi
exit "$FAIL"
