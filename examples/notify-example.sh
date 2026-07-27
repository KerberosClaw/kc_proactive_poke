#!/bin/bash
# 送出管道的最小範例。設 POKE_NOTIFY_CMD 指到這種東西。
#
# 契約只有兩條：
#   1. 會被呼叫成  <這支> <emoji> <訊息文字>
#   2. 回 0 視為送達成功，非 0 視為失敗（會餵給熔斷計數）
#
# 換聊天軟體＝換這支，本體一行都不用動。
# 下面這個版本只是把訊息寫進檔案，適合先接管線、或拿來做自動化測試。
set -euo pipefail
OUT="${POKE_NOTIFY_OUT:-$HOME/.local/share/proactive-poke/sent.log}"
mkdir -p "$(dirname "$OUT")"
printf '%s\t%s\t%s\n' "$(date +%FT%T%z)" "${1:-}" "${2:-}" >> "$OUT"
