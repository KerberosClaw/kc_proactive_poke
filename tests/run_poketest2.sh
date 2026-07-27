#!/usr/bin/env bash
set -e
T="$(mktemp -d)"
rm -rf "$T"; mkdir -p "$T/proj" "$T/state" "$T/bin"
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cat > "$T/proj/session.jsonl" <<'JSONL'
{"type":"user","isSidechain":false,"timestamp":"2026-07-19T10:00:00.000Z","message":{"role":"user","content":"欸熊 東京那批圖生完了嗎"}}
{"type":"assistant","isSidechain":false,"timestamp":"2026-07-19T10:00:05.000Z","message":{"role":"assistant","content":[{"type":"thinking","text":"x"},{"type":"text","text":"D1 生完了、D2 還在跑"}]}}
{"type":"user","isSidechain":true,"timestamp":"2026-07-19T10:00:08.000Z","message":{"role":"user","content":"subagent noise"}}
JSONL
printf '#!/usr/bin/env bash\necho "POKE: 在幹嘛啦，那條線收尾沒？"\n' > "$T/bin/claude_poke"
printf '#!/usr/bin/env bash\necho "<<NO_POKE>>"\n' > "$T/bin/claude_skip"
printf '#!/usr/bin/env bash\necho "在幹嘛啦 我忘了寫 marker"\n' > "$T/bin/claude_nomarker"
printf '#!/usr/bin/env bash\nprintf "POKE: "; head -c 600 </dev/zero | tr "\\0" "x"; echo\n' > "$T/bin/claude_runaway"
printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/claude_fail"
printf '#!/usr/bin/env bash\necho "$1 | $2" >> "$KCLOG"\nexit 0\n' > "$T/bin/notify_ok"
chmod +x "$T/bin/"*
export PERSONA_PROJECT_DIR="$T/proj" POKE_STATE_DIR="$T/state" \
       POKE_SYSTEM_PROMPT="$SRC/poke_system_prompt.md" POKE_NOTIFY_CMD="$T/bin/notify_ok" \
       KCLOG="$T/state/sent.txt" POKE_QUIET_START=0 POKE_QUIET_END=0

reset(){ rm -rf "$T/state"; mkdir -p "$T/state"; }

echo "== T1 有 POKE: marker → 送 + log =="
CLAUDE_BIN="$T/bin/claude_poke" python3 "$SRC/poke_tick.py"
grep -q "🐻 | 在幹嘛啦" "$T/state/sent.txt" && grep -q "收尾沒" "$T/state/logs/"pokes_*.log && echo "  ✅ 送出+log" || { echo "  ❌"; exit 1; }

echo "== T2 fail-safe：無 marker → 不送 =="
reset; CLAUDE_BIN="$T/bin/claude_nomarker" python3 "$SRC/poke_tick.py"
[ ! -f "$T/state/sent.txt" ] && echo "  ✅ 沒 marker、fail-safe 不送" || { echo "  ❌ 不該送"; cat "$T/state/sent.txt"; exit 1; }

echo "== T3 哨兵 <<NO_POKE>> → 不送、熔斷歸零 =="
reset; CLAUDE_BIN="$T/bin/claude_skip" python3 "$SRC/poke_tick.py"
[ ! -f "$T/state/sent.txt" ] && echo "  ✅ 哨兵不送" || { echo "  ❌"; exit 1; }

echo "== T4 爆字數(>300) → 丟不送 =="
reset; CLAUDE_BIN="$T/bin/claude_runaway" python3 "$SRC/poke_tick.py"
[ ! -f "$T/state/sent.txt" ] && echo "  ✅ 失控長度丟棄" || { echo "  ❌ 不該送"; exit 1; }

echo "== T5 pacing：剛敲過再跑 → skip =="
reset; CLAUDE_BIN="$T/bin/claude_poke" python3 "$SRC/poke_tick.py"; n1=$(wc -l <"$T/state/sent.txt")
CLAUDE_BIN="$T/bin/claude_poke" python3 "$SRC/poke_tick.py"; n2=$(wc -l <"$T/state/sent.txt")
[ "$n1" = "$n2" ] && echo "  ✅ min-gap skip" || { echo "  ❌"; exit 1; }

echo "== T6 熔斷：claude 連續失敗 5 次 → 第5次 🔴 alert + trip file =="
reset; for i in 1 2 3 4 5; do CLAUDE_BIN="$T/bin/claude_fail" python3 "$SRC/poke_tick.py"; done
errs=$(cat "$T/state/consecutive_errors"); echo "  consecutive_errors=$errs"
[ "$errs" = "5" ] && [ -f "$T/state/circuit_tripped_at" ] && grep -q "🔴" "$T/state/sent.txt" && echo "  ✅ 熔斷+紅燈+trip 檔" || { echo "  ❌"; cat "$T/state/sent.txt" 2>/dev/null; exit 1; }

echo "== T7 熔斷後第6次 → 直接 skip（不再叫 claude / 不再 alert）=="
before=$(wc -l <"$T/state/sent.txt")
CLAUDE_BIN="$T/bin/claude_poke" python3 "$SRC/poke_tick.py"
after=$(wc -l <"$T/state/sent.txt")
[ "$before" = "$after" ] && echo "  ✅ 熔斷中、跳過（沒送、沒重複 alert）" || { echo "  ❌ 熔斷中不該動作"; exit 1; }

echo "== T8 inbound hook：POKE_SELF_CALL=1 → no-op（不注入）=="
reset; mkdir -p "$T/state/logs"
printf '# h\ncount: 1\n---\n2026-07-19T10:30:00+08:00\t在幹嘛啦\n' > "$T/state/logs/pokes_$(TZ=Asia/Taipei date +%Y%m%d).log"
out=$(echo '{"transcript_path":"/nonexistent","prompt":"hi"}' | POKE_STATE_DIR="$T/state" POKE_SELF_CALL=1 python3 "$SRC/inbound_sync_hook.py")
[ -z "$out" ] && echo "  ✅ 自呼叫 no-op、零輸出" || { echo "  ❌ 不該注入: $out"; exit 1; }

echo "== T9 inbound hook：正常 → 注入 additionalContext =="
out=$(echo '{"transcript_path":"/nonexistent","prompt":"在忙"}' | POKE_STATE_DIR="$T/state" python3 "$SRC/inbound_sync_hook.py")
echo "$out" | python3 -c "import json,sys; d=json.load(sys.stdin); assert '在幹嘛啦' in d['hookSpecificOutput']['additionalContext']; print('  ✅ 有注入')"

echo; echo "🎉 T1–T9 全通過"
