#!/usr/bin/env python3
"""
確認整包只用標準函式庫。

「零第三方相依」是 README 寫出去的承諾，承諾要有東西守著，不然遲早破——
有人某天 `import requests` 覺得很方便，然後這句話就變成謊話。

**用 AST 不用 regex**：第一版拿 grep 比對 `^import `，結果 `from pathlib import Path`
全被誤判成第三方（CI 開場就紅）。正則要同時處理 import / from-import / 多重 import /
相對 import / 縮排 import，寫得出來也不可靠。AST 直接給你模組名，沒有猜的空間。
"""
from __future__ import annotations

import ast
import sys
from pathlib import Path

# 本專案自己的模組（相對 import 也算）
LOCAL = {"poke_io", "poke_corpus", "poke_sources", "poke_tick", "poke_event",
         "persona_corpus", "inbound_sync_hook"}


def top_level_imports(path: Path):
    tree = ast.parse(path.read_text(encoding="utf-8"), str(path))
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for a in node.names:
                yield a.name.split(".")[0]
        elif isinstance(node, ast.ImportFrom):
            if node.level:            # 相對 import，一定是自己人
                continue
            if node.module:
                yield node.module.split(".")[0]


def main() -> int:
    stdlib = getattr(sys, "stdlib_module_names", None)
    if stdlib is None:
        print("需要 Python 3.10+（要用 sys.stdlib_module_names）", file=sys.stderr)
        return 2
    bad = []
    files = sorted(Path(".").rglob("*.py"))
    for f in files:
        if ".git/" in str(f) or "__pycache__" in str(f):
            continue
        for mod in top_level_imports(f):
            if mod not in stdlib and mod not in LOCAL:
                bad.append((str(f), mod))
    if bad:
        print("偵測到非標準函式庫 import：")
        for f, m in bad:
            print(f"  {f}: {m}")
        print("\n這個專案承諾零第三方相依。要加相依請先改 README，別讓那句話變成謊話。")
        return 1
    print(f"✅ 掃過 {len(files)} 支 .py，全部只用標準函式庫")
    return 0


if __name__ == "__main__":
    sys.exit(main())
