# ADR-002：事件決策模型獨立於心跳決策模型，共用安全骨架、不共用判斷邏輯

> **In English — ADR-002: the event path shares the safety skeleton but not the judgement.**
> Arrivals and departures are one-shot and expire; polling state is a snapshot that can be
> re-read. So they get separate entry points and separate pacing, but share one lock, one
> daily log, one set of circuit breakers. Sharing the log is what stops the user from being
> messaged twice about the same thing.

---

**決策**：到達／離開命名地點時，由 `位置來源` 的 event bridge 寫本地事件檔並叫起一支**獨立的事件決策模型**（`poke_event.py`）。它與心跳決策模型（`poke_tick.py`）**共用安全骨架**——同一把 `poke.lock`、同一份當日 log（總量與去重的帳）、安靜時段、熔斷、at-most-once（送前先落 `last_send`）、`POKE:` fail-safe、送出管道、人格聲音——但**各自擁有判斷邏輯**：事件決策模型自己管新鮮度、同地點冷卻、自己的每日額度與最小間隔。事件來源**不進蒐料層註冊表**。

**為什麼**：

- **不進註冊表**：註冊表的七個來源是「狀態的快照」，可重讀、可被預算裁切、漏讀無妨，唯一去處是心跳決策模型 prompt 的「事件脈絡」欄。到達事件是一次性、有時效、漏掉就沒了。塞進去等於改動心跳決策模型的輸入（違反「現有機制不動」），還會跟其他來源搶總預算。
- **共用安全骨架**：一天被打擾的次數是有限資源，兩個決策模型必須算同一本帳，否則使用者體感是「被敲兩倍」。共用 log 還天生解決跨決策模型去重——心跳決策模型讀當日 log 就會看到事件決策模型講過什麼，不會再講一次。
- **不共用判斷邏輯**：心跳決策模型在找話題，事件決策模型在回應一件剛發生的事，兩者該問的問題不同。同地點冷卻這種概念在心跳那套裡根本不存在。
- **`min_gap` 不可移除**（即使與 `eval_gap` 同值而顯得惰性）：兩者錨點不同——`eval_gap` 錨在「上次問心跳決策模型」、`min_gap` 錨在「上次有人發話」。事件決策模型發話不會動到前者。缺了 `min_gap`，最壞情況是事件講完一分鐘後心跳決策模型又講一則。而 `effective_last_send` 取「標記檔」與「當日 log 最後一則」的較大值，所以事件決策模型只要寫進同一份 log，這道護欄自動生效、不需額外接線。

**考量並放棄的替代**：

- **事件當第八個蒐料來源** — 見上，形狀與去處都不對。
- **事件決策模型自己一套 log 與額度** — 兩邊各算各的，總量失控、且會撞題。
- **在共用 log 行加「哪個決策模型發的」標記** — `ENTRY_RE` 是 `^(ts)\t(.*)$`，第三個 tab 欄位會被吃進訊息本文、污染餵給心跳決策模型的去重素材，還會被 `append_poke` 原樣重寫回檔案。改用事件決策模型自己的狀態檔記帳，對既有解析器零風險。
- **事件決策模型另立 system prompt** — 人格聲音是 SSOT（`poke_system_prompt.md` ＋ 人格檔 的 `voice_spec.md`），兩個決策模型該是同一隻熊。差異屬於「這次要講什麼」，放在提問裡。
- **搶不到鎖時等待重試** — 連發時會堆出一排行程，且此刻另一個決策模型多半正在講同一個時空的事。改成安靜離開、且**不推進水位**，下次事件來時自然重看。

**影響**：

- poke 多一個進入點（`poke_event.py`），由 event bridge 呼叫、不是 launchd。
- 🔴 **金鑰邊界**：event bridge 持金鑰、決策模型不持。子行程預設會繼承整份環境變數，所以 bridge 端以 `clearEnv` 起乾淨環境，決策模型端開機再自我斷言一次（不變式該自我防衛，不靠上游的註解）。違反時 exit 3 並發 🔴。
- 事件的新鮮度以「事件描述的那一刻」判斷，不是「收到的時刻」——離線佇列補傳會在數小時後才把舊的到達寫進資料庫。
- 調參統一走 config JSON 的 `pacing` 區塊（ROADMAP §4），事件決策模型的額度與間隔也在裡面。
- 回歸測試：`tests/run_poketest11.sh`（E1–E13，含金鑰洩漏、搶鎖、天花板、冷卻、畸形事件行）。
