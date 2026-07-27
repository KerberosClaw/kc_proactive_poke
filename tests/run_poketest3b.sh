#!/usr/bin/env bash
set -e
T="$(mktemp -d)"
rm -rf "$T"; mkdir -p "$T/proj" "$T/bin" "$T/fakehome"
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
printf '{"type":"assistant","isSidechain":false,"timestamp":"2026-07-19T10:00:05.000Z","message":{"role":"assistant","content":[{"type":"text","text":"hi"}]}}\n' > "$T/proj/s.jsonl"
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/notify_ok"
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/claude"
# 有狀態的 launchctl shim：load 設旗、bootout/remove/unload 清旗、list 依旗回報
cat > "$T/bin/launchctl" <<'SH'
#!/usr/bin/env bash
F="$LCFLAG"
case "$1" in
  load) : > "$F" ;;
  unload|remove) rm -f "$F" ;;
  bootout) rm -f "$F" ;;
  list) [ -f "$F" ] && echo "- 0 local.proactive-poke" || true ;;
esac
exit 0
SH
chmod +x "$T/bin/"*
export LCFLAG="$T/lc.flag"
cat > "$T/settings.json" <<'JSON'
{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"echo UNRELATED"}]}],"PreToolUse":[{"hooks":[{"type":"command","command":"echo PRETOOL"}]}]}}
JSON
run_install(){ HOME="$T/fakehome" PATH="$T/bin:$PATH" INSTALL_DIR="$SRC" LCFLAG="$T/lc.flag" \
  CLAUDE_BIN="$T/bin/claude" POKE_NOTIFY_CMD="$T/bin/notify_ok" PERSONA_PROJECT_DIR="$T/proj" \
  PERSONA_SETTINGS="$T/settings.json" POKE_STATE_DIR="$T/fakehome/.claude/persona_poke" \
  POKE_CLAUDE_CWD="$T" bash "$SRC/install.sh" >/dev/null; }

echo "== install x2（冪等）=="
run_install; run_install
plutil -lint "$T/fakehome/Library/LaunchAgents/local.proactive-poke.plist" >/dev/null && echo "  ✅ plist 合法"
python3 -c "
import json;d=json.load(open('$T/settings.json'))
ups=[h['command'] for g in d['hooks']['UserPromptSubmit'] for h in g['hooks']]
n=sum('inbound_sync_hook.py' in c for c in ups)
assert n==1,f'冪等失敗 n={n}'
assert any('POKE_STATE_DIR' in c and 'inbound_sync_hook.py' in c for c in ups),'hook 命令應帶 POKE_STATE_DIR'
print('  ✅ 冪等（1 筆）+ hook 命令帶 POKE_STATE_DIR')
"
echo "== uninstall（乾淨 exit 0 + 精準移除 + 保留他人 hook）=="
HOME="$T/fakehome" PATH="$T/bin:$PATH" INSTALL_DIR="$SRC" LCFLAG="$T/lc.flag" PERSONA_SETTINGS="$T/settings.json" \
  POKE_STATE_DIR="$T/fakehome/.claude/persona_poke" bash "$SRC/uninstall.sh" >/dev/null && echo "  ✅ uninstall exit 0（job 已停）"
python3 -c "
import json;d=json.load(open('$T/settings.json'))
ups=[h['command'] for g in d.get('hooks',{}).get('UserPromptSubmit',[]) for h in g.get('hooks',[])]
pre=[h['command'] for g in d.get('hooks',{}).get('PreToolUse',[]) for h in g.get('hooks',[])]
assert not any('inbound_sync_hook.py' in c for c in ups),'ours 應移除'
assert any('UNRELATED' in c for c in ups) and any('PRETOOL' in c for c in pre),'他人 hook 應留'
print('  ✅ 只移除我方、UNRELATED+PreToolUse 完好')
"
ls "$T/settings.json".pokebak.* >/dev/null 2>&1 && echo "  ❌ pokebak 沒清" || echo "  ✅ .pokebak 已清"

echo "== b1：PERSONA_SETTINGS 給了但缺 inbound_sync_hook.py → install 中止（不註冊會阻斷主 persona 的壞 hook）=="
PART="$T/partial"; mkdir -p "$PART"
cp "$SRC/poke_tick.py" "$SRC/poke_system_prompt.md" "$SRC/proactive-poke.plist" "$SRC/poke_corpus.py" "$SRC/poke_io.py" "$SRC/persona_corpus.py" "$PART/"
cp -R "$SRC/poke_sources" "$PART/"
# 故意不 cp inbound_sync_hook.py
if HOME="$T/fakehome" PATH="$T/bin:$PATH" INSTALL_DIR="$PART" LCFLAG="$T/lc.flag" \
   CLAUDE_BIN="$T/bin/claude" POKE_NOTIFY_CMD="$T/bin/notify_ok" PERSONA_PROJECT_DIR="$T/proj" \
   PERSONA_SETTINGS="$T/settings.json" POKE_STATE_DIR="$T/fakehome/.claude/persona_poke" \
   POKE_CLAUDE_CWD="$T" bash "$SRC/install.sh" >/dev/null 2>&1; then
  echo "  ❌ b1：缺 hook 卻 install 成功"; exit 1
else
  echo "  ✅ b1：缺 inbound_sync_hook.py + PERSONA_SETTINGS → 中止"
fi

echo "== b2：重裝警告丟棄手動加的 env =="
run_install                                        # 重建 plist（fresh）
PL="$T/fakehome/Library/LaunchAgents/local.proactive-poke.plist"
plutil -insert EnvironmentVariables.POKE_MIN_GAP_MIN -string "120" "$PL"
warn="$(HOME="$T/fakehome" PATH="$T/bin:$PATH" INSTALL_DIR="$SRC" LCFLAG="$T/lc.flag" \
  CLAUDE_BIN="$T/bin/claude" POKE_NOTIFY_CMD="$T/bin/notify_ok" PERSONA_PROJECT_DIR="$T/proj" \
  PERSONA_SETTINGS="$T/settings.json" POKE_STATE_DIR="$T/fakehome/.claude/persona_poke" \
  POKE_CLAUDE_CWD="$T" bash "$SRC/install.sh" 2>&1 >/dev/null)"
echo "$warn" | grep -q "POKE_MIN_GAP_MIN" && echo "  ✅ b2：重裝警告列出將丟棄的 POKE_MIN_GAP_MIN" || { echo "  ❌ b2：沒警告丟棄的 env"; exit 1; }

echo "== b7：poke_tick 重建 state dir → 0700 =="
SD="$T/fakehome/.claude/persona_poke_b7"
HOME="$T/fakehome" POKE_STATE_DIR="$SD" python3 -c "
import os, sys, stat; sys.path.insert(0, '$SRC')
import poke_tick as p
p._ensure_state_dir()
m = stat.S_IMODE(os.stat('$SD').st_mode)
assert m == 0o700, oct(m)
print('  ✅ b7：重建 state dir 權限 0700')
"

echo "== R3-P1：inbound hook 檔消失 → 註冊命令 fail-open（exit 0、不阻斷主 persona）=="
run_install                                        # 確保 hook 以新格式(test -f || exit 0)註冊
HOOKCMD="$(python3 -c "
import json
d=json.load(open('$T/settings.json'))
print(next(h['command'] for g in d['hooks']['UserPromptSubmit'] for h in g['hooks'] if 'inbound_sync_hook.py' in h.get('command','')))
")"
case "$HOOKCMD" in test\ -f*) : ;; *) echo "  ❌ R3-P1：hook 命令未帶 fail-open 前綴"; exit 1 ;; esac
MISSCMD="$(printf '%s' "$HOOKCMD" | sed "s#$SRC/inbound_sync_hook.py#/nonexistent/inbound_sync_hook.py#g")"
sh -c "$MISSCMD" </dev/null >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] && echo "  ✅ R3-P1：hook 檔不存在 → exit 0（fail-open、不擋主 persona）" || { echo "  ❌ R3-P1：hook 缺失 exit=$rc（會阻斷主 persona）"; exit 1; }

echo "== R3-P2：相對 INSTALL_DIR → plist 嵌絕對路徑（不會 launchd fork 靜默失敗）=="
REL="reldir_test"; mkdir -p "$T/$REL"
cp "$SRC/poke_tick.py" "$SRC/poke_system_prompt.md" "$SRC/proactive-poke.plist" "$SRC/poke_corpus.py" "$SRC/poke_io.py" "$SRC/persona_corpus.py" "$SRC/inbound_sync_hook.py" "$T/$REL/"
cp -R "$SRC/poke_sources" "$T/$REL/"
( cd "$T" && HOME="$T/fakehome" PATH="$T/bin:$PATH" INSTALL_DIR="$REL" LCFLAG="$T/lc.flag" \
  CLAUDE_BIN="$T/bin/claude" POKE_NOTIFY_CMD="$T/bin/notify_ok" PERSONA_PROJECT_DIR="$T/proj" \
  POKE_STATE_DIR="$T/fakehome/.claude/persona_poke" POKE_CLAUDE_CWD="$T" bash "$SRC/install.sh" >/dev/null 2>&1 )
PL="$T/fakehome/Library/LaunchAgents/local.proactive-poke.plist"
grep -qE "<string>/[^<]*reldir_test/poke_tick.py</string>" "$PL" \
  && echo "  ✅ R3-P2：相對 INSTALL_DIR canonicalize 成絕對路徑" \
  || { echo "  ❌ R3-P2：plist 嵌了相對路徑"; grep poke_tick.py "$PL"; exit 1; }

echo "== R3-R4：語法壞的 poke_tick.py → install 中止（不裝 crash-loop 排程器）=="
PART2="$T/partial2"; mkdir -p "$PART2"
cp "$SRC/poke_system_prompt.md" "$SRC/proactive-poke.plist" "$SRC/poke_corpus.py" "$SRC/poke_io.py" "$SRC/persona_corpus.py" "$SRC/inbound_sync_hook.py" "$PART2/"
cp -R "$SRC/poke_sources" "$PART2/"
printf 'def broken(\n' > "$PART2/poke_tick.py"       # 語法壞（模擬 rsync 截斷）
if HOME="$T/fakehome" PATH="$T/bin:$PATH" INSTALL_DIR="$PART2" LCFLAG="$T/lc.flag" \
   CLAUDE_BIN="$T/bin/claude" POKE_NOTIFY_CMD="$T/bin/notify_ok" PERSONA_PROJECT_DIR="$T/proj" \
   POKE_STATE_DIR="$T/fakehome/.claude/persona_poke" POKE_CLAUDE_CWD="$T" bash "$SRC/install.sh" >/dev/null 2>&1; then
  echo "  ❌ R3-R4：語法壞卻 install 成功"; exit 1
else
  echo "  ✅ R3-R4：語法壞的 poke_tick.py → install 中止"
fi

echo "== R4-P3：hook 命令 interpreter 缺也 fail-open（前綴含 command -v）=="
run_install
HOOKCMD2="$(python3 -c "import json;d=json.load(open('$T/settings.json'));print(next(h['command'] for g in d['hooks']['UserPromptSubmit'] for h in g['hooks'] if 'inbound_sync_hook.py' in h.get('command','')))")"
echo "$HOOKCMD2" | grep -q "command -v" || { echo "  ❌ R4-P3：hook 命令未含 interpreter guard"; exit 1; }
sh -c "test -f /etc/hosts && command -v /nonexistent/python3 >/dev/null 2>&1 || exit 0; /nonexistent/python3 x" </dev/null >/dev/null 2>&1
[ $? = 0 ] && echo "  ✅ R4-P3：interpreter 缺 → command -v 擋下、exit 0（不阻斷主 persona）" || { echo "  ❌ R4-P3：interpreter 缺沒 fail-open"; exit 1; }

echo "== R4-P1a：相對/裸 POKE_NOTIFY_CMD → plist 嵌絕對路徑（launchd cwd=$HOME 才找得到）=="
( cd "$T/bin" && HOME="$T/fakehome" PATH="$T/bin:$PATH" INSTALL_DIR="$SRC" LCFLAG="$T/lc.flag" \
  CLAUDE_BIN="$T/bin/claude" POKE_NOTIFY_CMD="notify_ok" PERSONA_PROJECT_DIR="$T/proj" \
  POKE_STATE_DIR="$T/fakehome/.claude/persona_poke" POKE_CLAUDE_CWD="$T" bash "$SRC/install.sh" >/dev/null 2>&1 )
PLK="$T/fakehome/Library/LaunchAgents/local.proactive-poke.plist"
grep -A1 '>POKE_NOTIFY_CMD<' "$PLK" | grep -qE "<string>/[^<]*notify_ok</string>" \
  && echo "  ✅ R4-P1a：裸 POKE_NOTIFY_CMD 解成絕對路徑進 plist" || { echo "  ❌ R4-P1a"; grep -A1 '>POKE_NOTIFY_CMD<' "$PLK"; exit 1; }

echo "== R4-P1b：重裝但舊 plist 備份失敗 → die、不誤刪現有安裝 =="
run_install
PLB="$T/fakehome/Library/LaunchAgents/local.proactive-poke.plist"
chmod 000 "$PLB"                                    # 讓備份 cp 讀不了（模擬備份失敗）
if HOME="$T/fakehome" PATH="$T/bin:$PATH" INSTALL_DIR="$SRC" LCFLAG="$T/lc.flag" \
   CLAUDE_BIN="$T/bin/claude" POKE_NOTIFY_CMD="$T/bin/notify_ok" PERSONA_PROJECT_DIR="$T/proj" \
   POKE_STATE_DIR="$T/fakehome/.claude/persona_poke" POKE_CLAUDE_CWD="$T" bash "$SRC/install.sh" >/dev/null 2>&1; then
  chmod 644 "$PLB" 2>/dev/null; echo "  ❌ R4-P1b：備份失敗卻沒 die"; exit 1
else
  chmod 644 "$PLB" 2>/dev/null
  [ -f "$PLB" ] && echo "  ✅ R4-P1b：備份失敗→die、原 plist 仍在" || { echo "  ❌ R4-P1b：原 plist 被誤刪"; exit 1; }
fi

echo "== R5-P1：POKE_NOTIFY_CMD 指向目錄 → die（不裝成 runtime PermissionError 永久靜默）=="
mkdir -p "$T/notdir"
if HOME="$T/fakehome" PATH="$T/bin:$PATH" INSTALL_DIR="$SRC" LCFLAG="$T/lc.flag" \
   CLAUDE_BIN="$T/bin/claude" POKE_NOTIFY_CMD="$T/notdir" PERSONA_PROJECT_DIR="$T/proj" \
   POKE_STATE_DIR="$T/fakehome/.claude/persona_poke" POKE_CLAUDE_CWD="$T" bash "$SRC/install.sh" >/dev/null 2>&1; then
  echo "  ❌ R5-P1：POKE_NOTIFY_CMD 目錄卻裝成功"; exit 1
else
  echo "  ✅ R5-P1：POKE_NOTIFY_CMD 指向目錄→die"
fi

echo "== R5-P2：相對 PERSONA_PROJECT_DIR → plist 嵌絕對路徑 =="
mkdir -p "$T/relproj"; : > "$T/relproj/s.jsonl"
( cd "$T" && HOME="$T/fakehome" PATH="$T/bin:$PATH" INSTALL_DIR="$SRC" LCFLAG="$T/lc.flag" \
  CLAUDE_BIN="$T/bin/claude" POKE_NOTIFY_CMD="$T/bin/notify_ok" PERSONA_PROJECT_DIR="relproj" \
  POKE_STATE_DIR="$T/fakehome/.claude/persona_poke" POKE_CLAUDE_CWD="$T" bash "$SRC/install.sh" >/dev/null 2>&1 )
PLP="$T/fakehome/Library/LaunchAgents/local.proactive-poke.plist"
grep -A1 '>PERSONA_PROJECT_DIR<' "$PLP" | grep -qE "<string>/[^<]*relproj</string>" \
  && echo "  ✅ R5-P2：相對 PROJECT_DIR canonicalize 成絕對路徑" || { echo "  ❌ R5-P2"; grep -A1 '>PERSONA_PROJECT_DIR<' "$PLP"; exit 1; }

echo; echo "🎉 v3b + R2/R3/R4/R5 deploy（含 POKE_NOTIFY_CMD 目錄 die / 相對路徑 canon）全通過"
