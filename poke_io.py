#!/usr/bin/env python3
"""
persona poke — 讀檔底層（安全紀律住這一層，來源模組不各自抄一份）。

從 poke_corpus.py 抽出來的原因：來源模組（poke_sources/）和核心（poke_corpus）都要用，
放在核心會造成循環 import。抽出來還有一個副作用是好的——**安全紀律只有一份**，
來源模組不可能「忘記做路徑檢查」，因為它們根本沒有別的讀檔方式。

這一層的每個不變式都是對抗驗證留下來的，改動前先讀 docs/VERIFICATION_LOG.md：
- **路徑限制**：realpath 後必須仍在來源 root 底下 + O_NOFOLLOW 拒符號連結 + 只收正規檔（P0-4）
- **GITCRYPT 防呆**：檔頭是 b"\\x00GITCRYPT\\x00" → 當該檔不可用（半 checkout 殘骸不餵密文）（P1-1）
- **bounded stable-read**：讀前後比 size/mtime，不穩 retry 一次後放棄（讀到寫一半→跳過）（P1-10）
- **有界讀**：單檔硬上限 HARD_FILE_CAP，防病態大檔吃爆記憶體
"""
from __future__ import annotations

import os
import re
import stat
from datetime import datetime, timedelta, timezone
from pathlib import Path

TW_TZ = timezone(timedelta(hours=8))

GITCRYPT_MAGIC = b"\x00GITCRYPT\x00"
HARD_FILE_CAP = 262144                             # 單檔硬讀上限
DATE8_RE = re.compile(r"^(\d{8})\.md$")            # 嚴格日期檔名 YYYYMMDD.md
ISO_DATE_RE = re.compile(r"(\d{4}-\d{2}-\d{2})")   # 錨定用（配 .match）


def safe_mtime(p: Path) -> float:
    try:
        return p.stat().st_mtime
    except OSError:
        return 0.0


def _guard(root, target):
    """共用的路徑守衛。回 realpath 後的目標，或 None（不安全）。"""
    try:                                   # 拒符號連結葉節點（不 realpath 前先 lstat；P0-4）
        if stat.S_ISLNK(os.lstat(target).st_mode):
            return None
    except OSError:
        return None
    try:
        root_r = os.path.realpath(root)
        tgt_r = os.path.realpath(target)
    except OSError:
        return None
    if tgt_r == root_r:                    # target 就是 root 本身（非檔）
        return None
    try:                                   # realpath 後必須仍在 root 底下（擋符號連結逃逸 / .. 穿越）
        if os.path.commonpath([root_r, tgt_r]) != root_r:
            return None
    except ValueError:
        return None
    return tgt_r


def safe_read_bytes(root, target, max_bytes: int, tail: bool = False) -> bytes | None:
    """回 target 前/後 max_bytes 位元組，或 None（不安全/讀不到/密文殘骸/讀不穩）。"""
    max_bytes = min(int(max_bytes), HARD_FILE_CAP)
    tgt_r = _guard(root, target)
    if tgt_r is None:
        return None
    for _ in range(2):                     # stable-read：不穩 retry 一次
        try:
            fd = os.open(tgt_r, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        except OSError:
            return None
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode):
                return None
            size = st.st_size
            if size >= len(GITCRYPT_MAGIC) and os.pread(fd, len(GITCRYPT_MAGIC), 0) == GITCRYPT_MAGIC:
                return None                # git-crypt 密文殘骸
            if tail and size > max_bytes:
                data = os.pread(fd, max_bytes, size - max_bytes)
            else:
                data = os.pread(fd, min(size, max_bytes), 0)
            st2 = os.fstat(fd)
            if (st2.st_size, st2.st_mtime_ns) == (st.st_size, st.st_mtime_ns):
                return data                # 讀取期間沒被動 → 穩定
        finally:
            os.close(fd)
    return None                            # retry 後仍不穩 → 放棄


def safe_read_window(root, target, head_bytes: int, tail_bytes: int):
    """單一 fd 內**同快照**讀 (head, tail, size)，或 None。安全紀律同 safe_read_bytes。
    - c8：head/stat/tail 三次分開讀之間檔案被換掉會拼出跨快照殘骸 → 改一次 fd 全取。
    - a5：head 視窗夾到 tail 起點前、不重疊；小檔（size≤tail_bytes）head 回 b""（tail 已含全文）。"""
    head_bytes = min(int(head_bytes), HARD_FILE_CAP)
    tail_bytes = min(int(tail_bytes), HARD_FILE_CAP)
    tgt_r = _guard(root, target)
    if tgt_r is None:
        return None
    for _ in range(2):
        try:
            fd = os.open(tgt_r, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        except OSError:
            return None
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode):
                return None
            size = st.st_size
            if size >= len(GITCRYPT_MAGIC) and os.pread(fd, len(GITCRYPT_MAGIC), 0) == GITCRYPT_MAGIC:
                return None
            tb = min(tail_bytes, size)
            tail = os.pread(fd, tb, size - tb) if tb > 0 else b""
            if size <= tail_bytes:
                head = b""                                          # tail 已涵蓋全檔、不重複取
            else:
                head = os.pread(fd, min(head_bytes, size - tb), 0)   # 夾到 tail 起點前、不重疊
            st2 = os.fstat(fd)
            if (st2.st_size, st2.st_mtime_ns) == (st.st_size, st.st_mtime_ns):
                return head, tail, size                             # 同快照穩定
        finally:
            os.close(fd)
    return None


def decode(b: bytes | None) -> str:
    return b.decode("utf-8", errors="replace") if b is not None else ""


def cap_bytes(s: str, cap: int) -> str:
    """以 **UTF-8 bytes** 精確截斷（cap 語意統一為 bytes；CJK 下字元截會膨脹 3 倍）。"""
    b = s.encode("utf-8")
    return s if len(b) <= cap else b[:cap].decode("utf-8", "ignore")


def list_md(root: Path, need_regular: bool = True):
    """列 root 底下的 .md（不遞迴）。回 None 代表 root 本身有問題（typo/搬家/權限）。"""
    try:
        out = []
        for p in root.iterdir():
            if p.suffix != ".md":
                continue
            if need_regular and (p.is_symlink() or not p.is_file()):
                continue
            out.append(p)
        return out
    except OSError:
        return None


def parse_iso(s):
    """RFC3339 → tz-aware datetime，或 None（naive 一律拒，同 poke_tick 紀律）。"""
    try:
        t = datetime.fromisoformat(str(s).replace("Z", "+00:00"))
    except (ValueError, TypeError, AttributeError):
        return None
    return t if t.tzinfo is not None else None


def fmt_hm(s):
    """RFC3339 → 台灣 'HH:MM'，或 None。"""
    t = parse_iso(s)
    return t.astimezone(TW_TZ).strftime("%H:%M") if t is not None else None
