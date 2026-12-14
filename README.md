# MinidoracatMiniMapZonesFor42

[Minidoracat MiniMap](https://github.com/Minidoracat) 主 MOD 的**伺服器自訂區域 addon**：
伺服器端一份 `zones.json` 定義任意矩形區域，主 MOD 在小地圖與世界地圖上畫出半透明填色＋
框線＋置中名稱標籤。純資料 MOD——繪製、開關、統一設定視窗全在主 MOD
（`registerZoneProvider` / `registerZoneAction` API），本包只負責「資料從哪來」。

- **需要主 MOD**：`MinidoracatMiniMapFor42` **42.19.0-0.8.0 以上**（`require=` 確保
  存在與載入順序；版本過舊時本包版本守衛安靜降級，不 crash、不影響主 MOD 其餘功能）
- **遊戲版本**：**Build 42.23.0 以上**（`versionMin=42.23.0`：讀寫改用 42.23 新增的
  `getModStorage()`）。`require=` 另會連帶檢查主 MOD 的 `versionMin`；單人／多人皆可用

## 到哪裡編輯區域

多人只改伺服器的檔案，單機改自己的。以下從遊戲資料夾（預設 `Zomboid`，有指定 `-cachedir` 就用該目錄）算起：

- 現行（42.23 起）：`mod_storage/minidoracatminimapzonesfor42/MinidoracatMiniMapZones/zones.json`，不是主地圖的資料夾。
- 舊位置（42.22 以前）：`Lua/MinidoracatMiniMapZones/zones.json`

優先讀新位置，缺少該檔才回讀舊位置。**讀取不會搬檔**，生成範本和備份只寫入當前版本的位置。兩邊都有檔時，刪新檔可能讓舊區域重現。請寫 `{"zones":[]}` 清空。新檔空白又有舊檔時會停止自動生成與重載，請先比對兩份；讀不到、整檔解析失敗或超限時沿用上次成功載入的內容。

**升級或回復**：先停服並暫停外部工具，分別備份兩邊的整個區域資料夾（含遷移記號及歷次備份）。如果沒有 `migratedToJsonV2.txt`，先跨資料夾比對 `zones.txt` 和 `zones.json`；即使檔名不同也不要直接合併，放在一起會優先搬入 TXT。確認哪份生效後才複製缺少的檔案，有衝突先停下核對。逐檔比對無誤後，將舊副本移出遊戲會讀取的位置。回舊版前先保全新版期間的修改，再依同樣步驟反向處理。外部程式只讀寫選定的一份；重新啟動後核對名稱、矩形和實際地圖，重置工具先預覽目標與受保護範圍，確認相符才恢復排程。地圖標示本身不提供保護。

## 特色

- **伺服器自訂區域**：用上方的 `zones.json` 定義區域，
  外部程式可直接寫入（活動範圍工具、重置區標記工具等）；伺服器驗證後即時廣播全體，
  輪詢間隔 sandbox 可調（`PollIntervalSeconds`，預設 60 秒）。玩家進服時自動同步所有區域，
  資料沒收齊就每 10 秒重試，含第一次最多請求 12 次，收齊即停止。
- **檔名改回 `zones.json`（0.3.0）**：遊戲 42.20.0 曾把 `.json` 排除在 Lua 寫檔副檔名
  白名單之外（0.2.0 因此暫改 `zones.txt`），**42.20.1 已把 `.json` 加回**，故正典檔改回
  `zones.json`。0.2.0 的 `zones.txt` 首次啟動自動原樣搬入 `zones.json`（一次性，marker
  檔記錄；覆寫前若 `zones.json` 已有內容，會先原樣備份為 `zones.premigrate.bak.json`）。
  若兩個位置的檔案衝突而無法確認哪份該搬，會中止遷移；先核對備份與內容再重啟。
  已完成遷移就不會再從 `zones.txt` 復活。外部程式請改寫 `zones.json`。
  > 升級提醒：本包**不會**去猜磁碟上既有的 `zones.json` 是不是 42.19 時代的舊檔（那種推論
  > 會誤刪真實資料）。若你在 0.2.0 期間刪過 `zones.txt` 來清空區域、且機器上還留著更早的
  > `zones.json`，升級後可能看到舊區域重新出現——直接編輯或清空 `zones.json` 即可。
- **純地圖顯示**：區域僅為視覺標示，不含 PVP／安全區等任何遊戲機制
- **自動示範範本**：首次啟動自動生成四個示範區域（含多矩形 L 形），文字依伺服器語系
  （本 MOD 的 12 種介面語言皆可；其他語系為英文）；執行期確認兩處都缺檔才重生空範本
- **生成區域範本按鈕**：統一設定視窗語言下拉＋按鈕；確認視窗防誤按、現有檔先備份為
  `zones.<時間戳>.bak.json` 再覆寫；伺服器上需「管理模組」權限
- **`/reloadzones`**：管理員聊天指令，立即強制重讀＋全體廣播（單機走本地重讀）
- **`enabled` 欄位**：`"enabled": false` 保留座標暫時隱藏，不必刪除
- **壞資料容錯**：錯誤條目跳過並記錄，不影響其他區域；上限：總數 ≤2000、
  單區域 rects ≤64、整檔 ≤約 1 MB（超過時整個檔案不載入，沿用已載入的區域；
  2000 個區域平均每個約 500 bytes，區域多時請存成不縮排的 JSON）

## 截圖

| | |
|---|---|
| ![伺服器自訂區域（小地圖示範）](docs/screenshots/server-zones-demo.png) | ![zones.json 範例](docs/screenshots/zones-json-example.png) |

## zones.json 格式

直接寫區域陣列，或像下方範例把陣列放在 `zones` 欄位。只有一個區域也要放進陣列。
要清空請用 `[]` 或 `{"zones":[]}`。重新讀檔時，單一區域物件、`{}`、`{"zones":{}}`、
`{"zones":null}` 都會報錯，地圖保留上次載入的區域。合法陣列內的錯誤項目仍逐條跳過。

```json
{
  "zones": [
    {
      "name": "區域名稱（任意語言）",
      "rects": [[11882, 6928, 11918, 6961], [11918, 6961, 11950, 7000]],
      "fill": "#3B82F6",
      "fillAlpha": 0.3,
      "border": "#3B82F6",
      "borderAlpha": 0.9,
      "haloAlpha": 0.55,
      "category": "活動區",
      "enabled": true
    }
  ]
}
```

- `rects`：`[[x1,y1,x2,y2], ...]` 世界 square 座標（左上到右下，x2>x1、y2>y1），
  一個區域可含多個矩形
- `fill`／`border`：`"#RRGGBB"` 或 `[r, g, b]`；`fillAlpha`／`borderAlpha` 0–1
  （缺省 fill 為紅、`alpha` 別名亦通）
- `haloAlpha`：選填 0–1，區塊底下墊外擴暗色底（描邊效果、比框線便宜；0.4.0+，
  需主 MOD 0.14.0+）；與 border 可並存疊用
- `category`：選填字串，玩家端「自訂區域」設定區依實際類別動態生成逐類
  勾選篩選（主 MOD 0.14.0+）；類別名含逗號或 `-`／`nil` 保留字時不進勾選 UI
  （區域照常顯示）
- `enabled`：選填布林，省略＝`true`；`false`＝保留在檔案但不顯示
- 建物尺度區域（矩形聯集最長邊 ≤100 格）自動獲得縮放 LOD：中距只畫聯集
  色塊、遠距隱藏、拉近才畫細節（0.4.0+，需主 MOD 0.14.0+；無需任何欄位）
- 檔案以 UTF-8 讀取，任何語言文字皆可；改檔後等輪詢間隔或 `/reloadzones` 立即生效

## 開關（皆在主 MOD 統一設定視窗）

| 開關 | 預設 | 說明 |
|------|------|------|
| 顯示自訂區域圖層 | 開 | Zone 圖層總開關（有外部 provider 才出現）。0.5.0 起本包不再另設「顯示伺服器區域」母開關——與總開關作用重疊 |
| 區域類別勾選（動態） | 全開 | 「自訂區域」區依 zones.json 實際 `category` 生成逐類開關＋全選／全不選；視窗開著時資料到貨自動刷新（主 MOD 0.14.0+） |
| 區域名稱不受縮放限制 | 開 | 拉遠也顯示區域名稱，方便找位置；關閉＝小型區域名稱只在拉近時顯示（主 MOD 0.14.0+） |

「自訂區域」區另含範本生成列（語言下拉＋生成按鈕，MP 需「管理模組」權限）。

## 測試

- `lua scripts/tests/test_zones_lua.lua`：雙位置讀寫與故障注入（validator 上限／分包／權限守衛／
  範本生成／備份語意／SP fallback／寫檔副檔名白名單與 legacy 遷移狀態機）
- `python scripts/tests/test_kahlua_globals.py`：Kahlua 缺失全域（next）靜態守衛
- `python scripts/tests/test_tpl_strings.py`：四語範本常數與 UI.json 逐字鎖定
- 實機驗證清單見 [TESTING.md](TESTING.md)

## 家族專案

| MOD | 說明 |
|-----|------|
| MinidoracatMiniMapFor42 | 主 MOD（小地圖／世界地圖／圖標／POI／統一設定視窗） |
| MinidoracatMiniMapModMapsFor42 | 地圖 MOD 小地圖圖像包 |
| MinidoracatMiniMapCompatFor42 | 第三方 MOD 相容包 |
| MinidoracatMiniMapZonesFor42 | 本包——伺服器自訂區域 |

### 發布到 Workshop

雙擊 `Publish_Workshop.bat`：先確認 Steam 用戶端已以作者帳號登入（未登入會喚起 Steam 並等你登入後重試），
再選擇更新 MOD 內容（含 `STEAM_CHANGELOG.md` 更新說明）／GIF 封面／簡介／全部；提交後回查 Steam，
任一不符即以非零碼結束。設定在 `scripts/workshop_publish.json`（Workshop ID、簡介語言槽來源、GIF 路徑）。

```
uv run --no-project python -B scripts/publish_workshop.py --mode all --yes       # 自動化／AI；或 content / preview / description
uv run --no-project python -B scripts/publish_workshop.py --mode all --dry-run   # 只檢查、顯示計畫
```

退出碼：`0` 成功／`2` 參數或取消／`3` 未登入、帳號不是擁有者／`4` 前置檢查失敗／`5` 提交失敗／`6` 已提交但回查不符。
網頁動態封面放 `MOD/<資料夾>/workshop/preview.gif`（不在 `Contents/`，不會下載給玩家）；遊戲內上傳器仍用 `preview.png`，
且每次會把網頁封面覆回靜態，需要動態封面時一律改用本工具發布。

## 授權

本專案採 [MIT License](LICENSE)，Copyright (c) 2026 Minidoracat，涵蓋本 repo 內自製的
Lua／Python／PowerShell 程式、翻譯 JSON、`mod.info`／`sandbox-options.txt` 等設定、文件，
以及封面圖像（`MOD/**/preview.png`、`…/42/poster.png`、`MOD/**/workshop/preview.gif`、
`scripts/poster/zones_art.png`——以 AI 影像生成工具產出底圖後由本專案後製）。

不在本授權範圍內：

- **Project Zomboid © The Indie Stone**。本 MOD 為非官方粉絲作品，不重新散布任何遊戲檔案；
  程式註解中的 `*.lua:行號`／`*.java:行號` 僅為引擎 API 出處標註（本 repo 不含 vanilla 程式碼片段）。
  `docs/screenshots/**` 為遊戲畫面擷圖，著作權屬 The Indie Stone，僅作說明用途。
- `MOD/.../42/media/lua/shared/MinidoracatZonesJson.lua`：rxi/[json.lua](https://github.com/rxi/json.lua)
  的 decode-only 裁切版，MIT License, Copyright (c) 2020 rxi（授權全文與署名保留於該檔開頭）。
