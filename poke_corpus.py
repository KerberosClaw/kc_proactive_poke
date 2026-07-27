#!/usr/bin/env python3
"""
persona poke — 蒐料層核心（純本地讀、**零網路、零 git**）。

## 這一層負責什麼、不負責什麼

    來源模組（poke_sources/）  決定「挑什麼、講什麼」
    核心（本檔）               決定「怎麼排版、給多少預算、健康怎麼彙報、決策模型怎麼看到」

舊版沒有這條線：七支讀取函式各自組自己的 `## 標題`、各自截自己的長度、各自決定回傳形狀，
所以「改口吻」要改七個地方，而 IG 因為多帶一個狀態就變成整層唯一的異類、特判散在三處。

## 對外的三個入口

    load_config(path)   讀 + 驗設定；任何不合法回 None（安裝期擋、執行期降級不炸）
    collect(cfg, dt)    **主要 API**，回結構化的 Corpus（含健康、可用角度、facts）
    gather(cfg, dt)     舊介面，回 (context_text, ig, health, blind) —— 保留給既有呼叫端

## 安全不變式（讀檔那一層在 poke_io.py，改動前先讀那支的檔頭）

外部系統負責碰網路和金鑰、本層只讀本地檔。這條界線是五輪對抗驗證收斂下來的，
顯然但危險的懶路是「給蒐料層一把金鑰直接打 API」——那會同時破掉決策模型零工具的邊界。
要接新的外部能力，一律走「外部腳本寫檔、這裡讀檔」（ADR-001）。
"""
from __future__ import annotations

import json
import os
from collections import namedtuple
from datetime import timedelta

import poke_sources
from poke_io import (DATE8_RE, GITCRYPT_MAGIC, HARD_FILE_CAP, ISO_DATE_RE,  # noqa: F401
                     TW_TZ, cap_bytes, decode, list_md, safe_mtime,
                     safe_read_bytes, safe_read_window)

# 底線開頭的舊名字（讀檔那層搬到 poke_io 之前的稱呼）。既有測試直接用它們，
# 而那套測試是這個系統唯一的安全網——重構的當下不動它。
_decode, _cap_bytes, _list_md, _safe_mtime = decode, cap_bytes, list_md, safe_mtime
_safe_read_bytes, _safe_read_window = safe_read_bytes, safe_read_window
_DATE8_RE, _ISO_DATE_RE = DATE8_RE, ISO_DATE_RE

DEFAULT_TOTAL_BUDGET = 20480
MAX_TOTAL_BUDGET = 131072   # 遠低於 macOS ARG_MAX（~1MB）：提示詞走 argv，過大會讓決策模型必然失敗→熔斷

# 這一輪蒐到的全部東西。
#   sources     每個來源的結果（照設定順序）
#   context     排版好、已裁預算的脈絡文字（不含對話尾巴）
#   tail        放在提示詞最後的區塊（對話尾巴）
#   angles      這一輪真的有料的來源提供的「可以怎麼戳」——決策模型的選項清單由此自動長出來
#   health      {來源 id: OK/EXPECTED_ABSENT/ERROR}
#   health_note 給決策模型看的一行（哪些來源這輪是壞的，別把「沒東西」誤讀成「他今天沒事」）
#   facts       {reader 名: 該來源的結構化欄位}
#   blind       所有內容來源都硬壞了
Corpus = namedtuple("Corpus", "sources context tail angles health health_note facts blind")
SourceResult = namedtuple("SourceResult", "id reader priority out")


def make_corpus(context="", ig=None, health=None, blind=False,
                tail="", angles=None, health_note="", sources=None):
    """手工組一個 Corpus 的便利建構子（八個欄位照順序填很容易錯）。

    給兩種人用：想在測試裡替掉整層蒐料的、以及只想餵一點假料看決策模型怎麼講的。
    傳 `ig` 會順便補上對應的來源與 facts，提醒那條路才走得通。"""
    srcs = list(sources or [])
    fx = {}
    if ig is not None:
        f = dict(ig)
        f.setdefault("max_remind_per_day", 2)
        fx["ig_status"] = f
        srcs.append(SourceResult("ig", "ig_status", 0, poke_sources.Out("OK", (), f, None)))
    return Corpus(srcs, context, tail, list(angles or []), dict(health or {}),
                  health_note, fx, blind)


# ============================================================================
# 設定驗證（欄位規格由來源模組自己宣告，核心不再有 per-reader 分支）
# ============================================================================
def _is_int(v, lo=None, hi=None) -> bool:
    """嚴格 int —— bool 不算（JSON 的 true 會過 isinstance(x, int)）。"""
    if not isinstance(v, int) or isinstance(v, bool):
        return False
    return not ((lo is not None and v < lo) or (hi is not None and v > hi))


def _check_field(kind, spec, v) -> bool:
    if kind == "abspath":
        return isinstance(v, str) and os.path.isabs(v)
    if kind == "str":
        return isinstance(v, str)
    if kind == "int":
        return _is_int(v, spec.get("min"), spec.get("max"))
    if kind == "days":
        # 逐值驗：非空、值只能是 today/tomorrow、不得重複。
        # （typo 或空清單會讓來源永久偽裝成「健康但沒資料」，不會告警。）
        return (isinstance(v, list) and v and all(isinstance(x, str) for x in v)
                and all(x in ("today", "tomorrow") for x in v) and len(set(v)) == len(v))
    if kind == "patterns":
        return isinstance(v, list) and v and all(isinstance(x, str) and x for x in v)
    return False


# 幾個共用數字欄位的範圍，即使來源模組沒宣告也照驗——設定打錯字要在安裝期就擋下來。
_COMMON_RANGES = {"n": (1, 200), "head_lines": (0, 100),
                  "tail_bytes": (1, HARD_FILE_CAP), "byte_cap": (1, HARD_FILE_CAP)}


def load_config(path) -> dict | None:
    """讀 + 驗設定。任何不合法 → None（安裝期擋下；執行期呼叫端當「無蒐料」降級並告警、不炸）。"""
    try:
        with open(path, encoding="utf-8") as f:
            cfg = json.load(f)
    except (OSError, ValueError):
        return None
    if not isinstance(cfg, dict) or cfg.get("schema_version") != 1 \
            or isinstance(cfg.get("schema_version"), bool):
        return None
    srcs = cfg.get("sources")
    if not isinstance(srcs, list) or not srcs:
        return None

    seen_ids, seen_singletons = set(), set()
    for s in srcs:
        if not isinstance(s, dict):
            return None
        sid, reader = s.get("id"), s.get("reader")
        if not isinstance(sid, str) or not sid or sid in seen_ids:
            return None
        if reader not in poke_sources.KNOWN_READERS:
            return None
        seen_ids.add(sid)
        if poke_sources.is_singleton(reader):
            if reader in seen_singletons:   # 例：兩個 IG 來源會各報各的狀態、提醒互相打架
                return None
            seen_singletons.add(reader)
        if "priority" in s and not _is_int(s["priority"], -1000, 1000):
            return None
        for k, (lo, hi) in _COMMON_RANGES.items():
            if k in s and not _is_int(s[k], lo, hi):
                return None
        for field, spec in poke_sources.schema_of(reader).items():
            if field not in s:
                if spec.get("required"):
                    return None
                continue
            if not _check_field(spec.get("kind", "str"), spec, s[field]):
                return None

    tb = cfg.get("total_budget_bytes")
    if tb is None:
        cfg["total_budget_bytes"] = DEFAULT_TOTAL_BUDGET
    elif not _is_int(tb, 1, MAX_TOTAL_BUDGET):
        return None                          # 明寫了非法值＝設定錯，拒收（安裝期就擋）
    return cfg


# ============================================================================
# 排版（唯一一個決定料長什麼樣的地方）
# ============================================================================
def _render(blocks) -> str:
    return "\n".join(f"## {b.title}\n" + "\n".join(b.lines) + "\n" for b in blocks)


def _fit(chunks, total):
    """兩輪預算：先每源保底公平份額，剩下的再照優先序補滿。

    為什麼要兩輪：單一大來源（例如今天日記寫很長）在一輪制下會吃光預算、把後面的來源
    整個餓死，而且完全沒有訊號。保底不設硬下限——硬下限會突破各來源自己的 byte_cap，
    也會讓排在後面的來源拿到 0。"""
    taken = [0] * len(chunks)
    used = 0
    if not chunks:
        return taken
    reserve = max(1, total // len(chunks))
    for i, b in enumerate(chunks):
        t = min(len(b), reserve, total - used)
        if t <= 0:
            break
        taken[i] = t
        used += t
    for i, b in enumerate(chunks):
        if used >= total:
            break
        t = min(len(b) - taken[i], total - used)
        if t > 0:
            taken[i] += t
            used += t
    return taken


# ============================================================================
# collect —— 主要入口
# ============================================================================
_STATUS_WORD = {"ERROR": "讀不到（來源異常）", "EXPECTED_ABSENT": "今天沒有資料（來源正常）"}


def collect(cfg, dt) -> Corpus:
    """跑完所有來源、排版、裁預算。純本地讀、**絕不拋**。"""
    ctx = {
        "today8": dt.strftime("%Y%m%d"),
        "tomorrow8": (dt + timedelta(days=1)).strftime("%Y%m%d"),
        "today_iso": dt.strftime("%Y-%m-%d"),
        "now": dt,
    }
    results, health, facts = [], {}, {}
    content_total = content_err = 0

    for s in cfg.get("sources", []):
        if not isinstance(s, dict):
            continue
        reader = s.get("reader")
        sid = s.get("id", reader or "?")
        mod = poke_sources.get(reader)
        if mod is None:
            health[sid] = "ERROR"
            continue
        pr = s.get("priority", 0)
        if not isinstance(pr, int) or isinstance(pr, bool):
            pr = 0                            # 畸形優先序不該炸掉整包蒐料
        try:
            out = mod.read(s, ctx)
        except Exception:                     # noqa: BLE001 —— 一個來源壞掉不能拖垮其他來源
            out = poke_sources.error()
        health[sid] = out.status
        if out.facts:
            facts[reader] = out.facts
        # 只有「會出現在脈絡裡的來源」才算進失明判定：純狀態來源（IG）讀不到，
        # 不代表決策模型沒料可講。
        if getattr(mod, "ANGLE", None) is not None or out.blocks:
            content_total += 1
            if out.status == "ERROR":
                content_err += 1
        results.append(SourceResult(sid, reader, pr, out))

    # ---- 分流：本文 / 尾巴（對話），以及共用預算 / 自有預算 ----
    body, tail_blocks, angles = [], [], []
    for r in sorted(results, key=lambda x: x.priority, reverse=True):
        if r.out.status != "OK" or not r.out.blocks:
            continue
        mod = poke_sources.get(r.reader)
        angle = getattr(mod, "ANGLE", None)
        if angle:
            angles.append(angle)
        if getattr(mod, "PLACEMENT", "body") == "tail" or not getattr(mod, "SHARED_BUDGET", True):
            tail_blocks.extend(r.out.blocks)   # 有自己長度上限的料不跟其他來源搶同一份預算
        else:
            body.append(r.out.blocks)

    total = int(cfg.get("total_budget_bytes", DEFAULT_TOTAL_BUDGET))
    chunks = [_render(blocks).encode("utf-8") for blocks in body]
    taken = _fit(chunks, total)
    context = "\n".join(b[:t].decode("utf-8", "ignore")
                        for b, t in zip(chunks, taken) if t > 0).strip()
    context = cap_bytes(context, total)   # 接合用的分隔符沒算進 taken → 對完整輸出再硬封頂

    # ---- 健康：不只拿來過濾，要讓決策模型看得到 ----
    # 沒有這一段的話，「來源掛了」跟「今天真的沒事」在決策模型眼裡長得一模一樣，
    # 而偵測壞掉的唯一方式會變成某天有人覺得「它怎麼最近都不提位置」。
    notes = []
    for r in results:
        if r.out.status not in _STATUS_WORD:
            continue
        mod = poke_sources.get(r.reader)
        if getattr(mod, "ANGLE", None) is None and r.out.status != "ERROR":
            continue                          # 純狀態來源正常沒東西，不用報給決策模型
        notes.append(f"- {r.id}：{_STATUS_WORD[r.out.status]}")
    health_note = "\n".join(notes)

    blind = content_total > 0 and content_err == content_total
    return Corpus(results, context, _render(tail_blocks).strip(), angles,
                  health, health_note, facts, blind)


# ============================================================================
# gather —— 舊介面（保留：既有呼叫端與回歸測試靠它）
# ============================================================================
def gather(cfg, dt):
    """回 (context_text, ig, health, blind)。**新的呼叫端請用 collect()**，
    它多給了可用角度、健康敘述與各來源的結構化欄位。"""
    c = collect(cfg, dt)
    ig = c.facts.get("ig_status") or {}
    text = (c.context + "\n" + c.tail).strip() if c.tail else c.context
    return (text,
            {"status": ig.get("status", "UNKNOWN"), "today_type": ig.get("today_type")},
            c.health, c.blind)


# ============================================================================
# 舊的單支讀取函式（相容層）
# ============================================================================
# 這幾支在改版前是核心的內部函式，既有的回歸測試大量直接呼叫它們。
# **新程式不要用**——要單獨測一個來源請直接 `import poke_sources.<模組>` 呼叫 `read()`，
# 拿得到完整的 Out（含 facts 與新鮮度），這裡是攤平過的舊形狀。
#
# 留著的理由很單純：那套測試是這個系統唯一的安全網，而它保護的是一個正在對真人發訊息的
# 東西。為了讓核心好看去改動四十幾處斷言，等於在重構的當下把安全網剪開。
# 等測試改寫成打新介面之後，這一段可以整段刪掉。
def _flat(out):
    return [(b.title, "\n".join(b.lines)) for b in out.blocks], out.status


def _r_journal(src, ctx):
    import poke_sources.journal as m
    return _flat(m.read(src, ctx))


def _r_wiki_entries(src, ctx):
    import poke_sources.wiki_entries as m
    return _flat(m.read(src, ctx))


def _r_wiki_people(src, ctx):
    import poke_sources.wiki_people as m
    return _flat(m.read(src, ctx))


def _r_open_slots(src, ctx):
    import poke_sources.open_slots as m
    return _flat(m.read(src, ctx))


def _r_persona_journal(src, ctx):
    import poke_sources.persona_journal as m
    return _flat(m.read(src, ctx))


def _r_location(src, ctx):
    import poke_sources.location as m
    return _flat(m.read(src, ctx))


def read_ig_status(src, ctx):
    """回 ({status, today_type}, health)。"""
    import poke_sources.ig as m
    out = m.read(src, ctx)
    f = out.facts or {}
    return {"status": f.get("status", "UNKNOWN"), "today_type": f.get("today_type")}, out.status
