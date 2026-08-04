#!/usr/bin/env bash
# poketest12 — 語料源介面（註冊表 / 加來源的成本 / 自動角度 / 來源狀態 / 事件契約 / 撈料工具）
#
# 這份測的是改版後**新的保證**，不是舊行為的回歸（舊行為在 poketest2–11）。
# 每條的期望值都寫死成字面值，不用實作那套算法重算——恆真的檢查結構上不可能失敗，
# 給的是假的驗收單。
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="$(pwd)"
PROBE="$SRC/poke_sources/zz_probe_tmp.py"
trap 'rm -f "$PROBE"; rm -rf "$SRC/poke_sources/__pycache__"' EXIT

SRC="$SRC" PROBE="$PROBE" python3 - <<'PY'
import json, os, pathlib, subprocess, sys, tempfile
from datetime import datetime, timedelta, timezone

SRC = os.environ["SRC"]; PROBE = pathlib.Path(os.environ["PROBE"])
sys.path.insert(0, SRC)
TW = timezone(timedelta(hours=8))
NOW = datetime(2026, 7, 27, 14, 0, 0, tzinfo=TW)
TMP = pathlib.Path(tempfile.mkdtemp(prefix="poketest12_"))
FAILS = 0

def ck(cond, label):
    global FAILS
    print(("  ✅ " if cond else "  ❌ ") + label)
    if not cond:
        FAILS += 1

print("== poketest12：語料源介面 ==")

# ---------------------------------------------------------------- R 註冊表
import poke_corpus as c, poke_sources as ps

# 期望值寫死：這八個名字是設定檔會用到的字面值，漂掉就是破壞相容性
EXPECTED = {"local_journal_daily", "wiki_entries_latest", "wiki_people_recent",
            "notes_open_slots", "persona_journal_summaries", "ig_status",
            "location_context", "session_tail", "calendar_events"}
ck(set(ps.KNOWN_READERS) == EXPECTED, f"R1 註冊表就是那九個（實得 {len(ps.KNOWN_READERS)} 個）")
ck(ps.is_singleton("ig_status") and not ps.is_singleton("location_context"), "R2 IG 是 singleton、位置不是")
ck(ps.angle_of("location_context") and ps.angle_of("ig_status") is None,
   "R3 有角度的來源才進決策模型選項（IG 是提醒、不是話題）")

# ---------------------------------------------------------------- N 加一個來源要碰幾個地方
# 真的丟一支模組進去、真的跑一次探索。這條在證明「不用改核心」——
# 如果哪天有人把註冊表改回手寫清單，這條會紅。
PROBE.write_text('''
import poke_io as io
from poke_sources import Block, ok
READER = "zz_probe"
ANGLE = "探針角度"
SCHEMA = {"file": {"kind": "abspath", "required": True}}
def read(src, ctx):
    return ok([Block("探針", ["探針內容"])], fresh_at="2026-07-27T13:00:00+08:00")
''', encoding="utf-8")

probe_file = TMP / "probe.txt"; probe_file.write_text("x", encoding="utf-8")
code = f'''
import sys, json; sys.path.insert(0, {SRC!r})
import poke_corpus as c, poke_sources as ps
from datetime import datetime, timezone, timedelta
TW = timezone(timedelta(hours=8))
cfg = {{"schema_version":1,"total_budget_bytes":20480,
       "sources":[{{"id":"pb","reader":"zz_probe","file":{str(probe_file)!r}}}]}}
res = c.collect(cfg, datetime(2026,7,27,14,0,0,tzinfo=TW))
print(json.dumps({{
  "known": "zz_probe" in ps.KNOWN_READERS,
  "ctx": res.context,
  "angles": res.angles,
  "health": res.health,
}}, ensure_ascii=False))
'''
out = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True)
got = json.loads(out.stdout) if out.stdout.strip().startswith("{") else {}
ck(got.get("known") is True, "N1 新模組丟進目錄就被認得（核心零改動）")
ck("## 探針" in (got.get("ctx") or "") and "探針內容" in (got.get("ctx") or ""),
   "N2 新來源的料直接進脈絡（排版由核心做、模組沒自己組標題）")
ck(got.get("angles") == ["探針角度"], "N3 新來源的角度自動進決策模型選項")

# 設定驗證也吃模組宣告的欄位規格（核心沒有 per-reader 分支）
cfgp = TMP / "cfg_probe.json"
cfgp.write_text(json.dumps({"schema_version": 1, "sources": [
    {"id": "pb", "reader": "zz_probe", "file": str(probe_file)}]}, ensure_ascii=False), encoding="utf-8")
cfgb = TMP / "cfg_probe_bad.json"
cfgb.write_text(json.dumps({"schema_version": 1, "sources": [
    {"id": "pb", "reader": "zz_probe", "file": "./relative.txt"}]}, ensure_ascii=False), encoding="utf-8")
code2 = f'''
import sys; sys.path.insert(0, {SRC!r})
import poke_corpus as c
print(int(c.load_config({str(cfgp)!r}) is not None), int(c.load_config({str(cfgb)!r}) is None))
'''
r2 = subprocess.run([sys.executable, "-c", code2], capture_output=True, text=True).stdout.split()
ck(r2 == ["1", "1"], "N4 設定驗證吃模組宣告的欄位規格（絕對路徑過、相對路徑拒）")

PROBE.unlink()

# ---------------------------------------------------------------- A 角度只在有料時出現
jdir = TMP / "journal"; jdir.mkdir()
(jdir / "20260727.md").write_text("今天在改蒐料層\n卡在預算分配\n", encoding="utf-8")
cfg_j = {"schema_version": 1, "total_budget_bytes": 20480,
         "sources": [{"id": "wj", "reader": "local_journal_daily", "dir": str(jdir),
                      "days": ["today"], "priority": 10}]}
res = c.collect(cfg_j, NOW)
ck(len(res.angles) == 1 and "工作" in res.angles[0], "A1 有料 → 那個來源的角度出現")

empty_dir = TMP / "empty_journal"; empty_dir.mkdir()
cfg_e = {"schema_version": 1, "total_budget_bytes": 20480,
         "sources": [{"id": "wj", "reader": "local_journal_daily", "dir": str(empty_dir),
                      "days": ["today"], "priority": 10}]}
res_e = c.collect(cfg_e, NOW)
ck(res_e.angles == [], "A2 沒料 → 角度不出現（決策模型不會被引導去講不存在的料）")
ck(res_e.health["wj"] == "EXPECTED_ABSENT", "A3 今天沒寫＝正常沒東西，不是錯誤")

cfg_x = {"schema_version": 1, "total_budget_bytes": 20480,
         "sources": [{"id": "wj", "reader": "local_journal_daily", "dir": "/nonexistent/zzz",
                      "days": ["today"], "priority": 10}]}
res_x = c.collect(cfg_x, NOW)
ck(res_x.health["wj"] == "ERROR" and res_x.blind is True, "A4 目錄不見＝錯誤（且唯一來源壞掉＝全盲）")

# ---------------------------------------------------------------- H 來源狀態進決策模型提示詞
import poke_tick as pt
p_err = pt.build_prompt([], 0, None, NOW, [], "脈絡", None, None, None, ["角度一"],
                        "- wj：讀不到（來源異常）")
ck("讀不到（來源異常）" in p_err and "wj" in p_err, "H1 壞掉的來源會出現在決策模型提示詞裡")
ck("別把「讀不到」誤讀成" in p_err, "H2 提示詞明講：讀不到 ≠ 他今天沒這件事")
p_clean = pt.build_prompt([], 0, None, NOW, [], "脈絡", None, None, None, ["角度一"], "")
ck("來源狀態" not in p_clean, "H3 全部正常時不放這段（不佔決策模型的注意力）")
ck("- 角度一" in p_clean, "H4 角度清單來自參數、不是寫死在提示詞裡")
ck("順著他此刻在哪" not in p_clean, "H5 舊的手寫角度清單已經拿掉（那是會漂掉的那條）")

# ---------------------------------------------------------------- S 對話收編成正常來源
proj = TMP / "proj"; proj.mkdir()
(proj / "a.jsonl").write_text("\n".join(json.dumps(x, ensure_ascii=False) for x in [
    {"type": "user", "message": {"role": "user", "content": "在幹嘛"}},
    {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "改 code"}]}},
    {"type": "assistant", "isSidechain": True, "message": {"role": "assistant", "content": "子代理雜訊"}},
]), encoding="utf-8")
cfg_s = {"schema_version": 1, "total_budget_bytes": 20480,
         "sources": [{"id": "sess", "reader": "session_tail", "project_dir": str(proj),
                      "n": 30, "priority": 9}]}
res_s = c.collect(cfg_s, NOW)
ck(res_s.health["sess"] == "OK", "S1 對話尾巴是正常的一個來源（設定寫了真的有作用）")
ck("在幹嘛" in res_s.tail and "改 code" in res_s.tail, "S2 對話進 tail 段")
ck("子代理雜訊" not in res_s.tail, "S3 子代理回合被濾掉")
ck(res_s.context == "", "S4 對話不佔其他來源的脈絡預算（它走自己的段落）")

# 對話那段的標題只該出現一次：來源模組帶自己的區塊標題、提示詞也有段標題，
# 收編對話那次兩邊各加了一個。純美觀，但沒有這條下次就會再漂回去。
tail_lines = "\n".join("\n".join(b.lines) for r in res_s.sources for b in r.out.blocks)
p_tail = pt.build_prompt([], 0, None, NOW, [], "", None, None, None, [], "", tail_lines)
ck(p_tail.count("你跟他最近的真實對話") == 1, "S5 對話段標題只出現一次（不重複）")
ck("在幹嘛" in p_tail and "改 code" in p_tail, "S6 對話內容有進提示詞")
import poke_sources.session as pt_session

# ---- T 對話帶時間戳（決策模型原本只知道現在幾點、不知道每則講於何時 → 只能猜）----
# 錨：2026-07-28 決策模型把 18:22 的訊息說成「中午」。prompt 第一行本來就有現在時間，
# 缺的是每一則的時間戳；`.jsonl` 本來就有 timestamp，是組行的時候被丟掉了。
proj_t = TMP / "proj_t"; proj_t.mkdir()
(proj_t / "a.jsonl").write_text("\n".join(json.dumps(x, ensure_ascii=False) for x in [
    {"type": "user", "message": {"role": "user", "content": "昨天那則"},
     "timestamp": "2026-07-26T10:22:00+08:00"},
    {"type": "user", "message": {"role": "user", "content": "今天傍晚那則"},
     "timestamp": "2026-07-27T18:22:00+08:00"},
    {"type": "assistant", "message": {"role": "assistant", "content": "沒有時間戳那則"}},
]), encoding="utf-8")
cfg_t = {"schema_version": 1, "total_budget_bytes": 20480,
         "sources": [{"id": "sess", "reader": "session_tail", "project_dir": str(proj_t),
                      "n": 30, "priority": 9}]}
res_t = c.collect(cfg_t, NOW)          # NOW = 2026-07-27 14:00 台灣
ck("[user 18:22] 今天傍晚那則" in res_t.tail, "T1 當天只印 HH:MM")
ck("[user 07-26 10:22] 昨天那則" in res_t.tail, "T2 非當天補日期（跨午夜不會被讀成今天）")
ck("時間不明" in res_t.tail, "T3 沒有時間戳 → 明講不明，不猜")
ck("18:22" not in res_t.tail.split("昨天那則")[0], "T4 兩則的時間沒有互相污染")

# T5 UTC 時間戳要換算成台灣（活體 transcript 的 timestamp 常是 Z 結尾）
ck(pt_session.fmt_line("user", "x", "2026-07-27T02:22:00Z", NOW) == "[user 10:22] x",
   "T5 UTC 換算台灣（+8）")
ck(pt_session.fmt_line("user", "x", "壞掉的字串", NOW) == "[user 時間不明] x", "T6 壞時間戳不炸")
ck(pt_session.fmt_line("user", "x", None, None) == "[user 時間不明] x", "T7 now 缺也不炸")

# T8 心跳自己讀那條 fallback 路徑（設定沒列 session_tail 的既有安裝）格式要一樣
tail_raw = pt_session.read_turns(proj_t / "a.jsonl", 30)
p_fb = pt.build_prompt(tail_raw, 0, None, NOW, [])
ck("[user 18:22] 今天傍晚那則" in p_fb, "T8 fallback 路徑同格式（兩條路不分岔）")

# ---------------------------------------------------------------- E 事件契約：新事件源零改動
sys.path.insert(0, SRC)
import poke_event as pe
edir = TMP / "events"; edir.mkdir()
today = NOW.strftime("%Y%m%d")
(edir / f"events_{today}.jsonl").write_text("\n".join(json.dumps(x, ensure_ascii=False) for x in [
    # 位置事件（既有寫法，得繼續認）
    {"schema_version": 1, "kind": "arrival", "name": "家",
     "received_at": "2026-07-27T05:50:00+00:00", "arrived_at": "2026-07-27T05:45:00+00:00"},
    # 全新的事件種類，只帶通用欄位 at + headline —— poke_event.py 一行都沒為它改過
    {"schema_version": 1, "kind": "weather_alert", "name": "大雨特報",
     "received_at": "2026-07-27T05:55:00+00:00", "at": "2026-07-27T05:52:00+00:00",
     "headline": "外面開始下大雨了"},
]), encoding="utf-8")
pe.EVENT_DIR = edir
evs = pe._read_events(NOW)
ck(len(evs) == 2, f"E1 新種類的事件不會被丟掉（讀到 {len(evs)} 則）")
ck(evs[-1]["kind"] == "weather_alert", "E2 排序照事件時間、新的在後")
prompt = pe.build_event_prompt(evs[-1], NOW, 0, [], [], "")
ck("外面開始下大雨了" in prompt, "E3 事件自帶的說法直接進決策模型提問")
ck("剛到了" not in prompt and "剛離開" not in prompt, "E4 不會硬套到達／離開的講法")
prompt_arr = pe.build_event_prompt(evs[0], NOW, 0, [], [], "")
ck("剛到了「家」" in prompt_arr, "E5 既有的到達事件講法不變（沒帶 headline 就用內建的）")

# ---------------------------------------------------------------- K 行事曆來源
def cal_fx(name, gen_min_ago, events_by_cal, sv=1):
    """造一份倒好的行事曆 JSON。gen_min_ago = 產生於幾分鐘前。"""
    gen = (NOW - timedelta(minutes=gen_min_ago)).isoformat(timespec="seconds")
    cals = []
    for cname, label, evs in events_by_cal:
        cals.append({"name": cname, "label": label, "access": "ro",
                     "events": [{"title": t, "start": st, "end": st, "notes": ""} for t, st in evs]})
    p = TMP / name
    p.write_text(json.dumps({"meta": {"schema_version": sv, "days": 7, "generated_at": gen},
                             "calendars": cals}, ensure_ascii=False), encoding="utf-8")
    return p

import poke_sources.calendar as calmod
TODAY = NOW.strftime("%Y-%m-%d")
TOMO = (NOW + timedelta(days=1)).strftime("%Y-%m-%d")
FAR = (NOW + timedelta(days=5)).strftime("%Y-%m-%d")

f = cal_fx("cal1.json", 10, [
    ("我的行事曆", "他自己的提醒", [("取件", f"{TODAY} 15:00")]),
    ("排班表", "伴侶的班表", [("早班", f"{TOMO} 09:00"), ("遠的事", f"{FAR} 09:00")]),
])
out = calmod.read({"file": str(f)}, {"now": NOW, "today_iso": TODAY})
txt = "\n".join("\n".join(b.lines) for b in out.blocks)
titles = [b.title for b in out.blocks]
ck(out.status == "OK", "K1 讀得到")
ck(titles == ["行事曆（今天）", "行事曆（明天）"], f"K2 只分今天／明天兩段（實得 {titles}）")
ck("取件" in txt and "早班" in txt, "K3 今明兩天的事都在")
ck("遠的事" not in txt, "K4 五天後的事不進（決策模型只看今明兩天）")
ck("[伴侶的班表]" in txt, "K5 標明那是誰的行事曆（決策模型不會以為是他自己要上班）")

f2 = cal_fx("cal2.json", 500, [("我的行事曆", "他自己的提醒", [("取件", f"{TODAY} 15:00")])])
ck(calmod.read({"file": str(f2)}, {"now": NOW, "today_iso": TODAY}).status == "ERROR",
   "K6 倒檔的死掉（產生於 500 分鐘前）→ ERROR，不是安靜地少一種料")
ck(calmod.read({"file": str(f2), "stale_after_min": 600},
               {"now": NOW, "today_iso": TODAY}).status == "OK",
   "K7 門檻可調（設 600 分就收得下）")

f3 = cal_fx("cal3.json", 10, [("我的行事曆", "他自己的提醒", [("取件", f"{TODAY} 15:00")])], sv=2)
ck(calmod.read({"file": str(f3)}, {"now": NOW, "today_iso": TODAY}).status == "ERROR",
   "K8 schema_version 不符 → ERROR（別硬解未知格式）")

f4 = cal_fx("cal4.json", 10, [("我的行事曆", "他自己的提醒", [("遠的事", f"{FAR} 09:00")])])
ck(calmod.read({"file": str(f4)}, {"now": NOW, "today_iso": TODAY}).status == "EXPECTED_ABSENT",
   "K9 今明沒事＝正常空白，不是故障")

ck(calmod.read({"file": str(TMP / "不存在.json")}, {"now": NOW, "today_iso": TODAY}).status
   == "EXPECTED_ABSENT", "K10 檔還沒被倒出來 → 不吵")

cfg_cal = {"schema_version": 1, "total_budget_bytes": 20480,
           "sources": [{"id": "cal", "reader": "calendar_events", "file": str(f), "priority": 8}]}
rc = c.collect(cfg_cal, NOW)
ck(rc.health["cal"] == "OK" and "行事曆（今天）" in rc.context, "K11 整合進蒐料層")
ck(len(rc.angles) == 1 and "行事曆" in rc.angles[0], "K12 角度自動進決策模型選項")

# ---------------------------------------------------------------- C 撈料工具
# 🔴 C 段跟上面各段不同：它用 subprocess 另起 persona_corpus.py，那支拿的是**真實今天**、
# 不是這裡凍結的 NOW。所以 fixture 不能沿用 jdir（裡面只有 20260727.md）——沿用的話這兩條
# 只有在 2026-07-27 當天會綠、隔天起永久紅（2026-07-28 起實際紅了兩天才被發現）。
cli_jdir = TMP / "journal_cli"; cli_jdir.mkdir()
(cli_jdir / f"{datetime.now(TW).strftime('%Y%m%d')}.md").write_text(
    "今天在改蒐料層\n卡在預算分配\n", encoding="utf-8")

cfg_cli = TMP / "cfg_cli.json"
cfg_cli.write_text(json.dumps({"schema_version": 1, "total_budget_bytes": 20480, "sources": [
    {"id": "wj", "reader": "local_journal_daily", "dir": str(cli_jdir), "days": ["today"], "priority": 10},
    {"id": "broken", "reader": "wiki_entries_latest", "dir": "/nonexistent/zzz", "priority": 1},
]}, ensure_ascii=False), encoding="utf-8")
env = dict(os.environ, POKE_CORPUS_CONFIG=str(cfg_cli))
cli = os.path.join(SRC, "persona_corpus.py")
r = subprocess.run([sys.executable, cli], capture_output=True, text=True, env=env)
ck(r.returncode == 0 and "卡在預算分配" in r.stdout, "C1 撈料工具吐得出料")
ck("這些來源讀不到" in r.stdout and "broken" in r.stdout, "C2 壞掉的來源會明講（主人格看得到）")
rj = subprocess.run([sys.executable, cli, "--json"], capture_output=True, text=True, env=env)
d = json.loads(rj.stdout)
ck(d["health"] == {"wj": "OK", "broken": "ERROR"}, "C3 --json 帶健康狀態")
ck(d["blind"] is False, "C4 只壞一個不算全盲")
rl = subprocess.run([sys.executable, cli, "--source", "wj"], capture_output=True, text=True, env=env)
ck(rl.returncode == 0 and "broken" not in rl.stdout, "C5 --source 只看指定來源")
rbad = subprocess.run([sys.executable, cli, "--config", "/nonexistent/x.json"],
                      capture_output=True, text=True)
ck(rbad.returncode == 2 and "Traceback" not in rbad.stderr, "C6 設定壞掉給人話、不噴 traceback")

print("=" * 20)
print(f"FAILS = {FAILS}")
if FAILS:
    raise SystemExit(1)
print("✅ 語料源介面測試全綠")
PY
