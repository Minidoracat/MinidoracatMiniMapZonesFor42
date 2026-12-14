[h1]Minidoracat MiniMap Zones 42.23.0-0.7.1[/h1]
[i]2026-12-14[/i]

[b]English summary[/b]
[list]
[*] This version requires Build 42.23.0 or later, so update the game first and then this mod.
[*] On 42.23 the zone file lives in its own mod folder, and the old 42.22 file is only read, never moved, while the new one is missing.
[*] Server admins should back up both locations and follow the guide, and external tools must switch to the new path.
[*] If the zone file can't be read for a moment or holds a single zone instead of a list, the map keeps the previous zones.
[*] When zone data is missing after joining a server, the game retries every 10 seconds, up to 12 requests including the first.
[*] Update the mod on the server and on every player's computer, then restart the server and rejoin.
[/list]

[h3]🔄 變更[/h3]
[list]
[*] [b]對應遊戲 Build 42.23.0，本版起需要 42.23.0 以上[/b]：區域檔改用 42.23 新增的 MOD 專用存放位置，42.22 以前的遊戲無法啟用本版。還沒升級遊戲的伺服器請先升級遊戲，再更新本 MOD。
[*] [b]遊戲 42.23 的自訂區域改存到獨立資料夾[/b]：伺服器管理員與單機玩家請先備份，照指南核對新舊位置，外部工具也要一起改。多人玩家不用搬檔，更新後請重新開服。
[*] 遊戲內 MOD 清單的海報換成實機畫面。
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]區域檔暫時打不開時，地圖不再突然清空[/b]：會保留上次載入的區域。新位置的空白檔遮住舊檔時，會暫停生成範本，請先核對兩份資料。
[*] [b]把單一區域誤當成整份清單時，地圖上的區域不再全消失[/b]：單機和伺服器重新讀檔時會提示清單格式錯誤，保留上一次成功載入的區域。原本格式正確的清單不用改。
[*] [b]剛進伺服器時，地圖有時看不到自訂區域[/b]：現在資料沒收齊會每 10 秒自動重試，含第一次最多請求 12 次，收齊就停止。伺服器和玩家都要更新，請在伺服器重啟後重新進入。
[/list]
