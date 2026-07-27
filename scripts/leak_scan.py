#!/usr/bin/env python3
"""
外洩掃描：擋住「不小心把私域內容寫回公開庫」。

這是這個庫**唯一**能防止慢性外洩的東西。去敏是一次性的動作，但這個庫會一直被改——
沒有這道關卡，某天有人為了方便貼了一個真實路徑、一個真名，然後就再也沒人發現。

要擋的字詞**不能寫在這個檔裡**（那些字本身就是要防的東西）。它們住在 gitignored 的
`.leakdeny`，範本見 `.leakdeny.example`。

用法：
    scripts/leak_scan.py --selftest    # 🔴 先跑這個，確認掃描器本身沒壞
    scripts/leak_scan.py               # 掃 git index（不是工作目錄）

誤報處理：在該行加 `leakscan:allow` 並寫明理由。刻意用行內標記而不是集中忽略清單——
清單會累積，而且沒人會回頭審。
"""
from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

ALLOW = "leakscan:allow"
DENY_FILE = Path(__file__).resolve().parent.parent / ".leakdeny"

# 不管有沒有 deny 清單都會擋的東西（通用形狀，不含任何識別資訊）
BUILTIN = [
    (r"/Users/(?!YOURNAME\b)[A-Za-z0-9._-]+/", "絕對家目錄路徑（用 ~ 或 YOURNAME 佔位）"),
    (r"\b[0-9]{9,}\b", "長數字串（chat id / 使用者 id？）"),
    (r"\b(sk|wb|ghp|xox[baprs])[-_][A-Za-z0-9]{16,}", "疑似金鑰"),
    (r"\bhttps?://api\.telegram\.org/bot[0-9]", "Telegram bot token"),
    (r"-?\b\d{1,3}\.\d{5,}\b", "疑似座標"),
]


def load_deny():
    """站點專屬字詞（真名、機器名、專案代號…）。沒有這個檔也能跑，只是少一層。"""
    if not DENY_FILE.exists():
        return []
    out = []
    for ln in DENY_FILE.read_text(encoding="utf-8").splitlines():
        ln = ln.strip()
        if ln and not ln.startswith("#"):
            out.append((re.escape(ln), f"站點禁用詞：{ln[:2]}…"))
    return out


def scan_text(text, rules):
    hits = []
    for i, line in enumerate(text.splitlines(), 1):
        if ALLOW in line:
            continue
        for pat, why in rules:
            if re.search(pat, line):
                hits.append((i, why, line.strip()[:70]))
                break
    return hits


def selftest(rules) -> bool:
    """🔴 掃描器必須先證明自己抓得到東西。

    踩過的教訓：regex 被 shell 轉義吃掉、跳過清單拿絕對路徑比對導致整個庫被略過——
    兩次都安靜地回報「乾淨」。**安靜的乾淨是最危險的輸出。**"""
    must_catch = ["/Users/somebody/dev/x", "chat_id = 123456789012",
                  "lat = 25.033964", "token: sk-abcdefghijklmnopqrst"]
    must_pass = ["/Users/YOURNAME/dev/x", "版本 1.2.3", "第 12345 行",
                 "/Users/somebody/dev/x  # leakscan:allow 範例路徑"]
    ok = True
    for s in must_catch:
        if not scan_text(s, rules):
            print(f"  ❌ 自我測試：這行應該被抓卻沒抓到 → {s}")
            ok = False
    for s in must_pass:
        if scan_text(s, rules):
            print(f"  ❌ 自我測試：這行不該被抓卻抓到了 → {s}")
            ok = False
    print("  ✅ 自我測試通過（抓得到該抓的、放得過該放的）" if ok else "  🔴 掃描器本身有問題，不要相信它的結果")
    return ok


def main(argv) -> int:
    rules = BUILTIN + load_deny()
    if "--selftest" in argv:
        return 0 if selftest(rules) else 1
    if not selftest(rules):
        return 1

    files = subprocess.run(["git", "ls-files"], capture_output=True, text=True).stdout.split()
    total = 0
    for f in files:
        if f in (".leakdeny.example", "scripts/leak_scan.py"):
            continue
        try:
            text = Path(f).read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        for ln, why, snippet in scan_text(text, rules):
            print(f"  🔴 {f}:{ln}  {why}\n      {snippet}")
            total += 1
    if total:
        print(f"\n{total} 處疑似外洩。確定是誤報就在該行加 `{ALLOW}` 並寫明理由。")
        return 1
    print(f"  ✅ 掃過 {len(files)} 個檔，零命中")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
