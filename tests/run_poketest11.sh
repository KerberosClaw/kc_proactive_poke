#!/usr/bin/env bash
# poketest11 — 事件決策模型（poke_event.py）閘門與共用骨架
# 純本地 mock：假 claude / 假 notify / 假事件檔；無網路、無真座標、不碰真 state dir。
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="$(pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

mkdir -p "$T/state" "$T/events"

# 假 claude：永遠想講話（閘門才是這支測試的主角）
cat > "$T/claude" <<'SH'
#!/bin/bash
echo "POKE: 測試訊息"
SH
chmod +x "$T/claude"

# 假 notify：記錄每次送出
cat > "$T/notify" <<'SH'
#!/bin/bash
echo "$*" >> "$(dirname "$0")/sent.txt"
SH
chmod +x "$T/notify"

# 假 claude（永遠不講話）
cat > "$T/claude_silent" <<'SH'
#!/bin/bash
echo "<<NO_POKE>>"
SH
chmod +x "$T/claude_silent"

export POKE_STATE_DIR="$T/state" POKE_EVENT_DIR="$T/events" \
       POKE_NOTIFY_CMD="$T/notify" CLAUDE_BIN="$T/claude" \
       POKE_CORPUS_CONFIG="" POKE_QUIET_START=0 POKE_QUIET_END=0
# 安靜時段關掉（start==end），結果才不會隨執行的時刻改變；E8 自己把安靜時段設成整天。

# 程式的日界固定在 UTC+8（poke_tick.TW），不看本機時區。檔名與計數要用同一個日期，
# 不能用 `date +%Y%m%d`：本機不在 UTC+8 時（例如 CI 跑在 UTC）會差一天。
twday() { python3 -c 'from datetime import datetime, timedelta, timezone; print(datetime.now(timezone(timedelta(hours=8))).strftime("%Y%m%d"))'; }

mkev() {   # mkev <kind> <name> <分鐘前> [dwell_s] [received_at 序號]
  python3 - "$@" <<'PY'
import json, os, sys
from datetime import datetime, timedelta, timezone
TW = timezone(timedelta(hours=8))
kind, name, ago = sys.argv[1], sys.argv[2], int(sys.argv[3])
dwell = int(sys.argv[4]) if len(sys.argv) > 4 else 0
seq = sys.argv[5] if len(sys.argv) > 5 else "1"
now = datetime.now(TW)
t = now - timedelta(minutes=ago)
ev = {"schema_version": 1,
      "received_at": (now - timedelta(seconds=int(seq))).isoformat(),
      "kind": kind, "name": name,
      "arrived_at": (t - timedelta(seconds=dwell)).isoformat(timespec="seconds"),
      "departed_at": t.isoformat(timespec="seconds") if kind == "departure" else None,
      "dwell_s": dwell or None, "visit_id": 1}
d = os.environ["POKE_EVENT_DIR"]
with open(os.path.join(d, "events_%s.jsonl" % now.strftime("%Y%m%d")), "a", encoding="utf-8") as f:
    f.write(json.dumps(ev, ensure_ascii=False) + "\n")
PY
}
# 只數真正的 poke：🔴/🟡 是告警，本來就該送、不算敲人
# 用兩個完整前綴、不用 `[🔴🟡]` 字元集：locale 不是 UTF-8 時字元集會逐 byte 比對，
# 這幾個 emoji 開頭的 byte 相同，正常的 poke 也會被當成告警濾掉。
sent_count() { if [ -f "$T/sent.txt" ]; then grep -v -e "^🔴" -e "^🟡" "$T/sent.txt" | wc -l | tr -d " "; else echo 0; fi; }
reset() { rm -rf "$T/sent.txt" "$T/events/"*.jsonl "$T/state"; mkdir -p "$T/state"; }

echo "== E1 沒有事件檔 → 不送 =="
reset; python3 poke_event.py
[ "$(sent_count)" = "0" ] || { echo "  ❌ 無事件竟然送了"; exit 1; }
echo "  ✅ 靜默"

echo "== E2 新鮮的到達事件 → 送出、且寫進共用 log（輪詢決策模型的帳吃得到）=="
reset; mkev arrival 公司 2
python3 poke_event.py
[ "$(sent_count)" = "1" ] || { echo "  ❌ 期望送 1 則，實得 $(sent_count)"; exit 1; }
grep -q "測試訊息" "$T/state/logs/pokes_"*.log || { echo "  ❌ 沒寫進共用 log"; exit 1; }
[ -s "$T/state/last_send_ts" ] || { echo "  ❌ 沒落共用 last_send（輪詢決策模型不會退讓）"; exit 1; }
[ "$(cat "$T/state/event_poke_count" | cut -f2)" = "1" ] || { echo "  ❌ 自己的計數沒加"; exit 1; }
echo "  ✅ 送出 + 共用 log + 共用 last_send + 自己的計數"

echo "== E3 過期事件（3 小時前）→ 不送，但水位仍推進 =="
reset; mkev arrival 公司 180
python3 poke_event.py
[ "$(sent_count)" = "0" ] || { echo "  ❌ 過期事件竟然送了"; exit 1; }
[ -s "$T/state/event_cursor" ] || { echo "  ❌ 水位沒推進（下次會重看同一則）"; exit 1; }
echo "  ✅ 吞掉且水位推進"

echo "== E4 同地點冷卻：同一個地方立刻再來一次 → 不送 =="
reset; mkev arrival 家 2; python3 poke_event.py
[ "$(sent_count)" = "1" ] || { echo "  ❌ 第一則沒送"; exit 1; }
rm -f "$T/state/last_event_send_ts"          # 排除「自己的間隔」這個變因，只驗同地點冷卻
mkev arrival 家 1 0 0
python3 poke_event.py
[ "$(sent_count)" = "1" ] || { echo "  ❌ 同地點冷卻沒擋住"; exit 1; }
echo "  ✅ 同地點被擋"

echo "== E4b 換一個地方 → 放行（冷卻只綁同地點）=="
mkev arrival 咖啡廳 1 0 0
python3 poke_event.py
[ "$(sent_count)" = "2" ] || { echo "  ❌ 不同地點被誤擋，實得 $(sent_count)"; exit 1; }
echo "  ✅ 不同地點放行"

echo "== E5 自己的每日額度用完 → 不送 =="
reset; printf '%s\t99' "$(twday)" > "$T/state/event_poke_count"
mkev arrival 公司 2; python3 poke_event.py
[ "$(sent_count)" = "0" ] || { echo "  ❌ 額度用完還送"; exit 1; }
echo "  ✅ 自己的額度擋住"

echo "== E6 共用總天花板已滿 → 不送（安全骨架共用）=="
reset; mkdir -p "$T/state/logs"
python3 - <<'PY'
import os, sys
from datetime import timedelta
sys.path.insert(0, os.getcwd())
import poke_tick as pt
now = pt.now_tw()
d = os.path.join(os.environ["POKE_STATE_DIR"], "logs"); os.makedirs(d, exist_ok=True)
# 全部留在 UTC+8 的今天：每則往前 1 秒，最早不早於今天 00:00。
# （舊寫法每則往前 5 分鐘排 40 則，凌晨 3 點多以前跑會有一段落到昨天，天花板沒滿、測試假紅。）
day_start = now.replace(hour=0, minute=0, second=0, microsecond=0)
lines = [max(now - timedelta(seconds=i), day_start).isoformat(timespec="seconds") + "\t舊訊息%d" % i
         for i in range(pt.DAILY_CEILING)]
open(os.path.join(d, "pokes_%s.log" % pt.today_str(now)), "w", encoding="utf-8").write("\n".join(lines) + "\n")
# 前置條件自檢：天花板真的滿了，這條才有在測東西
assert pt.sends_today(now)[0] >= pt.DAILY_CEILING, "前置條件不成立：每日總上限尚未填滿"
PY
mkev arrival 公司 2; python3 poke_event.py
[ "$(sent_count)" = "0" ] || { echo "  ❌ 天花板沒擋住"; exit 1; }
echo "  ✅ 共用天花板擋住"

echo "== E6b 🔴 短窗密度已滿 → 事件仍要送得出去（事件刻意不吃 burst_blocked）=="
# 心跳決策模型每 MIN_GAP_MIN 就想講一次，四小時的窗它自己就把 BURST_MAX 格填滿。事件若共用
# 同一個籃子就永遠排不到位子——實測 2026-07-30 18:14 之後整整四天沒送出過任何一則事件，
# 期間事件照常落檔、水位照常推進，每一則都停在那道閘門前、連模型都沒被叫過。
# 這條鎖住「事件不吃共用短窗密度」這個決定：把 burst_blocked 加回 poke_event.py 就會紅。
reset; mkdir -p "$T/state/logs"
python3 - <<'PY'
import os, sys
from datetime import datetime, timedelta, timezone
sys.path.insert(0, os.getcwd())
import poke_tick as pt
TW = timezone(timedelta(hours=8)); now = datetime.now(TW)
d = os.path.join(os.environ["POKE_STATE_DIR"], "logs"); os.makedirs(d, exist_ok=True)
# 剛好把短窗填滿（BURST_MAX 則全落在 BURST_WINDOW_H 內），但總量遠低於 DAILY_CEILING
step = (pt.BURST_WINDOW_H * 60) // (pt.BURST_MAX + 1)
lines = [(now - timedelta(minutes=step * (i + 1))).isoformat(timespec="seconds") + "\t心跳訊息%d" % i
         for i in range(pt.BURST_MAX)]
open(os.path.join(d, "pokes_%s.log" % now.strftime("%Y%m%d")), "w", encoding="utf-8").write("\n".join(lines) + "\n")
# 前置條件自檢：沒有這行，這條測試在「短窗其實沒滿」時會假綠
assert pt.burst_blocked(now) is True, "前置條件不成立：短窗密度應該是滿的"
assert pt.sends_today(now)[0] < pt.DAILY_CEILING, "前置條件不成立：不該同時撞到總天花板"
PY
mkev arrival 公司 2; python3 poke_event.py
[ "$(sent_count)" = "1" ] || { echo "  ❌ 短窗密度把事件擋掉了（burst_blocked 被加回來了？）"; exit 1; }
echo "  ✅ 短窗密度滿了，事件照樣送得出去"

echo "== E7 自己的最小間隔未到 → 不送 =="
reset; mkev arrival 公司 2; python3 poke_event.py
[ "$(sent_count)" = "1" ] || { echo "  ❌ 第一則沒送"; exit 1; }
mkev arrival 便利商店 1 0 0
python3 poke_event.py
[ "$(sent_count)" = "1" ] || { echo "  ❌ 最小間隔沒擋住"; exit 1; }
echo "  ✅ 自己的間隔擋住"

echo "== E8 安靜時段 → 不送（安全骨架，不可繞）=="
reset; mkev arrival 公司 2
POKE_QUIET_START=0 POKE_QUIET_END=24 python3 poke_event.py
[ "$(sent_count)" = "0" ] || { echo "  ❌ 安靜時段還送"; exit 1; }
echo "  ✅ 安靜時段擋住"

echo "== E9 🔴 環境帶金鑰 → 立刻中止（不變式自我防衛）=="
reset; mkev arrival 公司 2
set +e; WHEREBEAR_API_KEY=wb_should_not_be_here python3 poke_event.py; rc=$?; set -e
[ "$rc" = "3" ] || { echo "  ❌ 帶金鑰竟然沒中止（exit=$rc）"; exit 1; }
[ "$(sent_count)" = "0" ] || { echo "  ❌ 帶金鑰竟然還敲了人"; exit 1; }
grep -q "^🔴" "$T/sent.txt" || { echo "  ❌ 沒發 🔴 告警（無聲中止等於沒人知道）"; exit 1; }
echo "  ✅ exit 3 中止、未敲人、有發 🔴 告警"

echo "== E10 鎖被別人拿著 → 安靜離開（不排隊）=="
reset; mkev arrival 公司 2
python3 - <<'PY'
import fcntl, os, subprocess, sys
sys.path.insert(0, os.getcwd())
import poke_tick as pt
pt._ensure_state_dir()
lf = open(pt.LOCK_FILE, "w"); fcntl.flock(lf, fcntl.LOCK_EX | fcntl.LOCK_NB)
r = subprocess.run([sys.executable, "poke_event.py"], capture_output=True, text=True)
assert r.returncode == 0, r.returncode
fcntl.flock(lf, fcntl.LOCK_UN)
PY
[ "$(sent_count)" = "0" ] || { echo "  ❌ 搶不到鎖還送了"; exit 1; }
[ ! -s "$T/state/event_cursor" ] || { echo "  ❌ 搶不到鎖不該推水位（事件會被吞掉）"; exit 1; }
echo "  ✅ 安靜離開、水位未推進"

echo "== E11 決策模型說不用講 → 不送、但不算錯誤 =="
reset; mkev arrival 公司 2
CLAUDE_BIN="$T/claude_silent" python3 poke_event.py
[ "$(sent_count)" = "0" ] || { echo "  ❌ NO_POKE 竟然送了"; exit 1; }
[ "$(cat "$T/state/consecutive_errors" 2>/dev/null || echo 0)" = "0" ] || { echo "  ❌ NO_POKE 被當成錯誤"; exit 1; }
echo "  ✅ 靜默且不計錯"

echo "== E12 離開事件帶停留時長進提問 =="
reset
python3 - <<'PY'
import os, sys
from datetime import datetime, timedelta, timezone
sys.path.insert(0, os.getcwd())
import poke_event as pe, poke_tick as pt
TW = timezone(timedelta(hours=8)); now = datetime.now(TW)
ev = {"schema_version": 1, "received_at": now.isoformat(timespec="seconds"), "kind": "departure",
      "name": "公司", "arrived_at": (now - timedelta(hours=10)).isoformat(timespec="seconds"),
      "departed_at": (now - timedelta(minutes=3)).isoformat(timespec="seconds"),
      "dwell_s": 36000, "visit_id": 9}
p = pe.build_event_prompt(ev, now, 2, ["先前訊息"], [], "")
assert "剛離開" in p and "公司" in p, p[:300]
assert "10 小時 0 分" in p, p[:300]
assert "別報時" in p, "缺少「別當打卡機」的框界"
print("  ✅ 提問含地點/停留時長/框界")
PY

echo "== E13 畸形事件行（壞 JSON / 舊 schema / 缺欄位）→ 跳過不炸 =="
reset
printf 'not json\n{"schema_version":99,"kind":"arrival","name":"X","received_at":"2026-07-25T10:00:00+08:00"}\n{"schema_version":1,"kind":"bogus","name":"Y","received_at":"2026-07-25T10:00:00+08:00"}\n' \
  > "$T/events/events_$(twday).jsonl"
python3 poke_event.py
[ "$(sent_count)" = "0" ] || { echo "  ❌ 畸形事件竟然觸發送出"; exit 1; }
echo "  ✅ 畸形行全跳過、未崩潰"

echo
echo "poketest11 全綠 ✅"
