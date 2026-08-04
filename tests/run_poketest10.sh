#!/usr/bin/env bash
# poketest10 — system prompt 的兩條 runtime include（voice SSOT + 事實 SSOT）
# 決策模型 system prompt = 基底 poke_system_prompt.md ＋ 聲音細則檔 ＋ 事實檔（皆 runtime 讀檔 include、非複製）。
# 純本地 mock（自造暫存檔、無網路、無真識別資訊）。可在任何機器跑（含 目標機）。
set -uo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAIL=0
export SRC

echo "===== system prompt include（V1–V9 voice ＋ F1–F5 事實）====="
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
# 事實 include 預設指到不存在的路徑：V1–V9 驗的是 voice 那條，別讓本機真檔（事實檔）
# 混進來害這批斷言變成環境相依。F 段自己開。
pt.USER_FACTS_FILE = Path(os.path.join(TMP, "no_facts.md"))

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

# ---- F 段：事實 SSOT include（第二條 include；紅線不走蒐料層、不會被預算裁掉）----
pt.VOICE_SPEC_FILE = Path(VF)          # 還原成正常 voice 檔
FF = w("user_facts.md", "# 交通\n以自用車代步。提到移動方式一律說「開車」，不要說「騎」。")
pt.USER_FACTS_FILE = Path(FF)

sp = pt.build_system_prompt()
ck("F1a 事實內容併入", "不要說「騎」" in sp)
ck("F1b 帶事實分隔頭", "# 關於他的穩定事實（單一真相" in sp)
ck("F1c 標明是事實不是素材", "這些是事實不是素材" in sp)
ck("F1d 順序＝基底→聲音→事實（約束離輸出最近）",
   sp.index("預設用名字") < sp.index("不要說「騎」"), sp[-80:])
ck("F1e voice 沒被擠掉（兩條 include 並存）", "短句、不客套" in sp and "不要說「騎」" in sp)

# F2 事實檔缺 → 只剩基底＋voice（graceful，絕不擋掉 poke）
pt.USER_FACTS_FILE = Path(os.path.join(TMP, "gone.md"))
sp = pt.build_system_prompt()
ck("F2a 缺檔 read_user_facts()==''", pt.read_user_facts() == "")
ck("F2b 缺檔仍有 voice、不含事實段", "短句、不客套" in sp and "關於他的穩定事實" not in sp)

# F3 事實檔是密文殘骸 / symlink → 同一套防呆（共用 _read_include）
pt.USER_FACTS_FILE = Path(GF)
ck("F3a 密文殘骸 read''", pt.read_user_facts() == "")
pt.USER_FACTS_FILE = Path(LINK)
ck("F3b symlink 葉節點 read''（拒 follow）", pt.read_user_facts() == "")

# F4 兩份都缺 → 完全退回基底（最壞情況維持原行為）
pt.VOICE_SPEC_FILE = Path(os.path.join(TMP, "nope.md"))
pt.USER_FACTS_FILE = Path(os.path.join(TMP, "gone.md"))
ck("F4 兩份都讀不到→只回基底", pt.build_system_prompt() == "你是助手。輸出以 POKE: 開頭才送。")

# F5 env override 管道存在（POKE_USER_FACTS）
ck("F5 USER_FACTS_FILE 走 _env_path（可 env 覆寫）",
   str(pt._env_path("POKE_USER_FACTS", "~/dev/事實檔")).endswith("事實檔"))

print("\nFAILS =", fails)
sys.exit(1 if fails else 0)
PY

if [ "$FAIL" -eq 0 ]; then
  echo "===================="
  echo "✅ system prompt include 測試全綠（V1–V9 ＋ F1–F5）"
else
  echo "❌ system prompt include 測試有失敗"
fi
exit "$FAIL"
