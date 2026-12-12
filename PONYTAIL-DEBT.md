# Ponytail 債務清冊

刻意簡化的紀錄，避免「以後再說」變成「永遠不做」。
重新產生：`grep -rn 'ponytail:' .`（或 `/ponytail-debt`）。

最後盤點：2026-12-13 — 4 markers, 2 with no trigger.

## MOD/.../42/media/lua/server/MinidoracatMiniMapZonesServer.lua

- **:56** per-player 冷卻表 `lastServedMs` 不清理斷線玩家
  - ceiling: 殘留有界（並發玩家數），量級小
  - upgrade: 未指定 — `no-trigger`
- **:223** 送包佇列用 `table.remove(q, 1)` 出隊
  - ceiling: O(n) 出隊；常態數包，重型檔加十幾位玩家同時進場可到數千包
  - upgrade: 佇列長到值得時換 head-index

## MOD/.../42/media/lua/shared/MinidoracatZonesShared.lua

- **:1095** 備份以 `readLine`、`concat("\n")` 逐行還原
  - ceiling: 行尾符/CRLF 不保留，僅保證「逐行內容一致」（JSON 可還原）
  - upgrade: 換版要另存兩個完整目錄；不把文字備份當作位元組備份 — `no-trigger`

## scripts/sync_mod.ps1

- **:667** 判斷兩個目錄是否同一個時只比建立時間
  - ceiling: 不同目錄剛好建立時間相同時判 unknown（算忙碌、不殺），擋住並行輪次
  - upgrade: 實際遇到再升級成 Windows handle／file identity（volume serial＋file index）比對

## 判讀

shared:1095 是文字備份的已知限制，詳見 `.claude/skills/minimap-zones-dev/references/zones-json.md`。server:56 若玩家連線 ID 長期累積，需重新評估冷卻表的大小。
