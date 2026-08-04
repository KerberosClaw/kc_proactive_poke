#!/usr/bin/env bash
# persona poke — 蒐料層測試（K1–K17）。corpus module + poke_tick 整合。
set -uo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
FAIL=0
export SRC T

echo "===== poke_corpus module（K1–K11）====="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, json, tempfile, shutil
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
from datetime import datetime, timezone, timedelta
TW = timezone(timedelta(hours=8))
dt = datetime(2026, 7, 21, 14, 0, tzinfo=TW)

# K1 load_config
d = tempfile.mkdtemp()
def w(o, name='cfg.json'):
    p = os.path.join(d, name); open(p, 'w', encoding='utf-8').write(json.dumps(o)); return p
good = {"schema_version": 1, "total_budget_bytes": 1000, "sources": [{"id": "a", "reader": "ig_status", "file": "/x"}]}
assert c.load_config(w(good))
assert c.load_config(w({**good, "schema_version": 2}, 'a.json')) is None
assert c.load_config(w({**good, "sources": []}, 'b.json')) is None
assert c.load_config(w({"schema_version": 1, "sources": [{"id": "a", "reader": "nope"}]}, 'e.json')) is None
assert c.load_config(w({"schema_version": 1, "sources": [{"id": "a", "reader": "ig_status"}, {"id": "a", "reader": "wiki_people_recent", "dir": "/x"}]}, 'f.json')) is None
open(os.path.join(d, 'bad'), 'w').write('{not json')
assert c.load_config(os.path.join(d, 'bad')) is None
assert c.load_config('/nonexistent/xyz') is None
print("  ✅ K1 load_config 驗證（schema/dup/unknown/malformed/missing）")

# K2 journal head+tail / 缺檔容錯
d = tempfile.mkdtemp()
open(os.path.join(d, '20260721.md'), 'w', encoding='utf-8').write("EOD 摘要行\n第二行\n" + "x" * 5000)
b, st = c._r_journal({"dir": d, "days": ["today", "tomorrow"], "head_lines": 2, "tail_bytes": 1000}, {"today8": "20260721", "tomorrow8": "20260722"})
assert st == "OK" and "EOD 摘要行" in b[0][1] and len(b[0][1]) < 3000, (st, len(b[0][1]))
d2 = tempfile.mkdtemp()
b2, s2 = c._r_journal({"dir": d2, "days": ["today"]}, {"today8": "20260721", "tomorrow8": "20260722"})
assert s2 == "EXPECTED_ABSENT" and b2 == []
print("  ✅ K2 journal head+tail / 缺檔容錯（不炸）")

# K3 wiki_entries 嚴格日期檔名
d = tempfile.mkdtemp()
for n in ["20260719.md", "20260720.md", "20260721.md", "notes.md", "README.md"]:
    open(os.path.join(d, n), 'w', encoding='utf-8').write("內容 " + n)
b, st = c._r_wiki_entries({"dir": d, "n": 2, "byte_cap": 2000}, {})
labels = " ".join(x[0] for x in b)
assert st == "OK" and "20260721" in labels and "20260720" in labels
assert "notes" not in labels and "README" not in labels
print("  ✅ K3 wiki_entries 嚴格日期檔名 + 最新 n")

# K4 people mtime + 含空格檔名
d = tempfile.mkdtemp()
for i, n in enumerate(["黑熊.md", "Wei Hong.md", "東皇太一.md"]):
    p = os.path.join(d, n); open(p, 'w', encoding='utf-8').write("頁 " + n); os.utime(p, (1000 + i, 1000 + i))
b, st = c._r_wiki_people({"dir": d, "n": 2, "byte_cap": 2000}, {})
labels = " ".join(x[0] for x in b)
assert st == "OK" and "東皇太一" in labels and "Wei Hong" in labels, labels
print("  ✅ K4 people mtime 排序 + 含空格檔名")

# K5 gossip 只挑含標記頁
d = tempfile.mkdtemp()
open(os.path.join(d, 'A.md'), 'w', encoding='utf-8').write("frontmatter\n與使用者：待補 到底怎樣\n其他行\n")
open(os.path.join(d, '白白.md'), 'w', encoding='utf-8').write("沒有標記的頁\n")
open(os.path.join(d, 'B.md'), 'w', encoding='utf-8').write("狀態 待本人回 某事\n")
b, st = c._r_open_slots({"dir": d, "patterns": ["待補", "待本人回"], "n": 2, "byte_cap": 2000}, {})
allt = " ".join(x[1] for x in b)
assert st == "OK" and ("待補 到底怎樣" in allt or "待本人回 某事" in allt) and "沒有標記" not in allt
print("  ✅ K5 gossip 只挑含標記頁 + 抽標記行")

# K6 persona journal 首個有意義行
d = tempfile.mkdtemp()
open(os.path.join(d, '20260720.md'), 'w', encoding='utf-8').write("---\n2026-07-20｜主線：X｜人：Y\nbody\n")
open(os.path.join(d, '20260721.md'), 'w', encoding='utf-8').write("\n\n2026-07-21｜主線：Z\n更多\n")
b, st = c._r_persona_journal({"dir": d, "n": 5, "byte_cap": 500}, {})
t = b[0][1]
assert st == "OK" and "2026-07-20｜主線：X" in t and "2026-07-21｜主線：Z" in t and t.split("\n")[0] != "---"
print("  ✅ K6 persona journal 首個有意義行（跳過 ---）")

# K7 路徑限制：symlink/穿越全擋、regular 過
d = tempfile.mkdtemp()
reg = os.path.join(d, 'ok.md'); open(reg, 'w', encoding='utf-8').write("正常內容")
outside = tempfile.mkdtemp(); secret = os.path.join(outside, 'secret'); open(secret, 'w').write("SECRET")
os.symlink(secret, os.path.join(d, 'evil_out.md'))
os.symlink(reg, os.path.join(d, 'evil_in.md'))
assert c._decode(c._safe_read_bytes(d, reg, 1000)) == "正常內容"
assert c._safe_read_bytes(d, os.path.join(d, 'evil_out.md'), 1000) is None   # symlink 指外
assert c._safe_read_bytes(d, os.path.join(d, 'evil_in.md'), 1000) is None    # symlink（O_NOFOLLOW）
assert c._safe_read_bytes(d, os.path.join(d, '..', '..', 'etc', 'hosts'), 1000) is None  # 穿越
print("  ✅ K7 路徑限制：symlink/穿越全擋、regular 過")

# K8 GITCRYPT 密文殘骸跳過
d = tempfile.mkdtemp(); p = os.path.join(d, 'enc.md')
open(p, 'wb').write(b"\x00GITCRYPT\x00" + b"binarystuff" * 10)
assert c._safe_read_bytes(d, p, 1000) is None
print("  ✅ K8 GITCRYPT 密文殘骸跳過")

# K9 IG parse
ctx = {"today_iso": "2026-07-21"}
d = tempfile.mkdtemp(); cnt = [0]
def wp(body):
    cnt[0] += 1; p = os.path.join(d, 'posts_%d.md' % cnt[0]); open(p, 'w', encoding='utf-8').write(body); return p
hdr = "| 日期 | 平台 | 類型 | keepers | 文案 | URL | 狀態 | 反應 |\n|---|---|---|---|---|---|---|---|\n"
# scheduled today + Vero posted today BELOW section（框界測試：Vero 不得外洩、不得翻成 POSTED）
body1 = ("## 公開（FB / IG）\n" + hdr
         + "| 2026-07-21 `scheduled` | IG | 形象（測試 solo） | k | 私密文案不該外洩 | _待發_ | **scheduled**（潤稿）| — |\n"
         + "| 2020-01-01 | FB | 舊 | k | c | u | **posted**（FB）| — |\n\n"
         + "## Vero（NSFW 鎖好友）\n" + hdr
         + "| 2026-07-21 | Vero | NSFW | k | 超私密NSFW文案 | u | **posted** | — |\n")
r, st = c.read_ig_status({"file": wp(body1), "section": "## 公開（FB / IG）"}, ctx)
assert st == "OK" and r["status"] == "NOT_POSTED", r
assert r["today_type"] == "形象（測試 solo）" and "私密" not in (r["today_type"] or "") and "NSFW" not in (r["today_type"] or ""), r
# posted today
body2 = "## 公開（FB / IG）\n" + hdr + "| 2026-07-21 | IG | 形象 | k | c | https://insta/p/x/ | **posted**（user）| — |\n"
assert c.read_ig_status({"file": wp(body2), "section": "## 公開（FB / IG）"}, ctx)[0]["status"] == "POSTED"
# no today row
body3 = "## 公開（FB / IG）\n" + hdr + "| 2026-07-19 | IG | 形象 | k | c | u | **posted** | — |\n"
r3 = c.read_ig_status({"file": wp(body3), "section": "## 公開（FB / IG）"}, ctx)[0]
assert r3["status"] == "NOT_POSTED" and r3["today_type"] is None, r3
# missing section -> UNKNOWN/ERROR
r4, st4 = c.read_ig_status({"file": wp("# 無公開段\n"), "section": "## 公開（FB / IG）"}, ctx)
assert r4["status"] == "UNKNOWN" and st4 == "ERROR"
# file missing -> UNKNOWN
assert c.read_ig_status({"file": "/nonexistent/posts.md", "section": "## 公開（FB / IG）"}, ctx)[0]["status"] == "UNKNOWN"
# 'unposted' 不得被當 posted；FB 同日 posted 不得算 IG
body6 = ("## 公開（FB / IG）\n" + hdr
         + "| 2026-07-21 | IG | 形象 | k | c | u | unposted | — |\n"
         + "| 2026-07-21 | FB | 形象 | k | c | u | **posted** | — |\n")
assert c.read_ig_status({"file": wp(body6), "section": "## 公開（FB / IG）"}, ctx)[0]["status"] == "NOT_POSTED"
print("  ✅ K9 IG：section 框界(Vero 不外洩)/平台/日期錨/posted token/unknown")

# K10 budget 封頂 + priority 序
d = tempfile.mkdtemp(); open(os.path.join(d, '20260721.md'), 'w').write("A" * 5000)
d2 = tempfile.mkdtemp(); open(os.path.join(d2, 'A.md'), 'w').write("B" * 5000)
cfg = {"schema_version": 1, "total_budget_bytes": 1500, "sources": [
    {"id": "hi", "reader": "wiki_entries_latest", "dir": d, "n": 1, "byte_cap": 5000, "priority": 10},
    {"id": "lo", "reader": "wiki_people_recent", "dir": d2, "n": 1, "byte_cap": 5000, "priority": 1}]}
text, ig, health, blind = c.gather(cfg, dt)
assert len(text.encode('utf-8')) <= 1550 and "生活日記" in text and not blind, (len(text.encode('utf-8')), blind)
print("  ✅ K10 budget 封頂 + priority 序")

# K11 blind：全 error→True；含合法空→False
cfg = {"schema_version": 1, "total_budget_bytes": 1000, "sources": [{"id": "broken", "reader": "wiki_people_recent", "dir": "/nonexistent/xyz", "n": 2}]}
_, _, h, blind = c.gather(cfg, dt)
assert blind is True and h["broken"] == "ERROR", (h, blind)
d3 = tempfile.mkdtemp()
cfg2 = {"schema_version": 1, "total_budget_bytes": 1000, "sources": [
    {"id": "broken", "reader": "wiki_people_recent", "dir": "/nonexistent", "n": 2},
    {"id": "empty", "reader": "wiki_entries_latest", "dir": d3, "n": 2}]}
assert c.gather(cfg2, dt)[3] is False
print("  ✅ K11 blind：全 error→True；含合法空→False")
PY

echo "===== poke_tick 整合（K12–K17）====="

echo "== K12 eval-gap 新鮮→不叫 Opus =="
POKE_STATE_DIR="$T/s12" python3 - <<'PY' || FAIL=1
import os, sys; sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
p.STATE_DIR.mkdir(parents=True, exist_ok=True)
p.write_last_eval(p.now_tw())
called = {"n": 0}
p.run_claude = lambda pr: (called.__setitem__("n", called["n"] + 1), "POKE: x")[1]
p.in_quiet_hours = lambda d: False
p.notify = lambda e, t: True
p._main()
assert called["n"] == 0, "eval-gap 沒擋住 Opus"
print("  ✅ K12 eval-gap 新鮮→不叫 Opus")
PY

echo "== K13 send_dt 進 quiet → drop 不送 =="
POKE_STATE_DIR="$T/s13" python3 - <<'PY' || FAIL=1
import os, sys; sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
seq = [base, base.replace(hour=4)]                  # start 14:00 非 quiet；send 04:00 quiet
p.now_tw = lambda: (seq.pop(0) if seq else base.replace(hour=4))
p.run_claude = lambda pr: "POKE: 測試"
sent = []; p.notify = lambda e, t: (sent.append(t), True)[1]
p.latest_transcript = lambda: None
p._main()
assert sent == [], ("send_dt 落 quiet 卻送了", sent)
print("  ✅ K13 gate 回來後 send_dt 進 quiet→drop 不送")
PY

echo "== K14 IG 未發+有排程 → 附加提醒 + 計數 =="
POKE_STATE_DIR="$T/s14" python3 - <<'PY' || FAIL=1
import os, sys; sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.now_tw = lambda: base
p.in_quiet_hours = lambda d: False
p.latest_transcript = lambda: None
p.run_claude = lambda pr: "POKE: 在幹嘛"
sent = []; p.notify = lambda e, t: (sent.append(t), True)[1]
p.POKE_CORPUS_CONFIG = 'dummy'
p.poke_corpus.load_config = lambda path: {"schema_version": 1, "total_budget_bytes": 1000, "sources": [{"id": "ig", "reader": "ig_status", "file": "/x", "max_remind_per_day": 2}]}
p.poke_corpus.collect = lambda cfg, dt: p.poke_corpus.make_corpus("脈絡", ig={"status": "NOT_POSTED", "today_type": "形象（糸島 solo）"}, health={}, blind=False)
p._main()
assert len(sent) == 1 and "IG 今天那篇" in sent[0] and "糸島" in sent[0], sent
assert p.read_ig_remind(base) == 1
print("  ✅ K14 IG 未發+有排程→附加提醒 + 計數")
PY

echo "== K15 IG 達每日上限 → 不再附加 =="
POKE_STATE_DIR="$T/s15" python3 - <<'PY' || FAIL=1
import os, sys; sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=15, minute=0, second=0, microsecond=0)
p.now_tw = lambda: base
p.in_quiet_hours = lambda d: False
p.latest_transcript = lambda: None
p.run_claude = lambda pr: "POKE: 在幹嘛"
sent = []; p.notify = lambda e, t: (sent.append(t), True)[1]
p.STATE_DIR.mkdir(parents=True, exist_ok=True); p.write_ig_remind(base, 2)
p.POKE_CORPUS_CONFIG = 'dummy'
p.poke_corpus.load_config = lambda path: {"schema_version": 1, "total_budget_bytes": 1000, "sources": [{"id": "ig", "reader": "ig_status", "file": "/x", "max_remind_per_day": 2}]}
p.poke_corpus.collect = lambda cfg, dt: p.poke_corpus.make_corpus("脈絡", ig={"status": "NOT_POSTED", "today_type": "形象"}, health={}, blind=False)
p._main()
assert len(sent) == 1 and "IG 今天那篇" not in sent[0] and p.read_ig_remind(base) == 2, (sent, p.read_ig_remind(base))
print("  ✅ K15 IG 達每日上限→不再附加")
PY

echo "== K16 IG 已發 → 不提醒 =="
POKE_STATE_DIR="$T/s16" python3 - <<'PY' || FAIL=1
import os, sys; sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.now_tw = lambda: base
p.in_quiet_hours = lambda d: False
p.latest_transcript = lambda: None
p.run_claude = lambda pr: "POKE: 在幹嘛"
sent = []; p.notify = lambda e, t: (sent.append(t), True)[1]
p.POKE_CORPUS_CONFIG = 'dummy'
p.poke_corpus.load_config = lambda path: {"schema_version": 1, "total_budget_bytes": 1000, "sources": [{"id": "ig", "reader": "ig_status", "file": "/x", "max_remind_per_day": 2}]}
p.poke_corpus.collect = lambda cfg, dt: p.poke_corpus.make_corpus("脈絡", ig={"status": "POSTED", "today_type": None}, health={}, blind=False)
p._main()
assert len(sent) == 1 and "IG 今天那篇" not in sent[0] and p.read_ig_remind(base) == 0, sent
print("  ✅ K16 IG 已發→不提醒")
PY

echo "== K17 無 corpus config → session-only 仍運作（回退相容）=="
POKE_STATE_DIR="$T/s17" python3 - <<'PY' || FAIL=1
import os, sys; sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.now_tw = lambda: base
p.in_quiet_hours = lambda d: False
p.latest_transcript = lambda: None
p.POKE_CORPUS_CONFIG = ''                # 停用蒐料
p.run_claude = lambda pr: "POKE: 在幹嘛"
sent = []; p.notify = lambda e, t: (sent.append(t), True)[1]
p._main()
assert sent == ["在幹嘛"], sent   # 純 session、無 IG 附加
print("  ✅ K17 無 corpus→session-only 仍運作")
PY

echo "===== Round 1 修復回歸（K18–K26）====="

echo "== K18 journal 大檔讀真尾巴 + dir 缺=ERROR =="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
d = tempfile.mkdtemp()
open(os.path.join(d, '20260721.md'), 'w', encoding='utf-8').write(
    'EOD head\n第二行\n' + ('中段填充內容行。\n' * 3000) + 'MARKER_END 檔尾最新進度')
ctx = {"today8": "20260721", "tomorrow8": "20260722"}
b, st = c._r_journal({"dir": d, "days": ["today"], "head_lines": 2, "tail_bytes": 3072}, ctx)
text = b[0][1]
assert st == "OK" and "MARKER_END" in text and "EOD head" in text, (st, text[:100], text[-100:])
b2, s2 = c._r_journal({"dir": "/nonexistent/journal_xyz", "days": ["today"]}, ctx)
assert s2 == "ERROR" and b2 == [], (s2, b2)     # dir typo ≠「今天沒寫」→ 要進告警
print("  ✅ K18 大檔真尾巴（head+真 EOF）+ dir 缺=ERROR")
PY

echo "== K19 load_config 加強驗證 =="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, json, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
d = tempfile.mkdtemp(); n = [0]
def w(o):
    n[0] += 1; p = os.path.join(d, f'c{n[0]}.json'); open(p, 'w').write(json.dumps(o)); return p
base = {"schema_version": 1, "total_budget_bytes": 2048}
ok = w({**base, "sources": [{"id": "a", "reader": "wiki_people_recent", "dir": "/abs/x", "n": 2, "priority": 5}]})
assert c.load_config(ok)
assert c.load_config(w({**base, "sources": [{"id": "a", "reader": "wiki_people_recent"}]})) is None                      # 缺 dir
assert c.load_config(w({**base, "sources": [{"id": "a", "reader": "wiki_people_recent", "dir": "rel/path"}]})) is None   # 相對路徑
assert c.load_config(w({**base, "sources": [{"id": "a", "reader": "wiki_people_recent", "dir": "/x", "priority": "high"}]})) is None
assert c.load_config(w({**base, "sources": [{"id": "a", "reader": "wiki_people_recent", "dir": "/x", "n": True}]})) is None
assert c.load_config(w({"schema_version": True, "sources": [{"id": "a", "reader": "ig_status", "file": "/x"}]})) is None
assert c.load_config(w({**base, "total_budget_bytes": -5, "sources": [{"id": "a", "reader": "ig_status", "file": "/x"}]})) is None
assert c.load_config(w({**base, "sources": [{"id": "a", "reader": "ig_status", "file": "/x"},
                                            {"id": "b", "reader": "ig_status", "file": "/y"}]})) is None                 # 雙 ig
assert c.load_config(w({**base, "sources": [{"id": "a", "reader": "ig_status", "file": "rel.md"}]})) is None
assert c.load_config(w({**base, "sources": [{"id": "a", "reader": "local_journal_daily", "dir": "/x", "days": "today"}]})) is None
print("  ✅ K19 load_config：缺dir/相對路徑/型別/bool/雙ig/days 全拒、合法過")
PY

echo "== K20 budget 保留額度：大源不餓死小源（CJK bytes）=="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
from datetime import datetime, timezone, timedelta
dt = datetime(2026, 7, 21, 14, 0, tzinfo=timezone(timedelta(hours=8)))
dj = tempfile.mkdtemp(); open(os.path.join(dj, '20260721.md'), 'w').write('熊' * 30000)   # CJK 大源
dg = tempfile.mkdtemp(); open(os.path.join(dg, 'A.md'), 'w').write('待補 話題內容行\n' * 200)
de = tempfile.mkdtemp(); open(os.path.join(de, '20260721.md'), 'w').write('LIFE_DIARY_EVENT')
dp = tempfile.mkdtemp(); open(os.path.join(dp, 'P.md'), 'w').write('PEOPLE_EVENT')
dq = tempfile.mkdtemp(); open(os.path.join(dq, '20260721.md'), 'w').write('PERSONA_EVENT')
cfg = {"schema_version": 1, "total_budget_bytes": 20480, "sources": [
    {"id": "work",    "reader": "local_journal_daily",       "dir": dj, "days": ["today"], "head_lines": 3, "tail_bytes": 3072, "priority": 10},
    {"id": "gossip",  "reader": "notes_open_slots",          "dir": dg, "patterns": ["待補"], "n": 1, "byte_cap": 3072, "priority": 7},
    {"id": "diary",   "reader": "wiki_entries_latest",       "dir": de, "n": 1, "byte_cap": 3072, "priority": 6},
    {"id": "people",  "reader": "wiki_people_recent",        "dir": dp, "n": 1, "byte_cap": 3072, "priority": 5},
    {"id": "persona", "reader": "persona_journal_summaries", "dir": dq, "n": 5, "byte_cap": 1024, "priority": 4}]}
t, _, h, blind = c.gather(cfg, dt)
missing = [k for k in ('LIFE_DIARY_EVENT', 'PEOPLE_EVENT', 'PERSONA_EVENT') if k not in t]
assert not missing and len(t.encode('utf-8')) <= 20500 and not blind, (missing, len(t.encode()), h)
print("  ✅ K20 保留額度：全部 OK 源都有份、封頂 bytes 精確")
PY

echo "== K21 corpus config 壞 → 一天一則 🟡、poke 照發 =="
POKE_STATE_DIR="$T/s21" python3 - <<'PY' || FAIL=1
import os, sys
from pathlib import Path
sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.now_tw = lambda: base
p.in_quiet_hours = lambda d: False
p.latest_transcript = lambda: None
p.BLIND_ALERT_FILE = Path(os.environ['T']) / 's21_blind'   # dedup 檔進沙盒（不碰真 home）
p.run_claude = lambda pr: "POKE: 主訊息"
alerts, sent = [], []
p.notify = lambda e, t: ((alerts if e == "🟡" else sent).append(t), True)[1]
p.POKE_CORPUS_CONFIG = '/nonexistent/broken_config.json'   # 啟用了但載不了
p._main()
assert len(alerts) == 1 and "config" in alerts[0], alerts
assert sent == ["主訊息"], sent                             # poke 本體不受影響
alerts2 = list(alerts); p._main()                           # 同日第二次 → dedup 不再吵
assert alerts == alerts2 or len(alerts) == 1, alerts
print("  ✅ K21 config 壞→🟡 一天一則、poke 照發")
PY

echo "== K22 單源 ERROR → 🟡 告警列出壞源 =="
POKE_STATE_DIR="$T/s22" python3 - <<'PY' || FAIL=1
import os, sys
from pathlib import Path
sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.now_tw = lambda: base
p.in_quiet_hours = lambda d: False
p.latest_transcript = lambda: None
p.BLIND_ALERT_FILE = Path(os.environ['T']) / 's22_blind'
p.run_claude = lambda pr: "POKE: 主訊息"
alerts, sent = [], []
p.notify = lambda e, t: ((alerts if e == "🟡" else sent).append(t), True)[1]
p.POKE_CORPUS_CONFIG = 'dummy'
p.poke_corpus.load_config = lambda path: {"schema_version": 1, "total_budget_bytes": 1000,
                                          "sources": [{"id": "ig", "reader": "ig_status", "file": "/x"}]}
p.poke_corpus.collect = lambda cfg, dt: p.poke_corpus.make_corpus("", ig={"status": "UNKNOWN", "today_type": None}, health={"ig": "ERROR", "ok_src": "OK"}, blind=False)
p._main()
assert len(alerts) == 1 and "ig" in alerts[0] and "ok_src" not in alerts[0], alerts
assert sent == ["主訊息"], sent
print("  ✅ K22 單源 ERROR→🟡 列壞源、其餘照常")
PY

echo "== K23 IG escaped pipe + posted 變體 =="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
ctx = {"today_iso": "2026-07-21"}
d = tempfile.mkdtemp(); n = [0]
def wp(body):
    n[0] += 1; p = os.path.join(d, f'p{n[0]}.md'); open(p, 'w', encoding='utf-8').write(body); return p
hdr = "| 日期 | 平台 | 類型 | k | 文案 | URL | 狀態 | 反應 |\n|---|---|---|---|---|---|---|---|\n"
sec = "## 公開（FB / IG）\n"
# caption 含 \|：欄不位移、posted 仍認得
b1 = sec + hdr + "| 2026-07-21 | IG | 形象 | k | 左邊 \\| 右邊 | u | **posted**（user）| — |\n"
assert c.read_ig_status({"file": wp(b1), "section": "## 公開（FB / IG）"}, ctx)[0]["status"] == "POSTED"
# posted ✅ / ✅ posted 容忍
b2 = sec + hdr + "| 2026-07-21 | IG | 形象 | k | c | u | posted ✅ | — |\n"
assert c.read_ig_status({"file": wp(b2), "section": "## 公開（FB / IG）"}, ctx)[0]["status"] == "POSTED"
b3 = sec + hdr + "| 2026-07-21 | IG | 形象 | k | c | u | ✅ posted | — |\n"
assert c.read_ig_status({"file": wp(b3), "section": "## 公開（FB / IG）"}, ctx)[0]["status"] == "POSTED"
# not posted / unposted 不得吃成 POSTED
b4 = sec + hdr + "| 2026-07-21 | IG | 形象 | k | c | u | not posted | — |\n"
assert c.read_ig_status({"file": wp(b4), "section": "## 公開（FB / IG）"}, ctx)[0]["status"] == "NOT_POSTED"
b5 = sec + hdr + "| 2026-07-21 | IG | 形象 | k | c | u | unposted | — |\n"
assert c.read_ig_status({"file": wp(b5), "section": "## 公開（FB / IG）"}, ctx)[0]["status"] == "NOT_POSTED"
print("  ✅ K23 escaped pipe 不位移；posted 變體容忍；not posted/unposted 不誤吃")
PY

echo "== K24 people frontmatter updated 優先於 mtime =="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
d = tempfile.mkdtemp()
a = os.path.join(d, 'A_semantic_new.md')
open(a, 'w', encoding='utf-8').write('---\nupdated: 2026-07-21\n---\nA 內容\n')
os.utime(a, (1000, 1000))                          # mtime 很舊、frontmatter 很新
b = os.path.join(d, 'B_touch_new.md')
open(b, 'w', encoding='utf-8').write('---\nupdated: 2020-01-01\n---\nB 內容\n')
os.utime(b, (2000000000, 2000000000))  # leakscan:allow 這是 unix 時間戳（2033 年），不是任何 id              # mtime 很新、frontmatter 很舊
blocks, st = c._r_wiki_people({"dir": d, "n": 1, "byte_cap": 2000}, {})
assert st == "OK" and "A_semantic_new" in blocks[0][0], blocks
print("  ✅ K24 frontmatter updated 優先（git/rsync 弄亂 mtime 不影響）")
PY

echo "== K25 c6：notify 失敗 → IG 提醒 quota 不被消耗（count-on-delivery）=="
POKE_STATE_DIR="$T/s25" python3 - <<'PY' || FAIL=1
import os, sys
sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.now_tw = lambda: base
p.in_quiet_hours = lambda d: False
p.latest_transcript = lambda: None
p.run_claude = lambda pr: "POKE: 主訊息"
attempted = []
p.notify = lambda e, t: (attempted.append(t), False)[1]   # 送不出去（notify 失敗）
p.POKE_CORPUS_CONFIG = 'dummy'
p.poke_corpus.load_config = lambda path: {"schema_version": 1, "total_budget_bytes": 1000,
                                          "sources": [{"id": "ig", "reader": "ig_status", "file": "/x", "max_remind_per_day": 2}]}
p.poke_corpus.collect = lambda cfg, dt: p.poke_corpus.make_corpus("脈絡", ig={"status": "NOT_POSTED", "today_type": "形象"}, health={}, blind=False)
p._main()
# 提醒有被組進去嘗試（附加只看 read<max）、但 notify 失敗 → quota 不計、留給下次成功送達（c6）
assert any("IG 今天那篇" in t for t in attempted), attempted
assert p.read_ig_remind(base) == 0, ("notify 失敗卻吃掉了 quota", p.read_ig_remind(base))
print("  ✅ K25 c6：notify 失敗→quota 不消耗（count 只在確認送達後）")
PY

echo "== K26 昨天已敲進 gate 去重脈絡 =="
POKE_STATE_DIR="$T/s26" python3 - <<'PY' || FAIL=1
import os, sys
from datetime import timedelta
sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.now_tw = lambda: base
p.in_quiet_hours = lambda d: False
p.latest_transcript = lambda: None
p.STATE_DIR.mkdir(parents=True, exist_ok=True)
p.append_poke(base - timedelta(days=1), "昨天那則話題測試")
captured = []
p.run_claude = lambda pr: (captured.append(pr), "<<NO_POKE>>")[1]
p.notify = lambda e, t: True
p._main()
# 2026-07-29：去重改成 36h 滾動視窗，昨天那則直接落在視窗內（不再靠「昨天敲過的」那段標題），
# 而且帶相對時間（決策模型原本分不出 10 分鐘前與 35 小時前）。原意不變：跨日的已敲內容要進脈絡。
assert captured and "昨天那則話題測試" in captured[0], captured[0][:200] if captured else captured
assert "24 小時前" in captured[0], captured[0][:400]
print("  ✅ K26 昨天已敲進 prompt（36h 滾動視窗、帶相對時間）")
PY

echo "===== Round 2 修復回歸（K27–K38）====="

echo "== K27 c1：壞 UTF-8 log/state 容錯讀、不炸 tick =="
POKE_STATE_DIR="$T/s27" python3 - <<'PY' || FAIL=1
import os, sys
sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
p.LOG_DIR.mkdir(parents=True, exist_ok=True)
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
lp = p.log_path(base)
open(lp, 'wb').write(b'# persona poke log\ncount: 1\n---\n\xff\xfe\x80 bad\n'
                     + base.isoformat(timespec='seconds').encode() + b'\t\xff valid-ish msg\n')
assert isinstance(p._read(lp), str)                 # 不拋 UnicodeDecodeError（否則每 tick 在 floor_watchdog 就爆）
n, last, msgs = p.read_today(base)                   # 容錯：壞行跳過、合法行留、不炸
assert last is not None, (n, last)
p._write(p.LAST_SEND_FILE, "seed")
open(p.LAST_SEND_FILE, 'wb').write(b'\xff\xfe not-a-ts')
assert p.read_last_send() is None                    # 壞 ts → None（非拋例外）
print("  ✅ K27 c1：壞 UTF-8 log/state 容錯讀、不炸 tick")
PY

echo "== K28 c2：load_config 收緊 budget 上限（防 argv 爆→熔斷）=="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, json, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
d = tempfile.mkdtemp(); n = [0]
def w(o):
    n[0] += 1; pth = os.path.join(d, f'c{n[0]}.json'); open(pth, 'w').write(json.dumps(o)); return pth
base = {"schema_version": 1, "sources": [{"id": "a", "reader": "ig_status", "file": "/x"}]}
assert c.load_config(w({**base, "total_budget_bytes": 131072}))        # 邊界內 OK
assert c.load_config(w({**base, "total_budget_bytes": 131073})) is None # 超界拒
assert c.load_config(w({**base, "total_budget_bytes": 1048576})) is None # codex 復現值（撞 ARG_MAX）拒
print("  ✅ K28 c2：total_budget_bytes 上限收緊到 131072")
PY

echo "== K29 c3：log append 失敗 → 出信號、poke 仍送出 =="
POKE_STATE_DIR="$T/s29" python3 - <<'PY' || FAIL=1
import os, sys
sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.now_tw = lambda: base
p.in_quiet_hours = lambda d: False
p.latest_transcript = lambda: None
p.run_claude = lambda pr: "POKE: 主訊息"
sent = []; p.notify = lambda e, t: (sent.append(t), True)[1]
p.append_poke = lambda dt, msg: False                # 當日 log 寫失敗
fails = []; _orig = p.log_failure
p.log_failure = lambda dt, t: (fails.append(t), _orig(dt, t))[1]
p._main()
assert sent == ["主訊息"], sent                       # poke 仍送出（min-gap 靠 last_send、非 log）
assert any("LOG-APPEND-FAIL" in t for t in fails), fails
print("  ✅ K29 c3：log append 失敗→信號 + poke 照送")
PY

echo "== K30 c4/a1/a8/b6：load_config days 值驗 =="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, json, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
d = tempfile.mkdtemp(); n = [0]
def w(o):
    n[0] += 1; pth = os.path.join(d, f'c{n[0]}.json'); open(pth, 'w').write(json.dumps(o)); return pth
base = {"schema_version": 1, "total_budget_bytes": 2048}
mk = lambda days: {**base, "sources": [{"id": "a", "reader": "local_journal_daily", "dir": "/x", "days": days}]}
assert c.load_config(w(mk(["today", "tomorrow"])))
assert c.load_config(w(mk(["today"])))
assert c.load_config(w(mk(["toady"]))) is None        # typo
assert c.load_config(w(mk([]))) is None               # 空 list
assert c.load_config(w(mk(["today", "today"]))) is None  # 重複
assert c.load_config(w(mk(["yesterday"]))) is None    # 非 {today,tomorrow}
print("  ✅ K30 days：typo/空/重複/未知值 全拒、today+tomorrow 過")
PY

echo "== K31 c5/a2：同日多筆 IG 聚合（一筆已發不短路）=="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
ctx = {"today_iso": "2026-07-21"}
d = tempfile.mkdtemp(); n = [0]
def wp(body):
    n[0] += 1; pth = os.path.join(d, f'p{n[0]}.md'); open(pth, 'w', encoding='utf-8').write(body); return pth
hdr = "| 日期 | 平台 | 類型 | k | 文案 | URL | 狀態 | 反應 |\n|---|---|---|---|---|---|---|---|\n"
sec = "## 公開（FB / IG）\n"
# posted 列在前、scheduled 列在後 → 仍 NOT_POSTED + 未發列類型（不因先遇 posted 短路，c5/a2）
b1 = sec + hdr + "| 2026-07-21 | IG | Feed形象 | k | c | u | **posted** | — |\n| 2026-07-21 | IG | Story限動 | k | c | u | scheduled | — |\n"
r = c.read_ig_status({"file": wp(b1), "section": "## 公開（FB / IG）"}, ctx)[0]
assert r["status"] == "NOT_POSTED" and r["today_type"] == "Story限動", r
# 兩筆皆已發 → POSTED
b2 = sec + hdr + "| 2026-07-21 | IG | Feed | k | c | u | **posted** | — |\n| 2026-07-21 | IG | Story | k | c | u | posted | — |\n"
assert c.read_ig_status({"file": wp(b2), "section": "## 公開（FB / IG）"}, ctx)[0]["status"] == "POSTED"
print("  ✅ K31 c5/a2：多筆 IG 聚合，未發不被已發短路")
PY

echo "== K32 c7/a3：蒐料告警 (日期,tag) 去重、允許升級 =="
POKE_STATE_DIR="$T/s32" python3 - <<'PY' || FAIL=1
import os, sys
from pathlib import Path
sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.BLIND_ALERT_FILE = Path(os.environ['T']) / 's32_dedup'
alerts = []; p.notify = lambda e, t: (alerts.append((e, t)), True)[1]
p.corpus_alert_once(base, "配置壞", "config")
p.corpus_alert_once(base, "配置壞2", "config")   # 同 tag 同日 → dedup
p.corpus_alert_once(base, "全盲", "blind")        # 不同 tag → 升級再報
p.corpus_alert_once(base, "斷鏈", "session")      # 再升級
assert len([a for a in alerts if a[0] == "🟡"]) == 3, alerts   # config+blind+session（config 第二次被去重）
print("  ✅ K32 c7/a3：tag 去重允許升級、同 tag 不重複")
PY

echo "== K33 c8/a5：journal 單快照 head+tail、不重疊 =="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
d = tempfile.mkdtemp()
big = os.path.join(d, 'big.md'); open(big, 'w', encoding='utf-8').write('HEAD_START xxxx\n' + ('填充行。\n' * 3000) + 'TAIL_END zzzz')
head, tail, size = c._safe_read_window(d, big, 64, 128)
assert b'HEAD_START' in head and b'TAIL_END' in tail and size > 128
assert b'TAIL_END' not in head and b'HEAD_START' not in tail    # a5：head/tail 不重疊
small = os.path.join(d, 'small.md'); open(small, 'w', encoding='utf-8').write('WHOLE_SMALL')
h2, t2, s2 = c._safe_read_window(d, small, 64, 128)
assert h2 == b'' and b'WHOLE_SMALL' in t2                        # 小檔 head 空、tail 含全文
outside = tempfile.mkdtemp(); sec = os.path.join(outside, 's'); open(sec, 'w').write('SECRET')
os.symlink(sec, os.path.join(d, 'ln.md'))
assert c._safe_read_window(d, os.path.join(d, 'ln.md'), 64, 128) is None   # symlink 仍擋
print("  ✅ K33 c8/a5：單 fd 同快照 head+tail、不重疊、symlink 擋")
PY

echo "== K34 c9/a7：gather 最終輸出含 join 分隔符硬封頂 =="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
from datetime import datetime, timezone, timedelta
dt = datetime(2026, 7, 21, 14, 0, tzinfo=timezone(timedelta(hours=8)))
d1 = tempfile.mkdtemp(); open(os.path.join(d1, '20260721.md'), 'w').write('A' * 2000)
d2 = tempfile.mkdtemp(); open(os.path.join(d2, 'X.md'), 'w').write('B' * 2000)
d3 = tempfile.mkdtemp(); open(os.path.join(d3, '20260721.md'), 'w').write('C' * 2000)
cfg = {"schema_version": 1, "total_budget_bytes": 300, "sources": [
    {"id": "a", "reader": "wiki_entries_latest", "dir": d1, "n": 1, "byte_cap": 2000, "priority": 3},
    {"id": "b", "reader": "wiki_people_recent", "dir": d2, "n": 1, "byte_cap": 2000, "priority": 2},
    {"id": "c", "reader": "persona_journal_summaries", "dir": d3, "n": 1, "byte_cap": 2000, "priority": 1}]}
t, _, _, _ = c.gather(cfg, dt)
assert len(t.encode('utf-8')) <= 300, len(t.encode('utf-8'))    # 含跨源 \n 也不超
print("  ✅ K34 c9/a7：context_text ≤ total_budget_bytes（含分隔符）")
PY

echo "== K35 c10：小 byte_cap 不被 floor 突破、小 total 不餓死後段 =="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
from datetime import datetime, timezone, timedelta
dt = datetime(2026, 7, 21, 14, 0, tzinfo=timezone(timedelta(hours=8)))
d = tempfile.mkdtemp(); open(os.path.join(d, '20260721.md'), 'w').write('D' * 5000)
b, st = c._r_wiki_entries({"dir": d, "n": 1, "byte_cap": 100}, {})
assert st == "OK" and len(b[0][1].encode('utf-8')) <= 100, len(b[0][1].encode('utf-8'))   # 不再 max(512) 突破 cap
d2 = tempfile.mkdtemp(); open(os.path.join(d2, '20260721.md'), 'w').write('E' * 3000)
d3 = tempfile.mkdtemp(); open(os.path.join(d3, '20260721.md'), 'w').write('F' * 3000)
cfg = {"schema_version": 1, "total_budget_bytes": 600, "sources": [
    {"id": "x", "reader": "wiki_entries_latest", "dir": d2, "n": 1, "byte_cap": 3000, "priority": 2},
    {"id": "y", "reader": "persona_journal_summaries", "dir": d3, "n": 1, "byte_cap": 3000, "priority": 1}]}
t, _, h, _ = c.gather(cfg, dt)
assert "生活日記" in t and "人格 journal" in t, (t[:120], h)   # reserve=300 各半、不被 1024 floor 吃光
print("  ✅ K35 c10：cap 不被 floor 突破、小 total 公平分配")
PY

echo "== K36 c11：_people_key 只認 frontmatter updated（正文 updated: 不算）=="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
d = tempfile.mkdtemp()
a = os.path.join(d, 'A_body_fake.md'); open(a, 'w', encoding='utf-8').write('人物頁\nupdated: 2099-01-01 引用某人\n')
os.utime(a, (1000, 1000))
b = os.path.join(d, 'B_real_fm.md'); open(b, 'w', encoding='utf-8').write('---\nupdated: 2026-07-21\n---\nB 內容\n')
os.utime(b, (2000, 2000))
blocks, st = c._r_wiki_people({"dir": d, "n": 1, "byte_cap": 2000}, {})
assert st == "OK" and "B_real_fm" in blocks[0][0], blocks   # B(真 frontmatter) 勝、非 A(正文假 updated:2099)
print("  ✅ K36 c11：正文 updated: 不誤判、frontmatter 才算")
PY

echo "== K37 R3-R1：欄名定位（插欄後 posted 仍讀對）+ 有 header 短表可解 + 無 header→ERROR =="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
ctx = {"today_iso": "2026-07-21"}
d = tempfile.mkdtemp(); n = [0]
def wp(body):
    n[0] += 1; p = os.path.join(d, f'p{n[0]}.md'); open(p, 'w', encoding='utf-8').write(body); return p
sec = "## 公開（FB / IG）\n"
# 在「狀態」前插入「排程時間」欄 → 固定 index(6=URL) 會誤判 NOT_POSTED；欄名定位讀對 → POSTED
hdr9 = "| 日期 | 平台 | 類型 | 排程時間 | k | 文案 | URL | 狀態 | 反應 |\n|---|---|---|---|---|---|---|---|---|\n"
b1 = sec + hdr9 + "| 2026-07-21 | IG | 形象 | 09:00 | k | c | u | **posted** | — |\n"
assert c.read_ig_status({"file": wp(b1), "section": sec.strip()}, ctx)[0]["status"] == "POSTED", "插欄後應由欄名讀對狀態"
# 有 header 的 4 欄短表 → 正確解析（非誤判 drift）
b4 = sec + "| 日期 | 平台 | 類型 | 狀態 |\n|---|---|---|---|\n| 2026-07-21 | IG | 形象 | scheduled |\n"
r4, s4 = c.read_ig_status({"file": wp(b4), "section": sec.strip()}, ctx)
assert s4 == "OK" and r4["status"] == "NOT_POSTED", (s4, r4)
# 有 table 列卻無可辨識 header → ERROR（別用固定 index 亂讀）
bnh = sec + "| 2026-07-21 | IG | 形象 | k | c | u | scheduled | x |\n"
assert c.read_ig_status({"file": wp(bnh), "section": sec.strip()}, ctx)[1] == "ERROR"
print("  ✅ K37 R3-R1：欄名定位抗插欄、短表可解、無 header→ERROR")
PY

echo "== K38 b4：pin 斷鏈 → session 🟡（PIN_ME 佔位符不吵）=="
POKE_STATE_DIR="$T/s38" python3 - <<'PY' || FAIL=1
import os, sys
from pathlib import Path
sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.now_tw = lambda: base
p.in_quiet_hours = lambda d: False
p.latest_transcript = lambda: None
p.run_claude = lambda pr: "<<NO_POKE>>"
alerts, sent = [], []
p.notify = lambda e, t: ((alerts if e == "🟡" else sent).append(t), True)[1]
# A：pin 設真實路徑但讀不到對話 → session 🟡
p.BLIND_ALERT_FILE = Path(os.environ['T']) / 's38a'
p.PERSONA_PROJECT_DIR = Path(os.environ['T']) / 'broken_pin'
p._main()
assert any("pin 斷鏈" in t for t in alerts), alerts
# B：pin 仍是 PIN_ME 佔位符（未配置/測試）→ 不吵
p.LAST_EVAL_FILE.unlink()                          # 清 eval-gap 讓第二次跑到 tp 檢查
p.BLIND_ALERT_FILE = Path(os.environ['T']) / 's38b'
p.PERSONA_PROJECT_DIR = Path("~/.claude/projects/PIN_ME").expanduser()
before = len(alerts)
p._main()
assert len(alerts) == before, ("PIN_ME 佔位符不該報 session", alerts)
print("  ✅ K38 b4：pin 斷鏈報 session 🟡、PIN_ME 佔位符不吵")
PY

echo "===== Round 3 修復回歸（K39–K43）====="

echo "== K39 a4+R3：真檔滿是歷史列、只壞今天列 → ERROR（不被 saw_valid 永真吞掉）=="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
ctx = {"today_iso": "2026-07-21"}
d = tempfile.mkdtemp()
hdr = "| 日期 | 平台 | 類型 | k | 文案 | URL | 狀態 | 反應 |\n|---|---|---|---|---|---|---|---|\n"
rows = "".join(f"| 2026-06-{i+1:02d} | IG | 形象 | k | c | u | **posted** | — |\n" for i in range(19))
bad = "| 2026-07-21 | IG | 形象 | k | scheduled |\n"        # 今天列欄數壞掉（6 欄）
p = os.path.join(d, 'posts.md'); open(p, 'w', encoding='utf-8').write("## 公開（FB / IG）\n" + hdr + rows + bad)
r, st = c.read_ig_status({"file": p, "section": "## 公開（FB / IG）"}, ctx)
assert st == "ERROR" and r["status"] == "UNKNOWN", (st, r)   # 今天列壞→ERROR、不靜默 NOT_POSTED（滿是歷史列時 a4 原版會漏）
print("  ✅ K39 a4+R3：壞的今天列在有歷史列時仍被抓成 ERROR")
PY

echo "== K40 R3：未發 IG 類型欄空 → today_type 非空（提醒仍會發）=="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
ctx = {"today_iso": "2026-07-21"}
d = tempfile.mkdtemp()
hdr = "| 日期 | 平台 | 類型 | k | 文案 | URL | 狀態 | 反應 |\n|---|---|---|---|---|---|---|---|\n"
p = os.path.join(d, 'posts.md')
open(p, 'w', encoding='utf-8').write("## 公開（FB / IG）\n" + hdr + "| 2026-07-21 | IG |  | k | c | u | scheduled | — |\n")
r = c.read_ig_status({"file": p, "section": "## 公開（FB / IG）"}, ctx)[0]
assert r["status"] == "NOT_POSTED" and r["today_type"], r    # today_type 非空 → poke_tick 附提醒條件成立
print("  ✅ K40 R3：類型欄空的未發 IG 仍給通用類型、提醒會發")
PY

echo "== K41 R3：_people_key 拒不合法日期（2099-13-45）、fallback mtime =="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
d = tempfile.mkdtemp()
a = os.path.join(d, 'A_bad_date.md'); open(a, 'w', encoding='utf-8').write('---\nupdated: 2099-13-45\n---\nA\n'); os.utime(a, (1000, 1000))
b = os.path.join(d, 'B_good.md'); open(b, 'w', encoding='utf-8').write('---\nupdated: 2026-07-21\n---\nB\n'); os.utime(b, (2000, 2000))
blocks, st = c._r_wiki_people({"dir": d, "n": 1, "byte_cap": 2000}, {})
assert st == "OK" and "B_good" in blocks[0][0], blocks     # A 假日期不採→A 用 mtime(1970) < B(2026)→B 勝（未修時 "2099">"2026" A 勝）
print("  ✅ K41 R3：不合法日期不當排序鍵、fallback mtime")
PY

echo "== K42 R3：0-byte today journal → EXPECTED_ABSENT（不塞空 block）=="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
d = tempfile.mkdtemp(); open(os.path.join(d, '20260721.md'), 'w').write('')
b, st = c._r_journal({"dir": d, "days": ["today"], "tail_bytes": 3072}, {"today8": "20260721", "tomorrow8": "20260722"})
assert st == "EXPECTED_ABSENT" and b == [], (st, b)
print("  ✅ K42 R3：空 journal 檔當缺、不塞空 block")
PY

echo "== K43 R3：posts.md 超讀取上限、今天列在視窗外 → ERROR =="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
ctx = {"today_iso": "2026-07-21"}
d = tempfile.mkdtemp()
hdr = "| 日期 | 平台 | 類型 | k | 文案 | URL | 狀態 | 反應 |\n|---|---|---|---|---|---|---|---|\n"
filler = "| 2020-01-01 | IG | 舊 | k | c | u | **posted** | — |\n" * 6000   # 把今天列推到 262144 bytes 之外
p = os.path.join(d, 'posts.md')
open(p, 'w', encoding='utf-8').write("## 公開（FB / IG）\n" + hdr + filler + "| 2026-07-21 | IG | 形象 | k | c | u | scheduled | — |\n")
assert os.path.getsize(p) > c.HARD_FILE_CAP, os.path.getsize(p)
r, st = c.read_ig_status({"file": p, "section": "## 公開（FB / IG）"}, ctx)
assert st == "ERROR" and r["status"] == "UNKNOWN", (st, r)   # 截斷+沒找到今天列→ERROR、不靜默 NOT_POSTED
print("  ✅ K43 R3：超讀取上限的 posts.md 不靜默丟今天列")
PY

echo "===== Round 3 codex 修復回歸（K44–K47）====="

echo "== K44 R3-R5：跨午夜安靜窗(22→06) 正確、退化不整天靜默 =="
python3 - <<'PY' || FAIL=1
import os, sys; sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
def at(h): return p.now_tw().replace(hour=h, minute=0)
p.QUIET_START_H, p.QUIET_END_H = 3, 6                 # 正常 start<end
assert p.in_quiet_hours(at(4)) and not p.in_quiet_hours(at(2)) and not p.in_quiet_hours(at(7))
p.QUIET_START_H, p.QUIET_END_H = 22, 6                # 跨午夜 wrap
assert p.in_quiet_hours(at(23)) and p.in_quiet_hours(at(2)) and p.in_quiet_hours(at(5))
assert not p.in_quiet_hours(at(12)) and not p.in_quiet_hours(at(21)) and not p.in_quiet_hours(at(6))
p.QUIET_START_H, p.QUIET_END_H = 5, 5                 # 退化 start==end → 不設窗（不整天靜默）
assert not p.in_quiet_hours(at(5)) and not p.in_quiet_hours(at(12))
print("  ✅ K44 R3-R5：跨午夜/正常/退化 安靜窗全對")
PY

echo "== K45 R3：未來 last_send 不卡死 min-gap/watchdog =="
POKE_STATE_DIR="$T/s45" python3 - <<'PY' || FAIL=1
import os, sys
from datetime import timedelta
sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.STATE_DIR.mkdir(parents=True, exist_ok=True)
p.write_last_send(base + timedelta(days=3650))        # 殘留未來 ts（時鐘曾跳未來）
assert p.effective_last_send(base) is None            # 被過濾→不當 last_send→min-gap/watchdog 不被永久卡
print("  ✅ K45 R3：未來 last_send 被忽略")
PY

echo "== K46 R3-R2：IG 計數寫失敗 → 出 [IG-COUNT-FAIL] 信號、poke 仍送 =="
POKE_STATE_DIR="$T/s46" python3 - <<'PY' || FAIL=1
import os, sys; sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.now_tw = lambda: base
p.in_quiet_hours = lambda d: False
p.latest_transcript = lambda: None
p.run_claude = lambda pr: "POKE: 主訊息"
sent = []; p.notify = lambda e, t: (sent.append(t), True)[1]
p.write_ig_remind = lambda dt, n: False               # 計數寫失敗
fails = []; _o = p.log_failure
p.log_failure = lambda dt, t: (fails.append(t), _o(dt, t))[1]
p.POKE_CORPUS_CONFIG = 'dummy'
p.poke_corpus.load_config = lambda path: {"schema_version": 1, "total_budget_bytes": 1000, "sources": [{"id": "ig", "reader": "ig_status", "file": "/x", "max_remind_per_day": 2}]}
p.poke_corpus.collect = lambda cfg, dt: p.poke_corpus.make_corpus("脈絡", ig={"status": "NOT_POSTED", "today_type": "形象"}, health={}, blind=False)
p._main()
assert sent and "IG 今天那篇" in sent[0], sent         # 提醒仍附加(count-on-delivery 依 read<max)
assert any("IG-COUNT-FAIL" in t for t in fails), fails
print("  ✅ K46 R3-R2：計數寫失敗→送出+信號")
PY

echo "== K47 R3-R3：state 寫失敗但 lock 可開 → 🔴 setup alert（不靜默空轉）=="
POKE_STATE_DIR="$T/s47" python3 - <<'PY' || FAIL=1
import os, sys
from pathlib import Path
sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.now_tw = lambda: base
p.in_quiet_hours = lambda d: False
p.latest_transcript = lambda: None
p.SETUP_ALERT_FILE = Path(os.environ['T']) / 's47_setup'   # dedup 進沙盒
p.run_claude = lambda pr: "POKE: 主訊息"
reds = []
p.notify = lambda e, t: (reds.append(e), True)[1]
p._write = lambda pth, s: False                        # 所有 state write 失敗（lock 另由 main 開、此走 _main）
p._main()
assert "🔴" in reds, reds                               # write_last_eval 失敗→setup alert（否則靜默空轉）
print("  ✅ K47 R3-R3：state 寫失敗→🔴 setup alert")
PY

echo "===== Round 4 修復回歸（K48–K50）====="

echo "== K48 R4-A4：同段 FB/note 壞列(今天)不汙染 IG 判定 =="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
ctx = {"today_iso": "2026-07-21"}
d = tempfile.mkdtemp(); n = [0]
def wp(body):
    n[0] += 1; p = os.path.join(d, f'p{n[0]}.md'); open(p, 'w', encoding='utf-8').write(body); return p
hdr = "| 日期 | 平台 | 類型 | k | 文案 | URL | 狀態 | 反應 |\n|---|---|---|---|---|---|---|---|\n"
sec = "## 公開（FB / IG）\n"
# IG 已發(合法) + 今天 FB 壞列 → 仍 POSTED（不因 FB 壞列翻 ERROR）
b1 = sec + hdr + "| 2026-07-21 | IG | 形象 | k | c | u | **posted** | — |\n| 2026-07-21 | FB | 壞列 |\n"
r = c.read_ig_status({"file": wp(b1), "section": sec.strip()}, ctx)
assert r[1] == "OK" and r[0]["status"] == "POSTED", r
# IG 未發 + 今天 FB 壞列 → 仍 NOT_POSTED（提醒不被 FB 壞列壓成 ERROR）
b2 = sec + hdr + "| 2026-07-21 | IG | 形象 | k | c | u | scheduled | — |\n| 2026-07-21 | FB | 壞 |\n"
r2 = c.read_ig_status({"file": wp(b2), "section": sec.strip()}, ctx)
assert r2[1] == "OK" and r2[0]["status"] == "NOT_POSTED", r2
# 今天 IG 自己壞列（平台=IG 可讀）→ 仍 ERROR
b3 = sec + hdr + "| 2026-07-21 | IG | 形象 |\n"
assert c.read_ig_status({"file": wp(b3), "section": sec.strip()}, ctx)[1] == "ERROR"
print("  ✅ K48 R4-A4：FB/note 壞列不汙染、IG 自己壞列仍 ERROR")
PY

echo "== K49 R4-A4：未來 last_eval 不擋 eval-gap（補完 R3 未來 ts 過濾）=="
POKE_STATE_DIR="$T/s49" python3 - <<'PY' || FAIL=1
import os, sys
from datetime import timedelta
sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.now_tw = lambda: base
p.in_quiet_hours = lambda d: False
p.latest_transcript = lambda: None
p.STATE_DIR.mkdir(parents=True, exist_ok=True)
p.write_last_eval(base + timedelta(days=3650))       # 殘留未來 last_eval
called = {"n": 0}
p.run_claude = lambda pr: (called.__setitem__("n", called["n"] + 1), "<<NO_POKE>>")[1]
p.notify = lambda e, t: True
p._main()
assert called["n"] == 1, ("未來 last_eval 不該擋住 gate", called)
print("  ✅ K49 R4-A4：未來 last_eval 被當缺、gate 照跑自癒")
PY

echo "== K50 R4：header 精確欄名比對（狀態備註 干擾不取錯欄）+ 非標 header→ERROR =="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
ctx = {"today_iso": "2026-07-21"}
d = tempfile.mkdtemp(); n = [0]
def wp(body):
    n[0] += 1; p = os.path.join(d, f'p{n[0]}.md'); open(p, 'w', encoding='utf-8').write(body); return p
sec = "## 公開（FB / IG）\n"
# 「狀態備註」排在「狀態」前 → 精確比對取真正「狀態」欄、讀對 posted（startswith 會取錯，R4 codex P1）
hdr = "| 日期 | 平台 | 類型 | 狀態備註 | 狀態 |\n|---|---|---|---|---|\n"
b1 = sec + hdr + "| 2026-07-21 | IG | 形象 | ready | **posted** |\n"
assert c.read_ig_status({"file": wp(b1), "section": sec.strip()}, ctx)[0]["status"] == "POSTED"
# 非標 header（只有「狀態(✅)」、無精確「狀態」）→ ci None → ERROR（不靜默誤判、README §驗證 對一眼）
hdr2 = "| 日期 | 平台 | 類型 | 狀態(✅) |\n|---|---|---|---|\n"
b2 = sec + hdr2 + "| 2026-07-21 | IG | 形象 | posted |\n"
assert c.read_ig_status({"file": wp(b2), "section": sec.strip()}, ctx)[1] == "ERROR"
print("  ✅ K50 R4：精確欄名比對不取錯欄、非標 header→ERROR")
PY

echo "===== Round 4 codex 修復回歸（K51–K52）====="

echo "== K51 R4：截斷 straddle→ERROR；公開段完整(Vero 收尾)大檔+無今天→NOT_POSTED 不誤 ERROR =="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
ctx = {"today_iso": "2026-07-21"}
d = tempfile.mkdtemp()
hdr = "| 日期 | 平台 | 類型 | k | 文案 | URL | 狀態 | 反應 |\n|---|---|---|---|---|---|---|---|\n"
# 公開段 >256KB、延伸到讀取視窗盡頭（無下一個 ##）→ 今天 posted 在視窗內、但可能有別列在外 → ERROR（不武斷）
filler = "| 2020-01-01 | IG | 舊 | k | c | u | **posted** | — |\n" * 6000
p1 = os.path.join(d, 'straddle.md')
open(p1, 'w', encoding='utf-8').write("## 公開（FB / IG）\n" + hdr + "| 2026-07-21 | IG | 形象 | k | c | u | **posted** | — |\n" + filler)
assert os.path.getsize(p1) > c.HARD_FILE_CAP
assert c.read_ig_status({"file": p1, "section": "## 公開（FB / IG）"}, ctx)[1] == "ERROR"
# 大檔但公開段完整（## Vero 收尾在視窗內）、今天無 IG → NOT_POSTED（不因 truncated 誤 ERROR，修 R3 過度觸發）
p2 = os.path.join(d, 'complete.md')
open(p2, 'w', encoding='utf-8').write("## 公開（FB / IG）\n" + hdr + "| 2020-01-01 | IG | 舊 | k | c | u | **posted** | — |\n## Vero（NSFW）\n" + ("填充註記行。\n" * 40000))
assert os.path.getsize(p2) > c.HARD_FILE_CAP
r2, st2 = c.read_ig_status({"file": p2, "section": "## 公開（FB / IG）"}, ctx)
assert st2 == "OK" and r2["status"] == "NOT_POSTED", (st2, r2)
print("  ✅ K51 R4：straddle→ERROR；完整段大檔不誤 ERROR")
PY

echo "== K52 R4：未來 circuit_tripped_at 不永久 open（以 now 重定錨、7h 自癒）=="
POKE_STATE_DIR="$T/s52" python3 - <<'PY' || FAIL=1
import os, sys
from datetime import timedelta
sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.STATE_DIR.mkdir(parents=True, exist_ok=True)
p.set_errors(p.CIRCUIT_MAX)                          # 已達熔斷門檻
p._record_trip(base + timedelta(days=3650))          # 未來 trip ts（時鐘曾跳未來）
assert p.circuit_open(base) is True                  # 未來 trip → 以 now 重定錨、仍 open
assert p.circuit_open(base + timedelta(hours=7)) is False   # 冷卻(6h)期滿 → 自癒（非卡到 2036）
print("  ✅ K52 R4：未來 trip 重定錨、冷卻後自癒")
PY

echo "===== Round 5 codex 修復回歸（K53–K54）====="

echo "== K53 R5：類型欄在最後且空(||) → 不誤判 malformed（strip 尾端空 cell 修法）=="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
sys.path.insert(0, os.environ['SRC'])
import poke_corpus as c
ctx = {"today_iso": "2026-07-21"}
d = tempfile.mkdtemp()
sec = "## 公開（FB / IG）\n"
hdr = "| 日期 | 平台 | 狀態 | 類型 |\n|---|---|---|---|\n"   # 類型移到最後
p = os.path.join(d, 'posts.md')
open(p, 'w', encoding='utf-8').write(sec + hdr + "| 2026-07-21 | IG | scheduled ||\n")   # 今天列類型空、尾端 ||
r = c.read_ig_status({"file": p, "section": sec.strip()}, ctx)
assert r[1] == "OK" and r[0]["status"] == "NOT_POSTED", r   # 舊 strip("|") 會吃掉尾端空 cell→欄少一→誤 ERROR
print("  ✅ K53 R5：尾端空 cell 保留、不誤判 malformed")
PY

echo "== K54 R5：計數寫失敗卡 MAX 時「已熔斷」🔴 只發一次（不每 tick 重發）=="
POKE_STATE_DIR="$T/s54" python3 - <<'PY' || FAIL=1
import os, sys, stat
from pathlib import Path
sys.path.insert(0, os.environ['SRC'])
import poke_tick as p
p.STATE_DIR.mkdir(parents=True, exist_ok=True)
base = p.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)
p.SETUP_ALERT_FILE = Path(os.environ['T']) / 's54_setup'
p.set_errors(p.CIRCUIT_MAX - 1)                     # 先寫 4（可寫）
os.chmod(p.ERR_FILE, stat.S_IRUSR)                  # ERR_FILE 唯讀 → 之後計數寫不進、卡在 4
reds = []
p.notify = lambda e, t: (reds.append(t) if "已熔斷" in t else None, True)[1]
p.bump_error_and_maybe_alert(base)
p.bump_error_and_maybe_alert(base)
os.chmod(p.ERR_FILE, stat.S_IRUSR | stat.S_IWUSR)   # 還原權限（免影響清理）
assert len(reds) == 1, ("已熔斷應只發一次", len(reds))
print("  ✅ K54 R5：熔斷紅燈只發一次、不因計數卡住每 tick 重發")
PY

echo "===================="
[ "$FAIL" = 0 ] && echo "✅ 蒐料層測試全綠（K1–K54）" || { echo "❌ 有失敗"; exit 1; }
