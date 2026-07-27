#!/usr/bin/env bash
# persona proactive poke — 一鍵回退（D2 gate）。反向 install：停+卸 job、精準移除 hook、清狀態。
# 選填 env：INSTALL_DIR / PERSONA_SETTINGS / POKE_STATE_DIR
#   RESTORE_FROM_BACKUP=1 → 用 install 快照整份覆蓋 settings（吃掉之後改動、慎用）
#   PURGE_STATE=1         → 連 log/state dir 一起清（須在 $HOME 下 + 結尾 /persona_poke）
set -uo pipefail

INSTALL_DIR="${INSTALL_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
LABEL="${POKE_LABEL:-local.proactive-poke}"
PLIST_DST="$HOME/Library/LaunchAgents/${LABEL}.plist"
STATE_DIR="${POKE_STATE_DIR:-$HOME/.claude/persona_poke}"
FAILED=0
info(){ echo "→ $*"; }
warn(){ echo "⚠️ $*"; FAILED=1; }

# ---- A. 停 + 卸 job；**沒停乾淨就中止**（不在 job 還跑時去拆它的 hook/state）------
[ -f "$PLIST_DST" ] && launchctl unload "$PLIST_DST" 2>/dev/null || true
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || launchctl remove "$LABEL" 2>/dev/null || true
rm -f "$PLIST_DST" 2>/dev/null || true
[ -f "$PLIST_DST" ] && warn "plist 刪不掉（權限/immutable）：${PLIST_DST} —— 下次登入可能重載" || true
if launchctl list 2>/dev/null | grep -q "$LABEL"; then
    echo "❌ job 仍在跑（bootout 失敗）—— 為避免在運行中拆掉它的 hook/state，中止清理。" >&2
    echo "   請手動：launchctl bootout gui/\$(id -u)/${LABEL}   再重跑 uninstall。" >&2
    exit 1
fi
info "✅ 已卸載 LaunchAgent（job 已停）"

# ---- B. settings.json：精準移除本 hook（cp 檢查、realpath、malformed 回非零）----
if [ -n "${PERSONA_SETTINGS:-}" ] && [ -f "$PERSONA_SETTINGS" ]; then
    restored=0
    if [ "${RESTORE_FROM_BACKUP:-0}" = "1" ]; then
        latest_bak="$(ls -t "${PERSONA_SETTINGS}".pokebak.* 2>/dev/null | head -1 || true)"
        if [ -n "$latest_bak" ] && cp "$latest_bak" "$PERSONA_SETTINGS" 2>/dev/null; then
            info "✅ settings 從備份整份還原（${latest_bak}）⚠️ 覆蓋了 install 後的其他修改"
            restored=1
        else
            warn "RESTORE_FROM_BACKUP 還原失敗（無備份或 cp 失敗）—— 改用精準移除"
        fi
    fi
    if [ "$restored" = 0 ]; then
        python3 - "$PERSONA_SETTINGS" <<'PY'
import json, sys, os, tempfile
path = os.path.realpath(sys.argv[1])
MARK = "inbound_sync_hook.py"
def is_ours(h): return isinstance(h, dict) and isinstance(h.get("command"), str) and MARK in h["command"]
try:
    with open(path, encoding="utf-8") as f:
        cfg = json.load(f)
except Exception as e:
    print(f"  ⚠️ settings 讀不了/非 JSON（{e}）—— hook 可能殘留、需手動處理"); sys.exit(2)
if not isinstance(cfg, dict):
    print("  ⚠️ settings 頂層非物件 —— hook 可能殘留"); sys.exit(2)
_hk = cfg.get("hooks")
ups = _hk.get("UserPromptSubmit") if isinstance(_hk, dict) else None
if not isinstance(ups, list):
    print("  → 沒有 UserPromptSubmit hooks、無需改"); sys.exit(0)
changed = False; new_groups = []
for g in ups:
    if not isinstance(g, dict):
        new_groups.append(g); continue
    inner = g.get("hooks")
    if isinstance(inner, list):
        kept = [h for h in inner if not is_ours(h)]
        if len(kept) != len(inner):          # 這 group 原本含我方 hook
            changed = True
            if not kept:
                continue                      # 只剩我方→整個拿掉；pre-existing 空 group 不會走到這（len 相等）
            g = dict(g); g["hooks"] = kept
    new_groups.append(g)
if not changed:
    print("  → 沒找到本 hook 條目、無需改"); sys.exit(0)
if new_groups:
    cfg["hooks"]["UserPromptSubmit"] = new_groups
else:
    cfg["hooks"].pop("UserPromptSubmit", None)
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
print("  → 已精準移除 persona-poke inbound hook（其他 hook / 設定不動）")
PY
        rc=$?
        [ "$rc" = 0 ] || warn "settings hook 移除失敗/未確認乾淨（rc=${rc}）—— 保留 .pokebak 備份、請手動檢查 $PERSONA_SETTINGS"
    else
        rc=0
    fi
    if [ "${rc:-1}" = 0 ]; then      # 只在移除成功才刪備份（失敗時保留復原副本）
        rm -f "${PERSONA_SETTINGS}".pokebak.* 2>/dev/null && info "✅ 已清 .pokebak 備份副本" || true
    fi
fi

# ---- C. 清熔斷/pacing 狀態 + 運行殘留 + home 上的 alert 標記 + 穩定 log --------
rm -f "$STATE_DIR/consecutive_errors" "$STATE_DIR/circuit_tripped_at" \
      "$STATE_DIR/last_send_ts" "$STATE_DIR/last_eval_ts" "$STATE_DIR/ig_remind_count" \
      "$STATE_DIR/first_run_ts" "$STATE_DIR/poke.lock" \
      "$HOME/.persona_poke_setup_alert" "$HOME/.persona_poke_floor_alert" "$HOME/.persona_poke_blind_alert" \
      "$HOME/Library/Logs/persona-poke.out.log" "$HOME/Library/Logs/persona-poke.err.log" 2>/dev/null || true
info "✅ 已清熔斷 + pacing + 運行殘留 + 告警標記"

# ---- D. state（PURGE 需：在 $HOME 下 + 結尾 /persona_poke；刪 resolved；檢查真清掉）---
if [ "${PURGE_STATE:-0}" = "1" ]; then
    if [ ! -d "$STATE_DIR" ]; then
        info "state dir 不存在、已是乾淨（冪等）"
    else
        resolved="$(cd "$STATE_DIR" && pwd -P)"
        home_real="$(cd "$HOME" && pwd -P)"
        case "$resolved" in
            "$home_real"/*)
                case "$resolved" in
                    */persona_poke)
                        rm -rf "$resolved" 2>/dev/null || true
                        [ -d "$resolved" ] && warn "rm -rf 未完全清除（權限/I-O）：${resolved}" \
                                           || info "✅ 已清 state dir（${resolved}）" ;;
                    *) warn "拒絕 rm -rf『${resolved}』—— 結尾非 /persona_poke，跳過" ;;
                esac ;;
            *) warn "拒絕 rm -rf『${resolved}』—— 不在 \$HOME 底下，跳過（防 symlink 誤刪廣域路徑）" ;;
        esac
    fi
else
    info "保留 state dir 的 log（${STATE_DIR}）；要全清設 PURGE_STATE=1"
fi

if [ "$FAILED" = 0 ]; then echo "✅ 回退完成、乾淨。"; else echo "⚠️ 回退部分失敗（見上 ⚠️）—— 請依提示手動處理。"; exit 1; fi
