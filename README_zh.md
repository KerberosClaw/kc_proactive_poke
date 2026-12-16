# proactive-poke — 一個大多數時候決定閉嘴的 AI

[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![Python 3.11+](https://img.shields.io/badge/Python-3.11+-blue.svg)](https://www.python.org/)
[![Tests](https://img.shields.io/badge/tests-340%2B%20local%20checks-brightgreen.svg)](tests/)
[![No dependencies](https://img.shields.io/badge/dependencies-none-lightgrey.svg)](#你需要準備什麼)

[English](README.md)

市面上的 AI 助理都很有禮貌：你不開口，它就乖乖躺在那裡等你投幣。有用，但也有點像
養了一隻只會在你按門鈴時才叫兩聲的狗。

這個專案反過來做——讓常駐的 AI 人格**不等你開口**，每隔一段時間自己想一遍
「現在有沒有什麼值得主動敲他的事」，覺得有就自己發訊息過來。

不是定時空敲，也不是「嗨，在嗎」那種罐頭（那個我們試過，體感就是已讀不回的沉默，
很快就讓它退役了）。它會讀過你的筆記、行事曆、位置、以及你們最近的對話，然後
**大多數時候決定閉嘴**。

> 這套東西的價值不在「AI 會傳訊息給你」——那個排程器加一行 shell 就有了。
> 在於**它判斷「現在不該講話」的那些時候**。

**完整設計與取捨看 [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)**（含五張圖）。

---

## 它長怎樣

```mermaid
flowchart LR
    SCHED["排程器"] --> GATHER["蒐料層"]
    SRC["九種語料源<br/>都是本地檔"] --> GATHER
    GATHER --> PROMPT["組提示詞"]
    PROMPT --> MODEL["決策模型<br/>零工具 · 只能吐文字"]
    MODEL --> FS{"開頭是 POKE: ?"}
    FS -->|否| DROP["這輪不講話"]
    FS -->|是| SEND["送出"]
    SEND --> CHAT["聊天軟體"]
```

另外還有一條 push 通道（**事件 sidecar**）。因為有些事漏掉就是漏掉了——
「他剛到某個地方」這種，等下一輪排程再講，人早就走了。

## 三個核心設計（都是被現實教出來的）

**一、決策模型是零工具的。** 它只能吐文字，不能執行任何動作。輸出開頭不是 `POKE:`
就整則吞掉——模型漂移、忘了寫、字數爆掉，一視同仁。

第一版不是這樣設計的：原本是「沒話講就回哨兵、其餘照送」。那是 fail-open，模型只要
漂一次，就會有奇怪的東西直接落到真人手機上。改成正向 marker 之後，模型出任何意外都
只會變成「這輪沒講話」。**寧可漏一則，也不亂送給真人。**

**二、來源決定講什麼、核心決定怎麼講。** 一支模組一個來源，自己宣告設定欄位規格與
「這種料可以怎麼拿來戳」。**加一個來源＝放一支模組 + 設定加一列**，核心零改動。

改版前不是這樣。加一個來源要碰九個地方，而其中兩個漏掉**完全不會報錯**——某個來源
接上很久了，提示詞裡的清單還停在舊的幾種，於是模型從頭到尾沒用過它。沒有錯誤、
測試也測不出來，就只是安靜地少一種料。

**三、「沒東西」跟「壞掉」分得開。** 兩者在模型眼裡都是空的，但一個代表
「今天就是沒事」、另一個代表「這個來源掛了」。

不分開的話，來源壞掉的唯一偵測方式，是某天有人終於覺得「它怎麼最近都不提位置」。
那不叫監控，那叫碰運氣。

## 你需要準備什麼

- macOS（排程走 launchd）+ Python 3.11+，**零第三方套件**
- 一個吃 `-p` 的 LLM CLI（預設接 Claude Code，換別的改一個環境變數）
- 一支送訊息的可執行檔——收 `<emoji> <文字>`、回 0 算成功。
  範例在 [`examples/notify-example.sh`](examples/notify-example.sh)，換聊天軟體＝換這支

**時區固定在 UTC+8。** 日界、安靜時段（預設 03:00–06:00）、每日上限與提示詞裡的時間，
一律用 `poke_tick.py` 寫死的 UTC+8，不看系統時區。你不在 UTC+8 的話，設定檔 `pacing` 的
`quiet_start_h`／`quiet_end_h` 要先換算成 UTC+8 的鐘點再填，換算方法見
[`docs/TRAVEL_QUIET_HOURS.md`](docs/TRAVEL_QUIET_HOURS.md)。

## 最短路徑

```bash
mkdir -p ~/.config/proactive-poke
cp poke_corpus_config.example.json ~/.config/proactive-poke/config.json
$EDITOR ~/.config/proactive-poke/config.json     # 把路徑換成你自己的、刪掉用不到的來源
$EDITOR poke_system_prompt.md                    # 🔴 這步才是重點，見下

POKE_NOTIFY_CMD=/path/to/your/notify \
PERSONA_PROJECT_DIR=/path/to/your/agent/transcripts \
POKE_CORPUS_CONFIG=~/.config/proactive-poke/config.json \
bash install.sh
```

裝排程前可以先試下面兩個指令，兩者都不會傳訊息。
`--dry` 不寫評估與送出標記，仍會呼叫一次決策模型，將來源內容交給你設定的模型。
模型失敗時可能寫入或裁短 `delivery_failures.log`。詳見[安全須知](#安全須知)。

```bash
POKE_CORPUS_CONFIG=... python3 poke_tick.py --dry --force
python3 persona_corpus.py --list     # 各來源現在健不健康
```

## 🔴 真正花時間的不是安裝，是那份人格設定

`poke_system_prompt.md` 可以直接用，但它刻意寫得很中性——像徵才啟事一樣，
每個字都對，加起來沒有人味。**改它才是重點。**

而且難的地方不直覺：你得同時寫下兩條方向相反的規則。「別惜字如金」跟
「別為了湊次數硬掰一個話題」。只寫前者它會變吵，只寫後者它可以整天不吭聲。
中間那條線用規則描述不出來，只能一個例子一個例子往那邊逼近。

檔頭有寫怎麼改。輸出格式那段別動——那是安全骨架，不是風格。

**如果你已經有一個養好的 AI 人格**（例如用
[kc_agent_persona_pack](https://github.com/KerberosClaw/kc_agent_persona_pack)
那套跨 session 延續下來的），有個更快的路：**把這個檔丟給它看，請它自己填。**

它比你更知道自己講話什麼樣子——那些你講不出來但一看就知道對不對的細節（開場習慣、
什麼時候該閉嘴、哪種玩笑接得住哪種接不住），它自己描述得比你準。你負責審，
它負責寫。

## 決策模型的輸出契約

改人格設定、換模型或換 CLI 之前先看這段。程式只用下面這幾條判斷要不要送，
每一條都寫死在 [`tests/run_poketest14.sh`](tests/run_poketest14.sh)：

- 輸出去掉頭尾空白後，**開頭必須正好是 `POKE:`**（大小寫敏感、半形冒號）。
  前面多一個字、引號、粗體或程式碼框，都算不是。
- **只取 `POKE:` 那一行。** 後面的行一律丟掉，不會送出，不會寫進紀錄，也不會被解析。
  訊息要寫在 `POKE:` 同一行；那行是空的就不送。
- 行內連續空白併成一個，控制字元會拿掉。超過 300 字整則丟掉，不截斷。
- 其他任何輸出（`<<NO_POKE>>`、空輸出、只有空白）都是「這輪不講話」，算一次完成的評估，不算失敗。
- 只有 CLI 非 0 退出、逾時或找不到執行檔才算失敗：不送，並計入熔斷（連續 5 次就停 6 小時）。

所以想讓模型先推理，或輸出多行的結構化結果時，`POKE:` 那行一定要放在最前面。
放在後面的話，每一輪都會被當成不講話，也不會有錯誤訊息；唯一的訊號是連續 10 小時
沒送出時發出的 🟡 提醒（一天最多一次）。事件路徑（`poke_event.py`）用的是同一套規則。

## 附的九個來源是範例，不是規格

它們反映的是原作者自己的筆記結構（每日筆記、人物筆記、標了「待補」的欄位、
社群排程表、位置、行事曆、對話尾巴…）。**你的筆記長得不一樣是正常的**——
刪掉用不到的，照著 [`poke_sources/`](poke_sources/) 裡任何一支的形狀寫你自己的。

換個角度看，那九支同時也是這個介面最好的文件：與其讀規格，不如看九個真的在跑的例子。

## 這些檔案都在幹嘛

```
poke_tick.py              排程進入點：閘門 → 蒐料 → 決策模型 → fail-safe → 送出
poke_event.py             事件進入點：被 sidecar 叫起來，只講剛發生的那件事
poke_corpus.py            蒐料層核心：設定驗證 / 排版 / 預算 / 健康彙整
poke_io.py                讀檔底層：安全紀律只有這一份
poke_sources/             一支模組一個來源
persona_corpus.py         把料撈出來給人或給常駐人格看（唯讀）
inbound_sync_hook.py      把發過的訊息回灌常駐人格，讓它接得上
install.sh / uninstall.sh 安裝 / 一鍵回退
examples/                 各來源要倒出的形狀、送出管道範例
tests/                    回歸測試（340+ 條）
docs/ARCHITECTURE.md      全景設計
docs/adr/                 四份決策紀錄
docs/TRAVEL_QUIET_HOURS.md 出國期間把安靜時段位移過去的程序
scripts/leak_scan.py      發布前的外洩掃描（會先自我測試，確認自己沒壞才相信結果）
.github/workflows/        CI：每次推送跑全套測試 + 外洩掃描
```

## 測試

```bash
for f in tests/run_poketest*.sh; do bash "$f"; done
```

340+ 條，純本地 mock：無網路、不碰真實資料、**不送任何訊息**。最後那條不是客套話——
這是一個會主動傳訊息給真人的東西，測試要是會送出去，跑一次全套就等於連環騷擾。
安裝與移除的測試也用假的 `launchctl`，不會動到你已經裝好的排程。

## 安全須知

這東西會讀你的筆記、然後主動傳訊息給你。它碰得到什麼，值得先講清楚。

**它不打網路、也不持任何金鑰。** 蒐料層永遠只讀本地檔。要碰網路或憑證的東西一律跑在
這個專案**之外**、寫成檔案給它讀——為什麼這條界線存在、以及為什麼那個顯而易見的捷徑
被否決了，看 [`docs/adr/001-external-capability-meta-channel.md`](docs/adr/001-external-capability-meta-channel.md)。

**決策模型跑在零工具環境**（`--tools "" --strict-mcp-config`）。它讀不了檔、跑不了指令、
連不到任何 MCP。它唯一的輸出是一行文字，而那行不是 `POKE:` 開頭就會被丟掉。

**你的資料會進到你指定的那個 LLM。** 你設定的來源會被讀出來放進提示詞。如果你接的是
雲端模型，那些內容就離開了你的機器——請據此決定要開哪些來源。除此之外它不送去任何地方。

**送出用的憑證住在你自己的 notify 腳本裡**，不在這裡。這個專案只知道一個可執行檔的路徑。

**事件 sidecar 是唯一可能持金鑰的元件**，而它用清空過的環境去叫下游；下游那側開機時
會自我斷言沒有任何憑證變數流進來。見 [`docs/adr/002-event-judge.md`](docs/adr/002-event-judge.md)。

**發現問題？** 開個 issue。如果是敏感的，issue 裡先說一聲、細節不用寫，我們再接手。

## 授權

MIT
