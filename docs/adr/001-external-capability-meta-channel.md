# ADR-001：外部能力橋接走「外部抓取寫本地檔 ＋ poke log META 旁路」，poke 不打網路

> **In English — ADR-001: external capabilities fetch to a file; the gathering layer only
> reads files.** Anything that needs the network or a credential runs *outside* this system
> and writes a local file. The decision model never holds a key and never makes a network
> call. The obvious shortcut — "just give it an API key" — is explicitly rejected here,
> because it would quietly dissolve the no-tools boundary that everything else rests on.

---

**決策**：poke 要接的外部能力源（首發 GPS／`位置來源`，後續天氣／HomeKit）一律由 **poke 之外、持 api key 的抓取腳本**打服務並寫成本地檔，poke 蒐料層只讀檔——決策模型與蒐料層永不持金鑰、永不主動打網路。需讓**主人格**事後接住、且它自己查不回來的「可行動／瞬時脈絡」（如 poke 當下座標），走 poke log 的 **META 旁路**：不進 Telegram、只經現有 inbound hook 注入主人格；META 由 code 決定性附掛，送出端只送 `POKE:`。

**為什麼**：守蒐料層「本地檔 ＋ 零外部呼叫、決策模型零工具」的安全不變式（5 輪對抗驗證收斂的骨架）。顯然但危險的懶路＝「給 poke 一把 key 直接打 API」，會破 `POKE:` fail-safe 與零工具邊界、未來易被當優化「修」進去，故明文否決。META 交 code 而非決策模型自由寫，因決策模型零工具、模糊，會幻覺出不存在的路徑／參數。

**考量並放棄的替代**：
- **主人格即時自讀來源、不預存 META** — 對持久可發現物（如 `社群排程來源` 的圖）夠用，但瞬時世界狀態（poke 當下 GPS）主人格晚點查不回，故 META 仍必要。
- **另建 note 信箱基建傳 META（ROADMAP §6）** — 選複用現有 poke log／hook 通道，不新增基建。
- **poke 持 key 直打 GPS API** — 否決（破不變式，見上）。

**影響**：poke log 從純人看訊息變雙通道（人看的 `POKE:` ＋ 主人格看的 `META:`）；parser／counter 須認得 META、不計為一則 poke。實作規格（log 編碼、hook 呈現、reader 附值）另立，不在本 ADR。
