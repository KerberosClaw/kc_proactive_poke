#!/usr/bin/env bash
# persona proactive poke — 安裝（目標機）。走 D2 gate：Claude 在雙驗 + 夥伴確認後執行。
# A. 排程器（LaunchAgent，核心 outbound）；B. inbound hook（選配、best-effort，失敗不回退 outbound）。回退：uninstall.sh
#
# 必填 env：PERSONA_PROJECT_DIR = persona 活體 project 目錄（內含 <uuid>.jsonl）
# 選填 env：POKE_CLAUDE_CWD（gate cwd，須 claude 已信任、≠ 活體 cwd；預設 ${HOME}）/ PERSONA_SETTINGS
#          INSTALL_DIR / CLAUDE_BIN / POKE_NOTIFY_CMD / POKE_STATE_DIR
set -euo pipefail

INSTALL_DIR="${INSTALL_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# canonicalize：相對路徑會讓 plist 嵌相對 ProgramArguments→launchd(WorkingDirectory=$HOME) fork 靜默失敗、install 卻報成功（R3 B3）
INSTALL_DIR="$(cd "$INSTALL_DIR" 2>/dev/null && pwd -P)" || { echo "❌ [install] INSTALL_DIR 不存在/進不去：$INSTALL_DIR" >&2; exit 1; }
LABEL="${POKE_LABEL:-local.proactive-poke}"
PLIST_DST="$HOME/Library/LaunchAgents/${LABEL}.plist"
TEMPLATE="$INSTALL_DIR/proactive-poke.plist"
STATE_DIR="${POKE_STATE_DIR:-$HOME/.claude/persona_poke}"
SCRIPT="$INSTALL_DIR/poke_tick.py"
SYS_PROMPT="$INSTALL_DIR/poke_system_prompt.md"
HOOK_SCRIPT="$INSTALL_DIR/inbound_sync_hook.py"
LOG_DIR="$HOME/Library/Logs"                    # launchd log 放穩定路徑（不放可被清的 state dir）
LOG_OUT="$LOG_DIR/proactive-poke.out.log"; LOG_ERR="$LOG_DIR/proactive-poke.err.log"

die(){ echo "❌ [install] $*" >&2; exit 1; }
info(){ echo "→ $*"; }

mkdir -p "$STATE_DIR" "$HOME/Library/LaunchAgents" "$LOG_DIR"
STATE_DIR="$(cd "$STATE_DIR" && pwd -P)"          # canonicalize（相對→絕對，否則 installer/launchd/hook 指不同目錄，R5 codex P2）
chmod 700 "$STATE_DIR" 2>/dev/null || true       # 設計 §5：state 目錄收緊（best-effort）
LAUNCH_CWD="$HOME"                               # launchd 啟動 poke_tick 的 cwd：穩定必存在
CLAUDE_CWD="${POKE_CLAUDE_CWD:-$HOME}"           # gate cwd 預設 ${HOME}（已信任、編碼可靠）

# ---- 前置檢查 --------------------------------------------------------------
# b1/b5：核心檔缺失前置攔（否則 plist 指向不存在檔→launchd fork 失敗永久靜默；缺 poke_corpus 蒐料半殘）
[ -f "$SCRIPT" ] && [ -f "$SYS_PROMPT" ] && [ -f "$TEMPLATE" ] && [ -f "$INSTALL_DIR/poke_corpus.py" ] || die "缺 script/prompt/plist 範本/poke_corpus.py"
# 蒐料層拆成「核心 + 讀檔底層 + 來源模組目錄」之後，少任何一塊都會讓 import 掛掉、蒐料整層失效。
[ -f "$INSTALL_DIR/poke_io.py" ] || die "缺 poke_io.py（讀檔底層；蒐料層 import 會掛）"
[ -d "$INSTALL_DIR/poke_sources" ] && [ -f "$INSTALL_DIR/poke_sources/__init__.py" ] \
    || die "缺 poke_sources/（語料源模組目錄；蒐料層 import 會掛）"
# 要裝 inbound hook 卻缺 hook 檔 → 會註冊指向不存在檔的 hook，UserPromptSubmit exit 2 會**阻斷主 persona 每則 prompt**（b1）
[ -z "${PERSONA_SETTINGS:-}" ] || [ -f "$HOOK_SCRIPT" ] || die "PERSONA_SETTINGS 已給但缺 inbound_sync_hook.py（會阻斷主 persona 每則 prompt）"
: "${PERSONA_PROJECT_DIR:?必填：PERSONA_PROJECT_DIR}"
[ -d "$PERSONA_PROJECT_DIR" ] || die "PERSONA_PROJECT_DIR 不存在：$PERSONA_PROJECT_DIR"
PERSONA_PROJECT_DIR="$(cd "$PERSONA_PROJECT_DIR" && pwd -P)"   # canonicalize（相對→絕對，否則 plist 寫相對、launchd cwd=$HOME 讀錯目錄，R5 codex P2）
ls "$PERSONA_PROJECT_DIR"/*.jsonl >/dev/null 2>&1 || die "PERSONA_PROJECT_DIR 內無 .jsonl（pin 錯？）"
[ -d "$CLAUDE_CWD" ] || die "POKE_CLAUDE_CWD 不是目錄：$CLAUDE_CWD"
CLAUDE_CWD="$(cd "$CLAUDE_CWD" && pwd -P)"       # canonicalize（解 symlink/.. ；撞名比對才準）

PYTHON="$(command -v python3)" || die "找不到 python3"
# 解成絕對路徑：相對/裸命令名會在 installer cwd 通過 -x，但原樣寫進 plist 後、launchd cwd=$HOME 找不到→poke/告警永久送不出（R4 codex P1）
_abs_bin(){ case "$1" in
  */*) d="$(cd "$(dirname "$1")" 2>/dev/null && pwd -P)"; [ -n "$d" ] && printf '%s/%s\n' "$d" "$(basename "$1")";;   # 父目錄不存在→回空、不折成 /basename（R5 codex）
  *)   command -v "$1" || true;;
esac; }
CLAUDE_BIN="$(_abs_bin "${CLAUDE_BIN:-$(command -v claude || true)}")"
[ -n "$CLAUDE_BIN" ] && [ -f "$CLAUDE_BIN" ] && [ -x "$CLAUDE_BIN" ] || die "找不到可執行 claude CLI（需絕對路徑執行檔、非目錄；設 CLAUDE_BIN 覆寫）"
POKE_NOTIFY_CMD="$(_abs_bin "${POKE_NOTIFY_CMD:-$HOME/bin/notify 指令}")"
[ -n "$POKE_NOTIFY_CMD" ] && [ -f "$POKE_NOTIFY_CMD" ] && [ -x "$POKE_NOTIFY_CMD" ] || die "找不到可執行 notify 指令（需絕對路徑執行檔、非目錄）：$POKE_NOTIFY_CMD"

# R3 codex R4：-f 存在不代表可啟動。rsync 截斷/語法壞的 script 會裝進 launchd 後 crash-loop、壞 hook 每則 prompt 報錯。
# compile 驗語法（不寫 .pyc、免污染 __pycache__）；壞就 die、不裝壞的排程器/hook。
"$PYTHON" -c 'import sys
for f in sys.argv[1:]:
    compile(open(f, encoding="utf-8-sig").read(), f, "exec")' \
    "$SCRIPT" "$INSTALL_DIR/poke_corpus.py" "$INSTALL_DIR/poke_io.py" "$INSTALL_DIR/persona_corpus.py" \
    "$INSTALL_DIR"/poke_sources/*.py \
    || die "核心腳本或語料源模組無法 compile（語法錯誤/不可讀；見上方 traceback）— 不安裝壞的排程器"
# 註冊表在 import 當下就會炸（reader 名稱重複），與其等 launchd 每半小時 crash 一次，不如現在擋。
"$PYTHON" -c 'import sys; sys.path.insert(0, sys.argv[1])
import poke_corpus, poke_sources
names = sorted(poke_sources.KNOWN_READERS)
print("  語料源註冊表：%d 種 —— %s" % (len(names), ", ".join(names)))' "$INSTALL_DIR" \
    || die "語料源註冊表載入失敗（reader 名稱重複？模組 import 錯誤？）"
if [ -n "${PERSONA_SETTINGS:-}" ]; then
    "$PYTHON" -c 'import sys; compile(open(sys.argv[1], encoding="utf-8-sig").read(), sys.argv[1], "exec")' "$HOOK_SCRIPT" \
        || die "inbound_sync_hook.py 無法 compile（語法錯誤/不可讀；見上方 traceback）— 不註冊會每則 prompt 報錯的壞 hook"
fi

# gate cwd 撞 persona project（Claude project dir 編碼＝ / . _ → -）→ gate transcript 污染 pin
if [ "$(basename "$PERSONA_PROJECT_DIR")" = "$(printf '%s' "$CLAUDE_CWD" | sed 's#[/._]#-#g')" ]; then
    die "POKE_CLAUDE_CWD 編碼後與 PERSONA_PROJECT_DIR 同名 → gate 會撞 persona 對話。換一個 cwd。"
fi

# ---- corpus 蒐料層 config（選配；設了就驗 schema + 收緊權限）+ gate model/effort ----
CORPUS_CONFIG="${POKE_CORPUS_CONFIG:-}"
GATE_MODEL="${POKE_MODEL:-claude-opus-4-8}"
GATE_EFFORT="${POKE_EFFORT:-xhigh}"
# 重裝保護：舊安裝已啟用蒐料、本次 env **未設**（≠顯式設空）→ die（防例行重裝忘帶 env 靜默關掉整層）
if [ -f "$PLIST_DST" ] && [ -z "$CORPUS_CONFIG" ] && [ -z "${POKE_CORPUS_CONFIG+x}" ]; then
    OLD_CORPUS="$(plutil -extract "EnvironmentVariables.POKE_CORPUS_CONFIG" raw "$PLIST_DST" 2>/dev/null || true)"
    [ -n "$OLD_CORPUS" ] && die "舊安裝已啟用蒐料（${OLD_CORPUS}）而本次未帶 POKE_CORPUS_CONFIG → 會被靜默停用。沿用請帶原值；確要停用請顯式 POKE_CORPUS_CONFIG='' 重跑。"
fi
if [ -n "$CORPUS_CONFIG" ]; then
    [ -f "$CORPUS_CONFIG" ] || die "POKE_CORPUS_CONFIG 不存在：$CORPUS_CONFIG"
    CORPUS_CONFIG="$(cd "$(dirname "$CORPUS_CONFIG")" && pwd -P)/$(basename "$CORPUS_CONFIG")"
    "$PYTHON" - "$CORPUS_CONFIG" "$INSTALL_DIR" <<'PY' || die "POKE_CORPUS_CONFIG schema 不合法（load_config 拒絕）：$CORPUS_CONFIG"
import sys, os
sys.path.insert(0, sys.argv[2])
if "" in sys.path:
    sys.path.remove("")          # 別從 cwd 撿 poke_corpus（b5：partial INSTALL_DIR + cwd 有同名模組會假過、die 訊息也誤導）
import poke_corpus
cfg = poke_corpus.load_config(sys.argv[1])
if not cfg:
    sys.exit(1)
for s in cfg.get("sources", []):        # 路徑存在性只 warn 不擋（該機路徑 typo 早發現、免裝完才 ERROR 告警）
    p = s.get("dir") or s.get("file")
    if isinstance(p, str) and p and not os.path.exists(p):
        print(f"  ⚠️ 來源 {s.get('id')} 路徑不存在（typo？裝完該源會 ERROR 告警）：{p}")
PY
    chmod 600 "$CORPUS_CONFIG" 2>/dev/null || true
    info "corpus config 驗過（schema OK）：$CORPUS_CONFIG"
else
    info "未設 POKE_CORPUS_CONFIG → 蒐料停用、gate 只讀 session 尾巴（回退舊行為）"
fi

LD_PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$HOME/.claude/local:$HOME/bin:/usr/bin:/bin:/usr/sbin:/sbin"

echo "==================== 安裝計畫（D2 gate 已確認）===================="
echo "  排程 script : $SCRIPT ｜ persona pin : $PERSONA_PROJECT_DIR"
echo "  launchd cwd : ${LAUNCH_CWD}（穩定）｜ gate cwd : ${CLAUDE_CWD}（須 claude 已信任、≠ 活體 cwd）"
echo "  claude/kc   : $CLAUDE_BIN | $POKE_NOTIFY_CMD ｜ log : $LOG_OUT"
echo "  gate model  : ${GATE_MODEL} / effort ${GATE_EFFORT} ｜ corpus : ${CORPUS_CONFIG:-（停用）}"
echo "  LaunchAgent : ${PLIST_DST}（每 1800 秒）"
[ -n "${PERSONA_SETTINGS:-}" ] && echo "  inbound hook: ${PERSONA_SETTINGS}（best-effort、失敗不影響 outbound）" || echo "  inbound hook: 略過"
echo "=================================================================="

# ---- 失敗回退 trap（只在 phase A 尚未確立時動作；phase B 失敗不動 outbound）
# re-install：先快照舊 plist；phase A 失敗時**還原**先前正常安裝（restore+reload），不拆掉。fresh install 失敗才移除。
INSTALLED_PLIST=0; OK=0; OLD_PLIST_BAK=""
if [ -f "$PLIST_DST" ]; then
    OLD_PLIST_BAK="$(mktemp)"
    # 重裝但備份失敗 → 拒絕動現有安裝（否則失敗時 cleanup 會把它當 fresh install 誤刪原本正常的 plist，R4 codex P1）
    cp "$PLIST_DST" "$OLD_PLIST_BAK" 2>/dev/null || { rm -f "$OLD_PLIST_BAK"; die "重裝：舊 plist 備份失敗、拒絕在無法還原下改動現有安裝（${PLIST_DST}）"; }
fi
cleanup(){
    if [ "$INSTALLED_PLIST" = 1 ] && [ "$OK" != 1 ]; then
        launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || launchctl unload "$PLIST_DST" 2>/dev/null || true
        if [ -n "$OLD_PLIST_BAK" ] && [ -f "$OLD_PLIST_BAK" ]; then
            cp "$OLD_PLIST_BAK" "$PLIST_DST" 2>/dev/null
            if launchctl load "$PLIST_DST" 2>/dev/null; then
                echo "↩️ install 失敗、已還原先前正常的安裝（restore + reload）" >&2
            else
                echo "⚠️ install 失敗、舊 plist 已還原但 reload 失敗 —— 請手動：launchctl load '$PLIST_DST'" >&2   # R5 codex P2：不謊報 reload 成功
            fi
        else
            rm -f "$PLIST_DST" 2>/dev/null
            echo "↩️ fresh install 失敗、已回退（bootout + 移除 plist）" >&2
        fi
    fi
    [ -n "$OLD_PLIST_BAK" ] && rm -f "$OLD_PLIST_BAK" 2>/dev/null || true
    return 0
}
trap cleanup EXIT

# ---- A. 排程器（plist 原子寫：temp+replace；含 XML 轉義）--------------------
INSTALLED_PLIST=1     # 先標記：即使 python 中途失敗留半檔，trap 也會清（此時 OK≠1）
info "生成 LaunchAgent plist"
"$PYTHON" - "$TEMPLATE" "$PLIST_DST" \
    "$PYTHON" "$SCRIPT" "$LD_PATH" "$PERSONA_PROJECT_DIR" "$STATE_DIR" \
    "$SYS_PROMPT" "$POKE_NOTIFY_CMD" "$CLAUDE_BIN" "$CLAUDE_CWD" "$LAUNCH_CWD" "$LOG_OUT" "$LOG_ERR" \
    "$CORPUS_CONFIG" "$GATE_MODEL" "$GATE_EFFORT" "$LABEL" <<'PY'
import sys, os, tempfile
def xesc(v):
    return (v.replace("&","&amp;").replace("<","&lt;").replace(">","&gt;")
             .replace('"',"&quot;").replace("'","&apos;"))
tmpl, dst = sys.argv[1], sys.argv[2]
_MANAGED_ENV = {"LANG","PATH","PERSONA_PROJECT_DIR","POKE_STATE_DIR","POKE_SYSTEM_PROMPT",
                "POKE_NOTIFY_CMD","CLAUDE_BIN","POKE_CLAUDE_CWD","POKE_CORPUS_CONFIG","POKE_MODEL","POKE_EFFORT"}
if os.path.exists(dst):                          # b2 重裝：舊 plist 內手動加的 env（POKE_MIN_GAP_MIN 等）會被新範本丟棄 → 警告列出
    try:
        import plistlib
        with open(dst, "rb") as _f:
            _old = plistlib.load(_f)
        _env = _old.get("EnvironmentVariables", {})
        _dropped = sorted(k for k in _env if k not in _MANAGED_ENV) if isinstance(_env, dict) else []  # 非 dict→不逐字元印垃圾（R3 B3）
        if _dropped:
            sys.stderr.write("⚠️ 重裝將丟棄舊 plist 內手動 env（裝完請 plutil -insert 重加）：" + ", ".join(_dropped) + "\n")
    except Exception:
        pass
keys = ["@@PYTHON@@","@@SCRIPT@@","@@PATH@@","@@PROJECT_DIR@@","@@STATE_DIR@@","@@SYS_PROMPT@@",
        "@@POKE_NOTIFY_CMD@@","@@CLAUDE_BIN@@","@@CLAUDE_CWD@@","@@LAUNCH_CWD@@","@@LOG_OUT@@","@@LOG_ERR@@",
        "@@CORPUS_CONFIG@@","@@MODEL@@","@@EFFORT@@","@@LABEL@@"]
# 🔴 keys 的順序必須跟下面 argv 的順序逐項對齊 —— 插在中間會讓整排錯位，而且不會報錯
vals = sys.argv[3:19]
s = open(tmpl, encoding="utf-8").read()
for k, v in zip(keys, vals):
    s = s.replace(k, xesc(v))
d = os.path.dirname(dst) or "."
fd, tmp = tempfile.mkstemp(dir=d)              # 原子寫：中斷不留半檔 plist
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(s)
    os.replace(tmp, dst)
except Exception:
    try: os.unlink(tmp)
    except OSError: pass
    raise
PY
plutil -lint "$PLIST_DST" >/dev/null || die "生成的 plist 不合法：$PLIST_DST"

info "launchctl 載入"
launchctl unload "$PLIST_DST" 2>/dev/null || true
launchctl load "$PLIST_DST"
launchctl list | grep -q "$LABEL" || die "launchctl load 後查不到 $LABEL"
OK=1                  # ← phase A（outbound 核心）已確立：之後 phase B 失敗都不再回退 outbound
info "✅ 排程器已載入（${LABEL}）— outbound 核心已運行"

# ---- B. inbound hook（best-effort：失敗只 warn、不動 outbound）--------------
if [ -n "${PERSONA_SETTINGS:-}" ]; then
    if [ ! -f "$PERSONA_SETTINGS" ]; then
        echo "⚠️ PERSONA_SETTINGS 不存在（${PERSONA_SETTINGS}）—— inbound hook 跳過，outbound 已運行" >&2
    elif ! cp "$PERSONA_SETTINGS" "${PERSONA_SETTINGS}.pokebak.$(date +%s)" 2>/dev/null; then
        echo "⚠️ settings 備份失敗 —— 為安全跳過 inbound hook，outbound 已運行" >&2
    else
        set +e
        "$PYTHON" - "$PERSONA_SETTINGS" "$STATE_DIR" "$PYTHON" "$HOOK_SCRIPT" <<'PY'
import json, sys, os, tempfile, shlex
settings_arg, state_dir, python, hook = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
path = os.path.realpath(settings_arg)     # symlink → 操作真實檔、保住 symlink
# fail-open（R3 B3 P1）：hook 檔日後被刪/搬 → python 起不來 exit 2，UserPromptSubmit 契約視為 blocking＝阻斷主 persona 每則 prompt。
# 前綴 `test -f || exit 0` → 檔不在就放行（丟 inbound 同步、但絕不擋主人格對話）。install-time b1 攔的是安裝當下、這裡補 runtime。
cmd = f"test -f {shlex.quote(hook)} && test -r {shlex.quote(hook)} && command -v {shlex.quote(python)} >/dev/null 2>&1 || exit 0; POKE_STATE_DIR={shlex.quote(state_dir)} {shlex.quote(python)} {shlex.quote(hook)}"
MARK = "inbound_sync_hook.py"
def is_ours(h): return isinstance(h, dict) and isinstance(h.get("command"), str) and MARK in h["command"]
try:
    with open(path, encoding="utf-8") as f:
        cfg = json.load(f)
except Exception as e:
    print(f"❌ settings.json 讀不了/非合法 JSON（{e}）"); sys.exit(2)
if not isinstance(cfg, dict):
    print("❌ settings.json 頂層非物件"); sys.exit(2)
hooks = cfg.get("hooks")
if hooks is None:
    hooks = {}; cfg["hooks"] = hooks
elif not isinstance(hooks, dict):
    print("❌ settings.hooks 非物件（malformed）—— 不覆寫、中止"); sys.exit(2)
ups = hooks.get("UserPromptSubmit")
if ups is None:
    ups = []; hooks["UserPromptSubmit"] = ups
elif not isinstance(ups, list):
    print("❌ settings.hooks.UserPromptSubmit 非陣列（malformed）—— 不覆寫、中止"); sys.exit(2)
existing = [h for g in ups if isinstance(g, dict)
             for h in (g.get("hooks") if isinstance(g.get("hooks"), list) else []) if is_ours(h)]
if len(existing) == 1 and existing[0].get("command") == cmd:
    print("  → inbound hook 已是最新、跳過（冪等）"); sys.exit(0)
new_ups = []                              # 只從「含我方 hook」的 group 移除我方；空掉的（原只有我方）才刪
for g in ups:
    if isinstance(g, dict) and isinstance(g.get("hooks"), list) and any(is_ours(h) for h in g["hooks"]):
        kept = [h for h in g["hooks"] if not is_ours(h)]
        if kept:
            g = dict(g); g["hooks"] = kept; new_ups.append(g)
    else:
        new_ups.append(g)                 # 不含我方（含 pre-existing 空 group）→ 原封不動
new_ups.append({"hooks": [{"type": "command", "command": cmd}]})
ups[:] = new_ups
d = os.path.dirname(path) or "."
fd, tmp = tempfile.mkstemp(dir=d)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2, ensure_ascii=False)
    try:
        st = os.stat(path); os.chmod(tmp, st.st_mode)
        if hasattr(os, "geteuid") and os.geteuid() == 0:
            os.chown(tmp, st.st_uid, st.st_gid)
    except OSError:
        pass
    os.replace(tmp, path)
except Exception:
    try: os.unlink(tmp)
    except OSError: pass
    raise
print("  → inbound hook 已註冊/更新（原子寫、保留權限、shlex 防注入、跨參數冪等）")
PY
        rc=$?; set -e
        [ "$rc" = 0 ] || echo "⚠️ inbound hook 註冊失敗（rc=${rc}）—— outbound 已運行；修 settings 後重跑 install" >&2
    fi
    echo "  ⚠️ headless --bg worker 是否 fire UserPromptSubmit：install 後實測（README §驗證）"
fi

echo
echo "✅ 安裝完成（outbound 已運行）。回退：INSTALL_DIR='$INSTALL_DIR' PERSONA_SETTINGS='${PERSONA_SETTINGS:-}' bash uninstall.sh"
echo "   手動驗一次（b3：RunAtLoad 已先評估過→先清 eval-gap 免手動跑撞頻率擋變 no-op；帶齊 runtime env）："
echo "     rm -f '$STATE_DIR/last_eval_ts'; PERSONA_PROJECT_DIR='$PERSONA_PROJECT_DIR' POKE_CLAUDE_CWD='$CLAUDE_CWD' \\"
echo "       POKE_STATE_DIR='$STATE_DIR' POKE_CORPUS_CONFIG='$CORPUS_CONFIG' POKE_MODEL='$GATE_MODEL' POKE_EFFORT='$GATE_EFFORT' POKE_NOTIFY_CMD='$POKE_NOTIFY_CMD' '$PYTHON' '$SCRIPT'"
echo "   🔴 install 後必驗：gate 在 $CLAUDE_CWD 跑 claude -p 通過信任、且**真的不能用任何工具/MCP**"