#!/usr/bin/env python3
"""
persona poke — 語料源註冊表（自動探索）。

**加一個語料源要碰的地方＝兩個**：在本目錄放一支模組、在設定 JSON 加一列。
不用改核心、不用註冊名字、不用改設定驗證、不用改決策模型的提示詞。
（改版前要碰九個地方，其中兩個漏掉不會報錯、只會安靜地少一種料——2026-07-26 的坑。）

## 一支來源模組長這樣

    READER = "location_context"      # 設定檔 reader 欄位的值；重複會在載入時就炸
    ANGLE  = "順著他此刻在哪…"        # 這種料可以怎麼拿來戳；只有這輪真的有料才會進決策模型的選項清單
    SINGLETON = False                # True = 整份設定最多只能有一個（如 IG 狀態）
    SCHEMA = {"file": {"kind": "abspath", "required": True}, ...}
    def read(src, ctx) -> Out(...)

`read()` 只決定「挑什麼、講什麼」。排版、預算裁切、健康彙整、餵進提示詞的方式**全部歸核心**，
模組不要自己組 `## 標題` 或自己截長度——那正是舊版七支各寫各的、改口吻要改七個地方的原因。

`read()` 允許拋例外（核心會接住並記成 ERROR），但盡量自己回 ERROR、訊息比較準。
"""
from __future__ import annotations

import importlib
import os
import pkgutil
from collections import namedtuple

# 一段有標題的料。lines 是「一行一句」，核心負責接起來、加標題、裁長度。
Block = namedtuple("Block", "title lines")

# 一個來源這一輪交出的東西。
#   status  OK               有東西
#           EXPECTED_ABSENT  正常沒東西（今天沒寫日記、今天沒排 IG）—— 不是故障
#           ERROR            讀不到（路徑錯、權限、壞格式、密文殘骸）—— 要有訊號
#     🔴 這兩種「都沒東西可講」的情況必須分得開：決策模型看到的內容一樣是空的，
#        但一個代表「今天就是沒事」、另一個代表「這個來源掛了」。分不開的話，
#        來源壞掉的唯一偵測方式是某天有人覺得「它怎麼最近都不提位置」。
#   facts    給程式用的結構化欄位（IG 的發了沒住這）；決策模型看不到，除非模組自己也放進 blocks
#   fresh_at 這份料本身的時間戳（RFC3339 字串或 None），給下游判新鮮度
Out = namedtuple("Out", "status blocks facts fresh_at")
Out.__new__.__defaults__ = ("EXPECTED_ABSENT", (), None, None)


def ok(blocks, facts=None, fresh_at=None):
    return Out("OK", tuple(blocks), facts, fresh_at)


def empty(facts=None):
    return Out("EXPECTED_ABSENT", (), facts, None)


def error(facts=None):
    return Out("ERROR", (), facts, None)


# ============================================================================
# 探索
# ============================================================================
def _discover():
    """掃本套件目錄、載入每支模組、以 READER 建索引。

    重複的 READER 直接拋 —— 兩支模組搶同一個名字時，靜默讓後載入的贏會非常難查
    （設定沒改、行為卻變了）。寧可在 import 當下就炸，那時候一定有人在看。
    """
    reg = {}
    for mod in pkgutil.iter_modules([os.path.dirname(__file__)]):
        if mod.name.startswith("_"):
            continue
        m = importlib.import_module(f"{__name__}.{mod.name}")
        reader = getattr(m, "READER", None)
        if not reader or not callable(getattr(m, "read", None)):
            continue                       # 不是來源模組（工具檔）→ 略過
        if reader in reg:
            raise RuntimeError(f"語料源 reader 名稱重複：{reader}（{reg[reader].__name__} vs {m.__name__}）")
        reg[reader] = m
    return reg


REGISTRY = _discover()
KNOWN_READERS = frozenset(REGISTRY)


def get(reader):
    return REGISTRY.get(reader)


def angle_of(reader):
    m = REGISTRY.get(reader)
    return getattr(m, "ANGLE", None) if m else None


def is_singleton(reader):
    m = REGISTRY.get(reader)
    return bool(getattr(m, "SINGLETON", False)) if m else False


def schema_of(reader):
    m = REGISTRY.get(reader)
    return getattr(m, "SCHEMA", {}) if m else {}
