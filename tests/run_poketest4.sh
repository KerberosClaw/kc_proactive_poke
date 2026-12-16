#!/usr/bin/env bash
set -e
T="$(mktemp -d)"
rm -rf "$T"; mkdir -p "$T/proj" "$T/state" "$T/bin"
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
printf '{"type":"assistant","isSidechain":false,"timestamp":"2026-07-19T10:00:05.000Z","message":{"role":"assistant","content":[{"type":"text","text":"hi"}]}}\n' > "$T/proj/s.jsonl"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > "$ARGCAP"\necho "POKE: 在幹嘛啦"\n' > "$T/bin/claude_argcap"
printf '#!/usr/bin/env bash\necho "<<NO_POKE>>"\n' > "$T/bin/claude_skip"
printf '#!/usr/bin/env bash\necho "POKE: 在幹嘛啦"\n' > "$T/bin/claude_poke"
printf '#!/usr/bin/env bash\necho "$1|$2" >> "$NOTIFYLOG"\nexit 0\n' > "$T/bin/notify_ok"
printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/notify_fail"
# 假的 launchctl（C6 會跑 uninstall.sh）：uninstall 停排程用的是固定 label 與目前使用者的
# 登入網域，跟 $HOME 無關。沒有這支替身，測試會把本機已安裝、正在跑的 job 停掉，
# 而且那行錯誤被吞掉，測試照樣全綠。
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/launchctl"
chmod +x "$T/bin/"*
export PERSONA_PROJECT_DIR="$T/proj" POKE_STATE_DIR="$T/state" POKE_SYSTEM_PROMPT="$SRC/poke_system_prompt.md" \
       POKE_QUIET_START=0 POKE_QUIET_END=0 POKE_CLAUDE_CWD="$T"

echo "== C1 env 格式錯不炸（POKE_QUIET_START=bad → import OK、用預設 3）=="
POKE_QUIET_START=bad python3 -c "import sys;sys.path.insert(0,'$SRC');import poke_tick as p;assert p.QUIET_START_H==3;print('  ✅ 壞 env fallback 預設、import 不炸')"

echo "== C2 gate 禁工具（run_claude cmd 帶 --tools '' 全禁 + --strict-mcp-config + --permission-mode）=="
NOTIFYLOG="$T/state/k.txt" ARGCAP="$T/argcap.txt" POKE_NOTIFY_CMD="$T/bin/notify_ok" CLAUDE_BIN="$T/bin/claude_argcap" python3 "$SRC/poke_tick.py"
grep -q -- '--tools' "$T/argcap.txt" && grep -q -- '--strict-mcp-config' "$T/argcap.txt" && grep -q -- '--permission-mode' "$T/argcap.txt" && echo "  ✅ cmd 帶 --tools/--strict-mcp-config/--permission-mode" || { echo "  ❌"; cat "$T/argcap.txt"; exit 1; }

echo "== C3 parse_gate 收緊：引號/程式碼框包住 → drop；裸 POKE: → 送 =="
python3 -c "
import sys;sys.path.insert(0,'$SRC');import poke_tick as p
assert p.parse_gate('POKE: hi')=='hi'
assert p.parse_gate('\"POKE: hi\"') is None, '引號包住應 drop'
assert p.parse_gate('\`\`\`\nPOKE: hi\n\`\`\`') is None, '程式碼框應 drop'
assert p.parse_gate('讓我想想 POKE: hi') is None, '前言應 drop'
print('  ✅ 只認裸開頭 POKE:、包裝一律 drop')
"

echo "== C4 at-most-once：送前先落 last_send 標記 → 送失敗也不會下一 tick 重送 =="
rm -rf "$T/state"; mkdir -p "$T/state"
NOTIFYLOG=/dev/null ARGCAP=/dev/null POKE_NOTIFY_CMD="$T/bin/notify_fail" CLAUDE_BIN="$T/bin/claude_poke" python3 "$SRC/poke_tick.py"
[ -f "$T/state/last_send_ts" ] || { echo "  ❌ 送前沒落標記"; exit 1; }
e1=$(cat "$T/state/consecutive_errors")
NOTIFYLOG=/dev/null ARGCAP=/dev/null POKE_NOTIFY_CMD="$T/bin/notify_fail" CLAUDE_BIN="$T/bin/claude_poke" python3 "$SRC/poke_tick.py"
e2=$(cat "$T/state/consecutive_errors")
[ "$e1" = "1" ] && [ "$e2" = "1" ] && echo "  ✅ 標記先落→第二 tick 被 min-gap 擋（errors 沒再+1，沒重試送真人）" || { echo "  ❌ e1=$e1 e2=$e2"; exit 1; }

echo "== C5 floor watchdog：首跑 11h 前、從未送 → 🟡 一次、當天去重（dedup 在 \$HOME）=="
mkdir -p "$T/fh5" "$T/st5"
HOME="$T/fh5" POKE_STATE_DIR="$T/st5" python3 -c "import sys;sys.path.insert(0,'$SRC');import poke_tick as p;from datetime import timedelta;p._write(p.FIRST_RUN_FILE,(p.now_tw()-timedelta(hours=11)).isoformat())"
run5(){ HOME="$T/fh5" POKE_STATE_DIR="$T/st5" NOTIFYLOG="$T/wd.txt" POKE_NOTIFY_CMD="$T/bin/notify_ok" POKE_QUIET_START=0 POKE_QUIET_END=0 CLAUDE_BIN="$T/bin/claude_skip" python3 "$SRC/poke_tick.py"; }
run5
grep -q '🟡' "$T/wd.txt" && [ -f "$T/fh5/.persona_poke_floor_alert" ] && echo "  ✅ 🟡 觸發 + dedup 記在 \$HOME" || { echo "  ❌ 沒觸發"; cat "$T/wd.txt" 2>/dev/null; exit 1; }
run5
[ "$(grep -c '🟡' "$T/wd.txt")" = "1" ] && echo "  ✅ 當天不重複 🟡" || { echo "  ❌ 重複 alert"; exit 1; }

echo "== C6 PURGE_STATE 廣域路徑 guard：state dir 不含 persona_poke → 拒刪 =="
mkdir -p "$T/danger_dir"
if HOME="$T" PATH="$T/bin:$PATH" POKE_STATE_DIR="$T/danger_dir" PURGE_STATE=1 PERSONA_SETTINGS="" bash "$SRC/uninstall.sh" >/dev/null 2>&1; then
  echo "  ❌ 不該 exit 0（應因拒刪而 FAILED）"; exit 1
fi
[ -d "$T/danger_dir" ] && echo "  ✅ 拒絕 rm -rf 非 persona_poke 路徑、目錄還在" || { echo "  ❌ 被誤刪！"; exit 1; }
echo; echo "🎉 v4（C1–C6）全通過"
