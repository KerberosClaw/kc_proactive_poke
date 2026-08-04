#!/usr/bin/env bash
# poketest13 — 滾動視窗 + 送出台帳（ADR-004）
#
# 這份測的是 2026-07-29 那次改動的**新保證**：頻率改讀「送出前寫的台帳」、去重改成 36 小時
# 滾動視窗、短窗密度上限、log 保留期依區間推導，以及一顆既有 P0（log 唯寫時被整檔洗掉）。
# 期望值一律寫死字面值，不用實作那套算法重算。
set -uo pipefail
cd "$(dirname "$0")/.."
SRC="$(pwd)"

SRC="$SRC" python3 - <<'PY'
import os, sys, stat, tempfile
from pathlib import Path
from datetime import timedelta

SRC = os.environ["SRC"]
sys.path.insert(0, SRC)
TMP = Path(tempfile.mkdtemp(prefix="poketest13_"))
os.environ["POKE_STATE_DIR"] = str(TMP / "state")
import poke_tick as pt

FAILS = 0
def ck(cond, label, detail=""):
    global FAILS
    print(("  ✅ " if cond else "  ❌ ") + label + (f"  [{detail}]" if not cond else ""))
    if not cond:
        FAILS += 1

NOW = pt.now_tw().replace(hour=14, minute=0, second=0, microsecond=0)

def fresh():
    """每個案子一個乾淨的 state dir（避免互相污染）。"""
    import shutil, uuid
    d = TMP / f"s_{uuid.uuid4().hex[:8]}"
    pt.STATE_DIR = d
    pt.LOG_DIR = d / "logs"
    pt.LOCK_FILE = d / "poke.lock"
    pt.LAST_SEND_FILE = d / "last_send_ts"
    pt.LAST_EVAL_FILE = d / "last_eval_ts"
    pt.FAIL_LOG = d / "delivery_failures.log"
    pt.LOG_DIR.mkdir(parents=True, exist_ok=True)
    return d

print("== poketest13：滾動視窗 + 送出台帳 ==")

# ---------------------------------------------------------------- A 既有 P0：log 讀不到絕不覆寫
fresh()
pt.append_poke(NOW - timedelta(minutes=30), "第一則")
pt.append_poke(NOW - timedelta(minutes=20), "第二則")
lp = pt.log_path(NOW)
before = lp.read_bytes()
os.chmod(lp, 0o200)                                  # 唯寫：讀失敗、寫得成功
ok_append = pt.append_poke(NOW, "第三則")
os.chmod(lp, 0o600)
ck(ok_append is False, "A1 log 讀不到 → 追加回報失敗（不是假裝成功）")
ck(lp.read_bytes() == before, "A2 log 讀不到 → 原內容一位元不變（舊版會整檔洗掉）")
ck(pt.read_today(NOW)[0] == 2, "A3 舊帳還在", str(pt.read_today(NOW)[0]))

# ---------------------------------------------------------------- B 台帳：格式、相容、畸形
fresh()
pt.LAST_SEND_FILE.parent.mkdir(parents=True, exist_ok=True)
pt.LAST_SEND_FILE.write_text((NOW - timedelta(hours=2)).isoformat(timespec="seconds"), encoding="utf-8")
ent, st = pt.read_ledger()
ck(st == "OK" and len(ent) == 1, "B1 舊格式（單行時刻）＝一筆的台帳", f"{st} {len(ent)}")
ck(pt.read_last_send() == NOW - timedelta(hours=2), "B2 最後發送時刻語義不變")

pt.write_last_send(NOW - timedelta(hours=1))
ent, st = pt.read_ledger()
ck(st == "OK" and len(ent) == 2, "B3 write_last_send 是追加、不是覆寫", str(len(ent)))
ck(pt.read_last_send() == NOW - timedelta(hours=1), "B4 追加後最後一筆正確")

pt.LAST_SEND_FILE.write_text("2026-07-29T10:00:00+08:00\n這行是垃圾\n", encoding="utf-8")
_, st = pt.read_ledger()
ck(st == "ERROR", "B5 台帳畸形行 → ERROR（不沿用 log 那套壞行跳過）")
ck(pt.sends_today(NOW)[1] == "ERROR", "B6 帳不可信會往上傳遞")
ck(pt.burst_blocked(NOW) is True, "B7 帳不可信 → 密度閘門 fail-safe 擋下")
_bad_before = pt.LAST_SEND_FILE.read_bytes()
ck(pt.write_last_send(NOW) is False, "B8 帳不可信時不寫（否則整份帳被洗成一筆）")
ck(pt.LAST_SEND_FILE.read_bytes() == _bad_before, "B9 帳不可信時原檔一位元不變（只驗回傳值會漏掉先洗再回 False）")

# ---------------------------------------------------------------- C 聯集：log 追加失敗不會少算
fresh()
for i in range(3):                                   # log 與台帳都有的正常情況
    t = NOW - timedelta(minutes=90 * (i + 1))
    pt.append_poke(t, f"正常{i}")
    pt.write_last_send(t)
n, st = pt.sends_today(NOW)
ck((n, st) == (3, "OK"), "C1 兩邊都有 → 不重複計算", f"{n} {st}")

pt.write_last_send(NOW - timedelta(minutes=10))       # 只有台帳（模擬 log 追加失敗）
n, _ = pt.sends_today(NOW)
ck(n == 4, "C2 log 追加失敗仍算得到（舊版讀 log 會少算→超發）", str(n))

pt.append_poke(NOW - timedelta(minutes=5), "只在 log")   # 只有 log（模擬台帳剛升級）
n, _ = pt.sends_today(NOW)
ck(n == 5, "C3 台帳升級當下不歸零（log 那幾筆算得到）", str(n))

# ---------------------------------------------------------------- D 同秒多筆不被併掉
fresh()
same = NOW - timedelta(minutes=30)
for i in range(pt.DAILY_CEILING):
    pt.append_poke(same, f"同秒{i}")                 # 全部同一個時刻
n, _ = pt.sends_today(NOW)
ck(n == pt.DAILY_CEILING, "D1 同秒多筆各自計數（用集合會併成 1、天花板失效）", str(n))

# ---------------------------------------------------------------- E 短窗密度上限
fresh()
for i in range(pt.BURST_MAX):
    pt.write_last_send(NOW - timedelta(minutes=50 * (i + 1)))    # 全在 4 小時內
ck(pt.burst_blocked(NOW) is True, f"E1 {pt.BURST_WINDOW_H}h 內 {pt.BURST_MAX} 則 → 擋")

fresh()
for i in range(pt.BURST_MAX):
    pt.write_last_send(NOW - timedelta(hours=5 + i))             # 全在窗外
ck(pt.burst_blocked(NOW) is False, "E2 窗外的不算（不會壓抑整個上午）")

fresh()
pt.write_last_send(NOW - timedelta(hours=5))
pt.write_last_send(NOW - timedelta(minutes=30))
pt.write_last_send(NOW - timedelta(minutes=10))
ck(pt.sends_in_window(NOW, pt.BURST_WINDOW_H)[0] == 2, "E3 逐筆用絕對時刻過濾（不是整檔算）")
ck(pt.burst_blocked(NOW) is False, "E4 窗內未達上限 → 不擋")

# ---------------------------------------------------------------- F 讀取區間：跨檔、逐筆
fresh()
pt.append_poke(NOW - timedelta(hours=30), "30 小時前")           # 昨天那一檔
pt.append_poke(NOW - timedelta(hours=40), "40 小時前")           # 前天那一檔、在 36h 視窗外
pt.append_poke(NOW - timedelta(minutes=15), "剛剛")
msgs = [m for _ts, m in pt.read_recent(NOW, pt.DEDUP_WINDOW_H)]
ck("30 小時前" in msgs and "剛剛" in msgs, "F1 跨分區檔讀得到（不再只讀今天那一檔）")
ck("40 小時前" not in msgs, "F2 視窗外逐筆濾掉（檔案選取不等於邊界）")
ck(msgs == ["30 小時前", "剛剛"], "F3 全域依絕對時刻排序（不是各檔各排）", str(msgs))

ck(pt.append_poke(NOW + timedelta(hours=2), "未來那則") is True, "F4a 未來那則確實寫進去了（前置條件）")
_after = [m for _ts, m in pt.read_recent(NOW, pt.DEDUP_WINDOW_H)]
ck("未來那則" not in _after, "F4 未來時刻排除（時鐘曾跳未來的殘留）", str(_after))
ck(_after == ["30 小時前", "剛剛"], "F4b 排除未來不影響其餘（不是靠總數湊巧相等）", str(_after))

# ---------------------------------------------------------------- G 去重素材帶相對時間
fresh()
pt.append_poke(NOW - timedelta(hours=24), "昨天那則")
pt.append_poke(NOW - timedelta(minutes=10), "十分鐘前那則")
prev = pt.read_recent(NOW, pt.DEDUP_WINDOW_H)
p = pt.build_prompt([], 2, None, NOW, prev)
ck("昨天那則" in p and "十分鐘前那則" in p, "G1 36h 內的都進提示詞（跨午夜不歸零）")
ck("24 小時前" in p and "10 分鐘前" in p, "G2 每則帶相對時間（決策模型不用自己做減法）")
ck("- 今天已主動敲" in p and "地板" in p, "G3 地板仍在（產品規格鎖定、這期不動）")
ck("不得因為次數落後" in p, "G4 提示詞明講不准為了補進度而發")

# ---------------------------------------------------------------- H log 保留期
fresh()
for d in range(0, 6):
    pt.append_poke(NOW - timedelta(days=d), f"{d} 天前")
pt.gc_old_logs(NOW)
alive = {p.name for p in pt.LOG_DIR.glob("pokes_*.log")}
ck(pt.log_path(NOW - timedelta(days=4)).name in alive, "H1 保留期涵蓋 96 小時（舊版只留兩檔）")
ck(pt.log_path(NOW - timedelta(days=5)).name not in alive, "H2 超過保留期的刪掉")
ck(pt.log_path(NOW).name in alive and pt.log_path(NOW - timedelta(days=1)).name in alive,
   "H3 今天與昨天當然還在")

# ---------------------------------------------------------------- I 鎖檔
fresh()
pt.LOCK_FILE.write_text("原本的內容", encoding="utf-8")
lf = pt.open_lock(pt.LOCK_FILE)
lf.close()
ck(pt.LOCK_FILE.read_text(encoding="utf-8") == "原本的內容", "I1 開鎖檔不截斷（舊寫法 'w' 會清空）")

link = pt.STATE_DIR / "lock_link"
target = pt.STATE_DIR / "lock_target"
target.write_text("x", encoding="utf-8")
os.symlink(target, link)
try:
    pt.open_lock(link)
    ck(False, "I2 鎖檔是符號連結 → 拒絕")
except OSError:
    ck(True, "I2 鎖檔是符號連結 → 拒絕")

# ---------------------------------------------------------------- J 原子寫
fresh()
p = pt.STATE_DIR / "atomic.txt"
ck(pt._write_atomic(p, "內容一") and p.read_text(encoding="utf-8") == "內容一", "J1 原子寫成功")
ck(pt._write_atomic(p, "內容二") and p.read_text(encoding="utf-8") == "內容二", "J2 覆寫成功")
leftovers = [x.name for x in pt.STATE_DIR.glob(".tmp_*")]
ck(leftovers == [], "J3 不留暫存殘骸", str(leftovers))
ro = pt.STATE_DIR / "readonly"
ro.mkdir(parents=True, exist_ok=True)
guard = ro / "keep.txt"
guard.write_text("原內容", encoding="utf-8")
os.chmod(ro, 0o500)                                  # 目錄不可寫：暫存檔建不出來
try:
    ck(pt._write_atomic(guard, "新內容") is False, "J4 目錄不可寫 → 回失敗、不拋")
    ck(guard.read_text(encoding="utf-8") == "原內容", "J5 寫失敗時原檔不變（不退回就地覆寫）")
finally:
    os.chmod(ro, 0o700)

# ---------------------------------------------------------------- K --dry 走同一套帳
# 錨：2026-07-29 對抗驗證實測，舊版 --dry 讀 log 算帳 → 真實狀態 3 則且密度已擋，
# 它卻印「今天已敲 0 次／閘門：全通過」。debug 工具說謊比沒有 debug 工具更糟。
import io, contextlib
fresh()
for m in (150, 100, 50):
    pt.write_last_send(NOW - timedelta(minutes=m))       # 只進台帳、不進 log
pt._gather_dry = lambda dt: ("", {}, 2)
pt.latest_transcript = lambda: None
pt.run_claude = lambda prompt: pt.SENTINEL
buf = io.StringIO()
with contextlib.redirect_stdout(buf):
    pt._dry_run(NOW, False, None)
dry_out = buf.getvalue()
ck("今天已敲 3 次" in dry_out, "K1 dry 的次數走台帳（舊版讀 log 會印 0）", dry_out[:200])
ck("burst 3/3" in dry_out, "K2 dry 列出密度閘門狀態", dry_out[:300])
ck("全通過" not in dry_out, "K3 被擋時不會謊報全通過")

# K4：安全閘門擋下時不得印「會送出」——說謊的另一種形狀（上面列阻擋、下面照樣說會送）
fresh()
pt.LAST_SEND_FILE.parent.mkdir(parents=True, exist_ok=True)
pt.LAST_SEND_FILE.write_text("這是壞帳\n", encoding="utf-8")
pt.run_claude = lambda prompt: "POKE: 候選內容ZZZ"
buf = io.StringIO()
with contextlib.redirect_stdout(buf):
    pt._dry_run(NOW, True, None)                         # 連 --force 都不該讓它說會送
dry2 = buf.getvalue()
ck("正常路徑**不會送**" in dry2, "K4 安全閘門擋下 → 明講不會送", dry2[-300:])
ck("會送出：" not in dry2, "K5 被擋時不出現「會送出」")
ck("候選內容ZZZ" in dry2, "K6 候選內容仍看得到（debug 要看得到決策模型講了什麼）")

# K7–K9：不是只有「壞台帳」這一種安全閘門——burst 與 ceiling 擋下時也不能說會送
for _label, _setup in (
    ("burst", lambda: [pt.write_last_send(NOW - timedelta(minutes=50 * (i + 1))) for i in range(pt.BURST_MAX)]),
    ("ceiling", lambda: [pt.append_poke(NOW - timedelta(minutes=i + 1), f"c{i}") for i in range(pt.DAILY_CEILING)]),
):
    fresh()
    _setup()
    pt.run_claude = lambda prompt: "POKE: 候選內容ZZZ"
    _b = io.StringIO()
    with contextlib.redirect_stdout(_b):
        pt._dry_run(NOW, True, None)
    _o = _b.getvalue()
    ck("正常路徑**不會送**" in _o and "會送出：" not in _o,
       f"K7 {_label} 擋下時 dry 也不說會送", _o[-200:])

# K9 熔斷冷卻已過期：dry 的判定要跟正式路徑一致（含自癒），不是只看錯誤數
fresh()
pt.ERR_FILE = pt.STATE_DIR / "consecutive_errors"
pt.TRIP_FILE = pt.STATE_DIR / "circuit_tripped_at"
pt.set_errors(pt.CIRCUIT_MAX)
pt._record_trip(NOW - timedelta(hours=pt.CIRCUIT_COOLDOWN_H + 1))
ck(pt.circuit_open_readonly(NOW) is False,
   "K9 熔斷冷卻已過期 → dry 判定為已自癒（舊版只看錯誤數、會謊報熔斷中）")
pt.set_errors(pt.CIRCUIT_MAX)
pt._record_trip(NOW - timedelta(minutes=5))
ck(pt.circuit_open_readonly(NOW) is True, "K10 冷卻未到 → 仍判熔斷中")

print("\nFAILS =", FAILS)
sys.exit(1 if FAILS else 0)
PY
rc=$?
if [ "$rc" -eq 0 ]; then
  echo "===================="
  echo "✅ 滾動視窗 + 送出台帳測試全綠"
else
  echo "❌ 滾動視窗 + 送出台帳測試有失敗"
fi
exit "$rc"
