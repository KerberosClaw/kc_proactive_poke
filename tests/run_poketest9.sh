#!/usr/bin/env bash
# poketest9 — location_context reader（位置語料源，讀 位置來源倒出的本地 JSON（契約見 examples/））
# 純本地 mock（自造假 JSON、無網路、無真座標）。可在任何機器跑。
set -euo pipefail
cd "$(dirname "$0")/.."
python3 - <<'PY'
import os, json, tempfile
from datetime import datetime, timedelta, timezone
import poke_corpus as c
import poke_sources.location as loc

def _adapt(out):
    """新版來源模組回 Out(status, blocks, facts, fresh_at)、blocks 是 (標題, 行清單)。
    這裡攤平成舊測試用的 ([(標題, 整段文字)], 狀態)，斷言一條都不用改。"""
    return [(b.title, "\n".join(b.lines)) for b in out.blocks], out.status

TW = timezone(timedelta(hours=8))
NOW = datetime(2026, 7, 23, 20, 0, 0, tzinfo=TW)
TMP = tempfile.mkdtemp(prefix="poketest9_")
FAILS = 0

def ck(cond, label):
    global FAILS
    print(("  ✅ " if cond else "  ❌ ") + label)
    if not cond:
        FAILS += 1

def iso(m): return (NOW - timedelta(minutes=m)).isoformat(timespec="seconds")
STAYS = [
    {"name":"健身房","from":"2026-07-23T07:10:00+08:00","to":"2026-07-23T08:20:00+08:00","dwell":4200,"centroid_lat":0.0,"centroid_lng":0.0,"confidence":0.9},
    {"name":"公司","from":"2026-07-23T09:00:00+08:00","to":"2026-07-23T18:30:00+08:00","dwell":34200,"centroid_lat":0.0,"centroid_lng":0.0,"confidence":0.8},
    {"name":"某餐廳","from":"2026-07-23T12:15:00+08:00","to":"2026-07-23T13:00:00+08:00","dwell":2700,"centroid_lat":0.0,"centroid_lng":0.0,"confidence":0.3},
]
def base(cur, stays=STAYS, sv=1):
    return {"meta":{"fetched_at":iso(2),"schema_version":sv},"current":cur,
            "today":{"date":"2026-07-23","tz":"Asia/Taipei","stays":stays}}
def fx(name, obj):
    p=os.path.join(TMP,name)
    if obj is not None:
        open(p,"w",encoding="utf-8").write(json.dumps(obj,ensure_ascii=False))
    elif os.path.exists(p):
        os.remove(p)
    return p
def rd(name, obj):
    return _adapt(loc.read({"id":"loc","reader":"location_context","file":fx(name,obj)}, {"now":NOW}))

print("== poketest9：location_context reader ==")
b,s = rd("f1.json", base({"lat":0.0,"lng":0.0,"accuracy":12.0,"captured_at":iso(5),"resolved_name":"家"}))
d=dict(b); ck(s=="OK" and "現在" in d.get("當前位置","") and "今天足跡" in d, "P1 新鮮當前(5分)→「現在」+ 足跡")
b,s = rd("f2.json", base({"lat":0.0,"lng":0.0,"accuracy":12.0,"captured_at":iso(90),"resolved_name":"公司"}))
d=dict(b); ck(s=="OK" and "稍早" in d.get("當前位置","") and "90" in d.get("當前位置",""), "P2 稍舊(90<120分)→「稍早約90分前」")
b,s = rd("f3.json", base({"lat":0.0,"lng":0.0,"accuracy":12.0,"captured_at":iso(200),"resolved_name":"家"}))
d=dict(b); ck(s=="OK" and "當前位置" not in d and "今天足跡" in d, "P3 太舊(200>門檻)→drop 當前、留足跡")
b,s = rd("f4.json", base(None))
d=dict(b); ck(s=="OK" and "當前位置" not in d and "今天足跡" in d, "P4 current=null→只足跡")
b,s = rd("f5.json", base({"lat":0.0,"lng":0.0,"accuracy":12.0,"captured_at":iso(3),"resolved_name":None}))
ck(s=="OK" and "當前位置" not in dict(b), "P5 resolved_name=null→不下當前")
b,s = rd("f6.json", base({"lat":0.0,"lng":0.0,"accuracy":12.0,"captured_at":iso(3),"resolved_name":"家"}, sv=2))
ck(s=="ERROR" and not b, "P6 schema_version=2→ERROR")
b,s = rd("f7.json", None)
ck(s=="EXPECTED_ABSENT" and not b, "P7 檔不存在→EXPECTED_ABSENT（不吵）")
b,s = rd("f8.json", {"meta":{"fetched_at":iso(2),"schema_version":1},"current":None,"today":{"date":"2026-07-23","tz":"Asia/Taipei","stays":[]}})
ck(s=="EXPECTED_ABSENT" and not b, "P8 全空→EXPECTED_ABSENT")
b,s = rd("f9.json", base({"lat":0.0,"lng":0.0,"accuracy":12.0,"captured_at":iso(5),"resolved_name":"家"}))
ck("（不太確定）" in dict(b).get("今天足跡",""), "P9 低信心 stay(conf0.3)→標 hedge")
p=os.path.join(TMP,"f10.json"); open(p,"w").write("{bad json")
b,s = _adapt(loc.read({"file":p},{"now":NOW}))
ck(s=="ERROR", "P10 壞 JSON→ERROR")
# 絕不餵 raw 座標（安全）
b,s = rd("f11.json", base({"lat":24.123,"lng":120.456,"accuracy":12.0,"captured_at":iso(5),"resolved_name":"家"}))
alltext=" ".join(t for _,t in b)
ck("24.123" not in alltext and "120.456" not in alltext, "P11 輸出絕不含 raw 座標（只名字/時間）")

# load_config
def lc(obj): return c.load_config(fx("cfg.json",obj))
okf=os.path.join(TMP,"f1.json")
ck(lc({"schema_version":1,"total_budget_bytes":20480,"sources":[{"id":"loc","reader":"location_context","file":okf,"now_within_min":15,"drop_after_min":120,"priority":5}]}) is not None, "P12 合法 location config 通過")
ck(lc({"schema_version":1,"sources":[{"id":"loc","reader":"location_context","file":"./rel.json"}]}) is None, "P13 相對路徑 file→拒")
ck(lc({"schema_version":1,"sources":[{"id":"loc","reader":"location_context","file":okf,"drop_after_min":0}]}) is None, "P14 drop_after_min=0→拒")

# gather 整合
ct,ig,h,blind = c.gather({"schema_version":1,"total_budget_bytes":20480,"sources":[{"id":"loc","reader":"location_context","file":okf,"priority":5}]}, NOW)
ck("當前位置" in ct and "今天足跡" in ct and h["loc"]=="OK" and blind is False, "P15 gather 整合：location 進 context、health OK、非 blind")

print("="*20)
print(f"FAILS = {FAILS}")
if FAILS: raise SystemExit(1)
print("✅ location reader 測試全綠（P1–P15）")
PY
