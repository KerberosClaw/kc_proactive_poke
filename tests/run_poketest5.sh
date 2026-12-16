#!/usr/bin/env bash
set -e
T="$(mktemp -d)"
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$T/bin" "$T/proj9"
printf '#!/usr/bin/env bash\necho "$1|$2" >> "$NOTIFYLOG"\nexit 0\n' > "$T/bin/notify_ok"
printf '#!/usr/bin/env bash\necho "<<NO_POKE>>"\n' > "$T/bin/claude_skip"
# 假的 launchctl（C13 會跑 uninstall.sh）：理由同 run_poketest4.sh 的 C6，
# 沒有它，測試會停掉本機已安裝、正在跑的 job。
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/launchctl"
chmod +x "$T/bin/"*

echo "== C7 read_tail 只讀檔尾（>1MB 檔、early 排除、recent 保留）=="
python3 -c "
import sys;sys.path.insert(0,'$SRC');import poke_tick as p
from pathlib import Path
early='{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"EARLYMARKER\"}}\n'
pad='{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"'+('x'*200)+'\"}}\n'
recent='{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"RECENTOK\"}]}}\n'
f=Path('$T/big.jsonl'); size=0
with open(f,'w') as fh:
    fh.write(early); size+=len(early.encode())
    while size<1300000: fh.write(pad); size+=len(pad.encode())
    fh.write(recent)
texts=[x[1] for x in p.read_tail(f,30)]
assert 'RECENTOK' in texts and 'EARLYMARKER' not in texts, texts[:2]
print('  ✅ 只讀檔尾（early>1MB 前被排除、recent 保留）')
"
echo "== C8 parse_gate 只取第一行 + 大小寫敏感 + 去控制字元 =="
python3 -c "
import sys;sys.path.insert(0,'$SRC');import poke_tick as p
assert p.parse_gate('POKE: hi\n其實我不確定<<NO_POKE>>\n(理由)')=='hi'
assert p.parse_gate('Poke: hi') is None and p.parse_gate('poke: hi') is None
assert p.parse_gate('POKE: a\x07b\x00c')=='abc'
assert p.parse_gate('POKE: 在幹嘛啦')=='在幹嘛啦'
print('  ✅ 第一行/大小寫敏感/去控制字元')
"
echo "== C9 latest_transcript 取最新（內文 gate 過濾已移除、改靠專用 cwd + install guard 防撞）=="
printf '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"older"}]}}\n' > "$T/proj9/older.jsonl"
printf '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"newer"}]}}\n' > "$T/proj9/newer.jsonl"
touch "$T/proj9/older.jsonl"; sleep 1; touch "$T/proj9/newer.jsonl"
PERSONA_PROJECT_DIR="$T/proj9" python3 -c "import sys;sys.path.insert(0,'$SRC');import poke_tick as p;lt=p.latest_transcript();assert lt and lt.name=='newer.jsonl',lt;print('  ✅ 取最新（不再內文過濾、避免誤傷含該句的真對話）')"

# ---- install 基建（隔離 T2、fake HOME + shim launchctl）供 C15–C17 ----
T2="$(mktemp -d)"; mkdir -p "$T2/fh" "$T2/bin" "$T2/proj" "$T2/gc"; echo '{}' > "$T2/proj/x.jsonl"
printf '#!/usr/bin/env bash\nexit 0\n' > "$T2/bin/claude"; printf '#!/usr/bin/env bash\nexit 0\n' > "$T2/bin/kc"
cat > "$T2/bin/launchctl" <<'SH'
#!/usr/bin/env bash
F="$LCFLAG"; case "$1" in load): > "$F";; unload|remove|bootout) rm -f "$F";; list) [ -f "$F" ] && echo "- 0 local.proactive-poke" || true;; esac; exit 0
SH
chmod +x "$T2/bin/"*
inst(){ HOME="$T2/fh" PATH="$T2/bin:$PATH" INSTALL_DIR="$SRC" LCFLAG="$T2/lc" CLAUDE_BIN="$T2/bin/claude" POKE_NOTIFY_CMD="$T2/bin/kc" PERSONA_PROJECT_DIR="$1" PERSONA_SETTINGS="$2" POKE_STATE_DIR="$3" POKE_CLAUDE_CWD="$4" bash "$SRC/install.sh"; }

echo "== C15 install collision guard：gate cwd 編碼 == persona project basename → die =="
gc_real=$(cd "$T2/gc" && pwd -P); enc=$(printf '%s' "$gc_real" | sed 's#[/._]#-#g'); mkdir -p "$T2/pd/$enc"; echo '{}' > "$T2/pd/$enc/x.jsonl"
if inst "$T2/pd/$enc" "" "$T2/st15" "$T2/gc" >/dev/null 2>&1; then echo "  ❌ 撞名應 die"; rm -rf "$T2"; exit 1; else echo "  ✅ 撞名→die（擋 gate 污染 pin）"; fi

echo "== C16 install 跨參數冪等：換 POKE_STATE_DIR 重裝 → hook cmd 更新成新 state（仍單一）=="
echo '{}' > "$T2/s16.json"
inst "$T2/proj" "$T2/s16.json" "$T2/stA" "$T2/gc" >/dev/null
inst "$T2/proj" "$T2/s16.json" "$T2/stB" "$T2/gc" >/dev/null
python3 -c "
import json;d=json.load(open('$T2/s16.json'))
h=[x['command'] for g in d['hooks']['UserPromptSubmit'] for x in g['hooks'] if 'inbound_sync_hook.py' in x['command']]
assert len(h)==1 and '$T2/stB' in h[0] and '$T2/stA' not in h[0], h
print('  ✅ 換 state 重裝→hook 更新成新 state、仍單一（解 codex#5 跨參數不同步）')
"
echo "== C17 plist：launchd WorkingDirectory=\$HOME（穩定）≠ gate cwd(env POKE_CLAUDE_CWD) =="
python3 -c "
import plistlib,os;d=plistlib.load(open('$T2/fh/Library/LaunchAgents/local.proactive-poke.plist','rb'))
assert d['WorkingDirectory']=='$T2/fh', d['WorkingDirectory']
g=d['EnvironmentVariables']['POKE_CLAUDE_CWD']; assert os.path.basename(g)=='gc' and g!='$T2/fh', g
lo=d['StandardOutPath']; assert 'Library/Logs' in lo and 'persona_poke' not in lo, lo   # log 不在 state dir
# 🔴 gate 的 model/effort 絕不進 plist：env 優先序在 JSON 之上，填了就會永遠蓋掉設定檔的 gate
# 區塊，之後改 JSON 換模型會靜默無效（2026-07-29：模板與 install.sh 曾填 claude-opus-4-8，
# 而 ROADMAP 早就宣稱已移除；目標機 那次剛好沒被填到才沒中招）。
e=d['EnvironmentVariables']
assert 'POKE_MODEL' not in e and 'POKE_EFFORT' not in e, sorted(e)
assert 'POKE_QUIET_START' not in e and 'POKE_QUIET_END' not in e, sorted(e)   # 同理：會讓出國改安靜時段失效
print('  ✅ WorkingDirectory=\$HOME 穩定、gate cwd env 分離(canonical)、log 在穩定路徑')
print('  ✅ plist 不含 model/effort/quiet env（不蓋掉設定檔）')
"
echo "== C18 phase B 失敗（壞 settings）不拆掉已運行的 outbound（B4 P1）=="
echo '{}' > "$T2/s18.json"; : > "$T2/lc"
inst "$T2/proj" "$T2/s18.json" "$T2/st18" "$T2/gc" >/dev/null 2>&1 || true
echo 'NOT JSON {{{' > "$T2/s18.json"
inst "$T2/proj" "$T2/s18.json" "$T2/st18" "$T2/gc" >/dev/null 2>&1 || true
[ -f "$T2/lc" ] && [ -f "$T2/fh/Library/LaunchAgents/local.proactive-poke.plist" ] \
  && echo "  ✅ 壞 settings re-run→outbound 仍運行 + plist 仍在（trap 不再拆 outbound）" \
  || { echo "  ❌ outbound 被拆了"; rm -rf "$T2"; exit 1; }
rm -rf "$T2"
echo "== C10 gate cwd 預設＝\$HOME（已信任、編碼可靠；撞名由 install guard 擋）=="
POKE_STATE_DIR="$T/st" python3 -c "
import sys,os;sys.path.insert(0,'$SRC');import poke_tick as p
assert p.POKE_CLAUDE_CWD==os.path.expanduser('~'), p.POKE_CLAUDE_CWD
print('  ✅ POKE_CLAUDE_CWD 預設＝\$HOME')
"
echo "== C11 setup 告警去重（state dir 不可建 → 🔴 一天一次）=="
touch "$T/blockfile"
for i in 1 2; do HOME="$T" NOTIFYLOG="$T/setup.txt" POKE_NOTIFY_CMD="$T/bin/notify_ok" POKE_STATE_DIR="$T/blockfile/sub" POKE_QUIET_START=0 POKE_QUIET_END=0 CLAUDE_BIN="$T/bin/claude_skip" python3 "$SRC/poke_tick.py"; done
n=$(grep -c '🔴' "$T/setup.txt" 2>/dev/null || echo 0)
[ "$n" = "1" ] && echo "  ✅ state 不可寫→🔴、當天只一則（跑兩次仍 1）" || { echo "  ❌ n=$n"; exit 1; }
echo "== C12 shlex.quote 讓 state_dir 的 \$() 注入在 sh -c 下失效 =="
python3 -c "
import shlex, subprocess, os
q=shlex.quote('/tmp/x\$(touch $T/PWNED)y')
subprocess.run(['sh','-c', f'POKE_STATE_DIR={q} true'])
assert not os.path.exists('$T/PWNED'), 'injection 未被擋！'
print('  ✅ shlex.quote 後 \$() 不執行（install 用同法寫 hook 命令）')
"
grep -q 'shlex.quote' "$SRC/install.sh" && echo "  ✅ install.sh 確實用 shlex.quote" || { echo "  ❌ install 沒用 shlex"; exit 1; }
echo "== C13 PURGE：路徑元件須正好叫 persona_poke + 冪等；旁證『foo_persona_poke』被拒 =="
mkdir -p "$T/sub/persona_poke"; echo x > "$T/sub/persona_poke/x"
HOME="$T" PATH="$T/bin:$PATH" INSTALL_DIR="$SRC" POKE_STATE_DIR="$T/sub/persona_poke" PURGE_STATE=1 PERSONA_SETTINGS="" bash "$SRC/uninstall.sh" >/dev/null 2>&1 && r=0 || r=$?
[ ! -d "$T/sub/persona_poke" ] && [ "${r:-0}" = 0 ] && echo "  ✅ 元件正好 persona_poke → 准清、exit 0" || { echo "  ❌ r=$r 或沒清"; exit 1; }
HOME="$T" PATH="$T/bin:$PATH" INSTALL_DIR="$SRC" POKE_STATE_DIR="$T/sub/persona_poke" PURGE_STATE=1 PERSONA_SETTINGS="" bash "$SRC/uninstall.sh" >/dev/null 2>&1 && r2=0 || r2=$?
[ "${r2:-0}" = 0 ] && echo "  ✅ 第二次（已不存在）冪等、exit 0（不假報失敗）" || { echo "  ❌ 冪等失敗 r2=$r2"; exit 1; }
mkdir -p "$T/foo_persona_poke"
HOME="$T" PATH="$T/bin:$PATH" INSTALL_DIR="$SRC" POKE_STATE_DIR="$T/foo_persona_poke" PURGE_STATE=1 PERSONA_SETTINGS="" bash "$SRC/uninstall.sh" >/dev/null 2>&1 && r3=0 || r3=$?
[ -d "$T/foo_persona_poke" ] && [ "${r3:-0}" = 1 ] && echo "  ✅ foo_persona_poke（_ 非 /）被拒、保留、exit 1" || { echo "  ❌ 應拒絕 r3=$r3"; exit 1; }
echo "== C19 env clamp：MIN_GAP=-1→40、CEILING=-1→30、QUIET_START=99→3（防刷屏/靜默/quiet 失效）=="
POKE_MIN_GAP_MIN=-1 POKE_DAILY_CEILING=-1 POKE_QUIET_START=99 python3 -c "
import sys;sys.path.insert(0,'$SRC');import poke_tick as p
assert p.MIN_GAP_MIN==40 and p.DAILY_CEILING==30 and p.QUIET_START_H==3, (p.MIN_GAP_MIN,p.DAILY_CEILING,p.QUIET_START_H)
print('  ✅ 超界 env 全回安全預設')
"

echo "== C19b pacing 優先序：env > config JSON > 內建預設（ROADMAP §4 調參單一來源）=="
cat > "$T/pacing_ok.json" <<'JSON'
{"schema_version":1,"pacing":{"min_gap_min":66,"daily_ceiling":21,"event_gap_min":7},"sources":[]}
JSON
cat > "$T/pacing_bad.json" <<'JSON'
{"schema_version":1,"pacing":{"min_gap_min":-5,"daily_ceiling":"abc","event_daily_max":true},"sources":[]}
JSON
printf 'not json at all' > "$T/pacing_broken.json"
POKE_CORPUS_CONFIG="$T/pacing_ok.json" python3 -c "
import sys;sys.path.insert(0,'$SRC');import poke_tick as p
assert (p.MIN_GAP_MIN,p.DAILY_CEILING,p.EVENT_GAP_MIN)==(66,21,7), (p.MIN_GAP_MIN,p.DAILY_CEILING,p.EVENT_GAP_MIN)
assert p.EVAL_GAP_MIN==40, p.EVAL_GAP_MIN          # 沒寫的鍵仍走內建預設
print('  ✅ JSON 生效、未列的鍵退預設')
"
POKE_CORPUS_CONFIG="$T/pacing_ok.json" POKE_MIN_GAP_MIN=99 python3 -c "
import sys;sys.path.insert(0,'$SRC');import poke_tick as p
assert p.MIN_GAP_MIN==99 and p.DAILY_CEILING==21, (p.MIN_GAP_MIN,p.DAILY_CEILING)
print('  ✅ env 蓋過 JSON、其餘鍵仍吃 JSON')
"
POKE_CORPUS_CONFIG="$T/pacing_bad.json" python3 -c "
import sys;sys.path.insert(0,'$SRC');import poke_tick as p
assert (p.MIN_GAP_MIN,p.DAILY_CEILING,p.EVENT_DAILY_MAX)==(40,30,10), (p.MIN_GAP_MIN,p.DAILY_CEILING,p.EVENT_DAILY_MAX)
print('  ✅ 越界/型別錯（含 bool 假裝 int）全退預設')
"
for f in pacing_broken.json /nonexistent/nope.json; do
  POKE_CORPUS_CONFIG="$T/$f" python3 -c "
import sys;sys.path.insert(0,'$SRC');import poke_tick as p
assert p.MIN_GAP_MIN==40, p.MIN_GAP_MIN
" || { echo '  ❌ 壞 config 沒有靜默降級'; exit 1; }
done
echo '  ✅ 壞 JSON / 檔不存在 → 靜默降級不炸'
echo "== C19c gate 設定（model / effort）：env > config JSON > 內建預設 =="
cat > "$T/gate_ok.json" <<'JSON'
{"schema_version":1,"gate":{"model":"claude-opus-5","effort":"xhigh"},"sources":[]}
JSON
cat > "$T/gate_bad.json" <<'JSON'
{"schema_version":1,"gate":{"model":"bad value!","effort":123},"sources":[]}
JSON
POKE_CORPUS_CONFIG="$T/gate_ok.json" python3 -c "
import sys;sys.path.insert(0,'$SRC');import poke_tick as p
assert (p.CLAUDE_MODEL,p.CLAUDE_EFFORT)==('claude-opus-5','xhigh'), (p.CLAUDE_MODEL,p.CLAUDE_EFFORT)
print('  ✅ JSON 的 gate 生效')
"
POKE_CORPUS_CONFIG="$T/gate_ok.json" POKE_MODEL=claude-sonnet-5 python3 -c "
import sys;sys.path.insert(0,'$SRC');import poke_tick as p
assert p.CLAUDE_MODEL=='claude-sonnet-5' and p.CLAUDE_EFFORT=='xhigh', (p.CLAUDE_MODEL,p.CLAUDE_EFFORT)
print('  ✅ env 蓋過 JSON、未覆寫的鍵仍吃 JSON')
"
POKE_CORPUS_CONFIG="$T/gate_bad.json" python3 -c "
import sys;sys.path.insert(0,'$SRC');import poke_tick as p
assert (p.CLAUDE_MODEL,p.CLAUDE_EFFORT)==('',''), (p.CLAUDE_MODEL,p.CLAUDE_EFFORT)
print('  ✅ 壞值（含空白/非字串）退預設，不會帶垃圾參數去跑')
"
POKE_CORPUS_CONFIG="" python3 -c "
import sys;sys.path.insert(0,'$SRC');import poke_tick as p
assert (p.CLAUDE_MODEL,p.CLAUDE_EFFORT)==('',''), (p.CLAUDE_MODEL,p.CLAUDE_EFFORT)
print('  ✅ 沒 config → 不帶 --model/--effort（沿用 claude 預設）')
"

echo "== C20 筆記空缺管道：POKE_EXTRA_CONTEXT 檔內容進 build_prompt（額外素材管道）=="
printf '空缺：他跟某人那件事後來怎樣？\n' > "$T/gaps.txt"
POKE_EXTRA_CONTEXT="$T/gaps.txt" python3 -c "
import sys;sys.path.insert(0,'$SRC');import poke_tick as p
pr=p.build_prompt([('user','hi')],3,None,p.now_tw(),[])
assert '額外素材' in pr and '某人' in pr, '筆記空缺沒進 prompt'
print('  ✅ 有檔→空缺進 prompt')
"
python3 -c "
import sys;sys.path.insert(0,'$SRC');import poke_tick as p
pr=p.build_prompt([('user','hi')],3,None,p.now_tw(),[])
assert '額外素材' not in pr, '停用時不該出現'
print('  ✅ 無檔（預設停用）→ 不出現')
"
echo "== C21 re-install phase A（load）失敗 → 還原先前正常安裝、不拆掉（codex/B5 P2）=="
T3="$(mktemp -d)"; mkdir -p "$T3/fh/Library/LaunchAgents" "$T3/bin" "$T3/proj" "$T3/gc"; echo '{}' > "$T3/proj/x.jsonl"
printf '#!/usr/bin/env bash\nexit 0\n' > "$T3/bin/claude"; printf '#!/usr/bin/env bash\nexit 0\n' > "$T3/bin/kc"
cat > "$T3/bin/launchctl" <<'SH'
#!/usr/bin/env bash
F="$LCFLAG"
case "$1" in
  load) [ -f "$LCFAILLOAD" ] && exit 1 || : > "$F";;
  unload|remove|bootout) rm -f "$F";;
  list) [ -f "$F" ] && echo "- 0 local.proactive-poke" || true;;
esac; exit 0
SH
chmod +x "$T3/bin/"*
inst3(){ HOME="$T3/fh" PATH="$T3/bin:$PATH" INSTALL_DIR="$SRC" LCFLAG="$T3/lc" LCFAILLOAD="$T3/failload" CLAUDE_BIN="$T3/bin/claude" POKE_NOTIFY_CMD="$T3/bin/kc" PERSONA_PROJECT_DIR="$T3/proj" PERSONA_SETTINGS="" POKE_STATE_DIR="$T3/st" POKE_CLAUDE_CWD="$T3/gc" bash "$SRC/install.sh"; }
inst3 >/dev/null 2>&1
plist3="$T3/fh/Library/LaunchAgents/local.proactive-poke.plist"; cp "$plist3" "$T3/v1"
touch "$T3/failload"                      # 讓下次 load 失敗
inst3 >/dev/null 2>&1 && rr=0 || rr=$?
[ "$rr" != 0 ] && [ -f "$plist3" ] && diff -q "$plist3" "$T3/v1" >/dev/null \
  && echo "  ✅ load 失敗→plist 還原成先前版本(v1)、install 明確非零（不拆掉舊安裝）" \
  || { echo "  ❌ rr=$rr、plist 還原失敗"; rm -rf "$T3"; exit 1; }
rm -rf "$T3"
echo "== C14 lint：shell 檔無 \$VAR 緊貼 CJK（launchd C locale 下會 set -u 爆）=="
python3 - "$SRC/install.sh" "$SRC/uninstall.sh" <<'PY'
import re, sys
bad=[]
for fn in sys.argv[1:]:
    for i,line in enumerate(open(fn,encoding="utf-8"),1):
        for m in re.finditer(r'\$\{?[A-Za-z_][A-Za-z0-9_]*\}?', line):
            nxt=line[m.end():m.end()+1]
            if nxt and ord(nxt)>127 and not m.group().endswith('}'):
                bad.append(f"{fn}:{i} {m.group()}{nxt}")
if bad:
    print("  ❌ 發現 $VAR+CJK 相鄰:"); [print("   ",b) for b in bad]; sys.exit(1)
print("  ✅ 無 $VAR+CJK 相鄰")
PY
echo; echo "🎉 v5（C7–C21）全通過"; rm -rf "$T"
