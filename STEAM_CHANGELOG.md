[h1]Minidoracat MiniMap Zones 42.23.0-0.7.1[/h1]
[i]2026-12-14[/i]

[b]English summary[/b]
[list]
[*] Now requires Build 42.23.0 or later. Update the game first, then this mod.
[*] On 42.23 the zone file moved to its own mod folder. If it is missing, the old 42.22 file is read but never moved.
[*] Server admins: back up both locations and follow the guide. External tools must use the new path.
[*] If the zone file can't be read for a moment, the map keeps the previous zones instead of going blank.
[*] If you save a single zone instead of a list, reloading the file now reports the error and keeps the previous zones on the map in singleplayer and on servers.
[*] If zone data is missing when you join a server, the game retries every 10 seconds until the list is complete, up to 12 requests in total.
[*] Update the mod on the server and on each player's computer, then restart the server and rejoin.
[*] The in-game mod list now shows a screenshot of the mod in action.
[/list]

[h3]🔄 變更[/h3]
[list]
[*] [b]對應遊戲 Build 42.23.0，本版起需要 42.23.0 以上[/b]：42.22 以前的遊戲無法啟用本版，請先升級遊戲再更新本 MOD。
[*] [b]遊戲 42.23 的自訂區域改存到獨立資料夾[/b]：伺服器管理員與單機玩家請先備份，照指南核對新舊位置，外部工具也要一起改。多人玩家不用搬檔，更新後請重新開服。
[*] 遊戲內 MOD 清單的海報換成實機畫面。
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]區域檔暫時打不開時，地圖不再突然清空[/b]：會保留上次載入的區域。新位置的空白檔遮住舊檔時，會暫停生成範本，請先核對兩份資料。
[*] [b]把單一區域誤當成整份清單時，地圖上的區域不再全消失[/b]：單機和伺服器重新讀檔時會提示清單格式錯誤，保留上一次成功載入的區域。原本格式正確的清單不用改。
[*] [b]剛進伺服器時，地圖有時看不到自訂區域[/b]：現在資料沒收齊會每 10 秒自動重試，總共最多請求 12 次，收齊就停止。伺服器和玩家都要更新，請在伺服器重啟後重新進入。
[/list]
