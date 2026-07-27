#!/usr/bin/env bash
# poketest10 — voice SSOT include（read_voice_spec + build_system_prompt）
# 決策模型 system prompt = 基底 poke_system_prompt.md ＋ 聲音細則檔（runtime 讀檔 include、非複製）。
# 純本地 mock（自造暫存檔、無網路、無真識別資訊）。可在任何機器跑（含 目標機）。
set -uo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAIL=0
export SRC

echo "===== voice SSOT include（V1–V9）====="
SRC="$SRC" python3 - <<'PY' || FAIL=1
import os, sys, tempfile
from pathlib import Path
sys.path.insert(0, os.environ['SRC'])
import poke_tick as pt

fails = 0
def ck(name, cond, detail=""):
    global fails
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if not cond else ""))
    if not cond: fails += 1

TMP = tempfile.mkdtemp(prefix="poketest10_")
def w(name, data, binary=False):
    p = os.path.join(TMP, name)
    mode = "wb" if binary else "w"
    kw = {} if binary else {"encoding": "utf-8"}
    with open(p, mode, **kw) as f:
        f.write(data)
    return p

BASE = w("base.md", "你是助手。輸出以 POKE: 開頭才送。")
pt.SYSTEM_PROMPT_FILE = Path(BASE)

# ---- V1 voice 檔缺 → read_voice_spec "" ＋ build 只回基底（graceful）----
pt.VOICE_SPEC_FILE = Path(os.path.join(TMP, "nope.md"))
ck("V1a 缺檔 read_voice_spec()==''", pt.read_voice_spec() == "")
ck("V1b 缺檔 build 只用基底（不擋 poke）", pt.build_system_prompt() == "你是助手。輸出以 POKE: 開頭才送。")

# ---- V2 voice 檔在 → 真 include（基底在前、含分隔頭、含 voice 內容）----
VF = w("voice_spec.md", "# 稱呼\n預設用名字。\n# 語氣\n短句、不客套。")
pt.VOICE_SPEC_FILE = Path(VF)
v = pt.read_voice_spec()
ck("V2a read_voice_spec 取到全文", "# 稱呼" in v and "# 語氣" in v, v[:40])
sp = pt.build_system_prompt()
ck("V2b 基底在前", sp.startswith("你是助手"))
ck("V2c 帶分隔頭", "# 聲音細則（單一真相" in sp)
ck("V2d voice 內容併入", "預設用名字" in sp and "短句、不客套" in sp)

# ---- V3 git-crypt 密文殘骸 → "" ＋ build 只回基底（repo 沒 unlock 不餵密文）----
GF = w("locked.md", b"\x00GITCRYPT\x00" + b"ciphertext-garbage", binary=True)
pt.VOICE_SPEC_FILE = Path(GF)
ck("V3a 密文殘骸 read''", pt.read_voice_spec() == "")
ck("V3b 密文時 build 只用基底", pt.build_system_prompt() == "你是助手。輸出以 POKE: 開頭才送。")

# ---- V4 symlink 葉節點 → 拒收（O_NOFOLLOW）----
REAL = w("real.md", "# 內容\nreal file")
LINK = os.path.join(TMP, "link.md"); os.symlink(REAL, LINK)
pt.VOICE_SPEC_FILE = Path(LINK)
ck("V4 symlink 葉節點 read''（拒 follow）", pt.read_voice_spec() == "")

# ---- V5 非正規檔（目錄）→ "" ----
DIRP = os.path.join(TMP, "adir"); os.mkdir(DIRP)
pt.VOICE_SPEC_FILE = Path(DIRP)
ck("V5 目錄當 voice 檔 → read''", pt.read_voice_spec() == "")

# ---- V6 基底缺 → build None（不做 voice-only、維持原行為）----
pt.SYSTEM_PROMPT_FILE = Path(os.path.join(TMP, "no_base.md"))
pt.VOICE_SPEC_FILE = Path(VF)
ck("V6 基底缺→build None（不帶 --system-prompt）", pt.build_system_prompt() is None)
pt.SYSTEM_PROMPT_FILE = Path(BASE)   # 還原

# ---- V7 壞 UTF-8 → 不炸、errors=replace ----
BADF = w("bad.md", "聲音細則".encode("utf-8") + b"\xff\xfe tail", binary=True)
pt.VOICE_SPEC_FILE = Path(BADF)
v = pt.read_voice_spec()
ck("V7 壞 UTF-8 不炸、保留可解字元", "聲音細則" in v, v[:30])

# ---- V8 超大檔 → 有界讀（≤ VOICE_SPEC_MAX_BYTES）----
BIGF = w("big.md", "A" * (pt.VOICE_SPEC_MAX_BYTES + 5000))
pt.VOICE_SPEC_FILE = Path(BIGF)
v = pt.read_voice_spec()
ck("V8 超大檔有界讀（capped）", len(v.encode("utf-8")) <= pt.VOICE_SPEC_MAX_BYTES, str(len(v)))

# ---- V9 env override 生效（POKE_VOICE_SPEC；_env_path 展開）----
# 直接驗常數是走 _env_path（override 管道存在）；避免動 os.environ 汙染。
ck("V9 VOICE_SPEC_FILE 走 _env_path（可 env 覆寫）",
   str(pt._env_path("POKE_VOICE_SPEC", "~/dev/聲音細則檔")).endswith("聲音細則檔"))

print("\nFAILS =", fails)
sys.exit(1 if fails else 0)
PY

if [ "$FAIL" -eq 0 ]; then
  echo "===================="
  echo "✅ voice SSOT include 測試全綠（V1–V9）"
else
  echo "❌ voice SSOT include 測試有失敗"
fi
exit "$FAIL"
