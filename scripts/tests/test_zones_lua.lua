-- test_zones_lua.lua — E4 regression lock for the Zones cross-file wire contract
-- (review-fixes.md B/C section). Run with a desktop Lua 5.x interpreter:
--   lua scripts/tests/test_zones_lua.lua [repoRoot]
--
-- This does NOT modify any file under 42/media/lua/ -- it only `dofile`s the
-- shared/server modules and pokes at their public surface + Events hooks.
--
-- shared/json (MinidoracatZonesShared.lua, MinidoracatZonesJson.lua) are pure
-- Lua with no PZ engine calls, so they load directly under any Lua 5.x.
-- The server module (MinidoracatMiniMapZonesServer.lua) calls PZ engine
-- globals (Events, getFileReader, isServer, sendServerCommand, ...) -- each
-- check() below stubs exactly what that check's code path touches.
--
-- NOTE on \u unicode (B5): the current fix stores BMP codepoints via
-- string.char(codepoint) directly, matching Kahlua's internal string model
-- (a sequence of UTF-16 code units, per StringLib.java:756) rather than
-- emitting UTF-8 bytes. Desktop/PUC Lua's string.char only accepts 0-255,
-- so this correctly errors here for any codepoint > 0xFF (e.g. 中 U+4E2D) --
-- that is expected under this interpreter and is NOT something this file can
-- verify further; verifying real multi-byte-codepoint handling requires the
-- actual Kahlua/JVM runtime (in-game), out of reach for a scripts/ stub test.
-- This file locks what IS interpreter-portable: surrogate validation logic,
-- and BMP codepoints <= 0xFF.
--
-- Everything below is expected GREEN today (B1-B4, B6, B7, C1-C3 landed in
-- the shared/server executor pass this file was written against). If a
-- future change regresses one of them, the failing check name identifies
-- which review-fixes.md item broke.

local repoRoot = arg[1] or "."
local sharedDir = repoRoot ..
    "/MOD/MinidoracatMiniMapZonesFor42/Contents/mods/MinidoracatMiniMapZonesFor42/42/media/lua/shared"
local serverDir = repoRoot ..
    "/MOD/MinidoracatMiniMapZonesFor42/Contents/mods/MinidoracatMiniMapZonesFor42/42/media/lua/server"

-- 42.23 起本包只走 ModStorage。預設把它轉接到各案自己 stub 的 getFileReader／getFileWriter／
-- cacheFileExists（呼叫時才取，晚綁定），舊 Lua 根為空；雙根情境由 newGenHarness 的 oldRoot 覆寫。
local function useSingleRoot()
    _G.getModStorage = function(...)
        assert(select("#", ...) == 0, "storage 必須由當前 Lua 來源決定，不可指定其他 MOD")
        return {
            reader = function(_, path) return getFileReader(path, false) end,
            writer = function(_, path) return getFileWriter(path, true, false) end,
            exists = function(_, path) return cacheFileExists(path) end,
        }
    end
    _G.getMyDocumentFolder = function() return "/cache" end
    _G.fileExists = function(path)
        local current = path:match("^/cache/mod_storage/minidoracatminimapzonesfor42/(.+)$")
        if not current then return false end
        local ok, exists = pcall(cacheFileExists, current)
        if ok and type(exists) == "boolean" then return exists end
        return nil
    end
end

local passCount, failed = 0, {}
local function check(name, fn)
    useSingleRoot()
    local ok, err = pcall(fn)
    _G.getModStorage, _G.getMyDocumentFolder, _G.fileExists = nil, nil, nil
    -- 每案自備 stub：上一案留下的磁碟替身會讓下一案測到別人的檔案。
    _G.getFileReader, _G.getFileWriter, _G.cacheFileExists = nil, nil, nil
    if MinidoracatZonesShared then MinidoracatZonesShared._migrateSessionResult = nil end
    if ok then
        passCount = passCount + 1
        print("[PASS] " .. name)
    else
        failed[#failed + 1] = name
        print("[FAIL] " .. name .. ": " .. tostring(err))
    end
end

-------------------------------------------------------------------------------
-- Section A: shared validator + wire pack/unpack + json decode (pure logic)
-------------------------------------------------------------------------------

dofile(sharedDir .. "/MinidoracatZonesJson.lua")
dofile(sharedDir .. "/MinidoracatZonesShared.lua")

local function goodZone(overrides)
    local z = { name = "Test Zone", rects = { { 0, 0, 10, 10 } } }
    for k, v in pairs(overrides or {}) do z[k] = v end
    return z
end

check("validator: 好條目通過並正規化", function()
    local result = MinidoracatZonesShared.validateZones({ goodZone() })
    assert(result.count == 1, "count 應為 1")
    assert(#result.errors == 0, "不應有錯誤")
    local z = result.zones[1]
    assert(z.id == "Test Zone", "id 未預設用 name")
    assert(z.fillAlpha == 0.25, "fillAlpha 預設值錯")
    assert(z.borderAlpha == 0.9, "borderAlpha 預設值錯")
    assert(z.haloAlpha == nil, "haloAlpha 預設應為 nil（不畫底襯，既有伺服器外觀不變）")
    assert(z.rects[1].x1 == 0 and z.rects[1].x2 == 10, "rects 正規化錯誤")
end)

check("validator: 手寫頂層 lodRect 被丟棄（計算欄位，不進 meta 不佔 wire）", function()
    -- 使用者手寫大於門檻的假 lodRect：不得採用、不得落 meta——attachLodRect 重算為準
    local z = MinidoracatZonesShared.validateZones({
        goodZone({ rects = { { 0, 0, 200, 200 } }, lodRect = { x1 = 0, y1 = 0, x2 = 5, y2 = 5 } }) }).zones[1]
    assert(z.lodRect == nil, "大區域的手寫 lodRect 應被丟棄（重算不附）")
    assert(z.meta == nil or z.meta.lodRect == nil, "手寫 lodRect 不得落 meta 佔 wire bytes")
    local small = MinidoracatZonesShared.validateZones({
        goodZone({ rects = { { 0, 0, 40, 30 } }, lodRect = { x1 = 9, y1 = 9, x2 = 9, y2 = 9 } }) }).zones[1]
    assert(small.lodRect and small.lodRect.x2 == 40, "小區域以重算值為準、非手寫值")
end)

check("validator: 建物尺度附 lodRect（ZN-3）——聯集/門檻/大區域不附", function()
    -- 單矩形 40x30：附，且等於自身
    local small = MinidoracatZonesShared.validateZones({
        goodZone({ rects = { { 100, 100, 140, 130 } } }) }).zones[1]
    assert(small.lodRect and small.lodRect.x1 == 100 and small.lodRect.y1 == 100
        and small.lodRect.x2 == 140 and small.lodRect.y2 == 130,
        "40x30 區域應附 lodRect＝自身 AABB")
    -- 多矩形 L 形：附聯集框
    local lshape = MinidoracatZonesShared.validateZones({
        goodZone({ rects = { { 0, 0, 50, 20 }, { 0, 20, 30, 60 } } }) }).zones[1]
    assert(lshape.lodRect and lshape.lodRect.x1 == 0 and lshape.lodRect.y1 == 0
        and lshape.lodRect.x2 == 50 and lshape.lodRect.y2 == 60,
        "L 形應附聯集 AABB (0,0)-(50,60)")
    -- 邊界：最長邊恰 100 附、101 不附（門檻是 <=）
    local at = MinidoracatZonesShared.validateZones({
        goodZone({ rects = { { 0, 0, 100, 10 } } }) }).zones[1]
    assert(at.lodRect, "最長邊恰 100 應附（<= 語意）")
    local over = MinidoracatZonesShared.validateZones({
        goodZone({ rects = { { 0, 0, 101, 10 } } }) }).zones[1]
    assert(over.lodRect == nil, "最長邊 101 不得附——大範圍區域須維持全縮放可見")
end)

check("wire: lodRect 不進 wire、unpackZone 端重算（ZN-3）", function()
    local z = MinidoracatZonesShared.validateZones({
        goodZone({ rects = { { 5, 5, 45, 35 } } }) }).zones[1]
    assert(z.lodRect, "前置：驗證端已附")
    local wire = MinidoracatZonesShared.packZone(z)
    for k in pairs(wire) do
        assert(k ~= "lodRect" and k ~= "lr", "lodRect 不得佔廣播 bytes（發現欄位 " .. tostring(k) .. "）")
    end
    local rt = MinidoracatZonesShared.unpackZone(wire)
    assert(rt.lodRect and rt.lodRect.x1 == 5 and rt.lodRect.x2 == 45,
        "unpackZone 應重算 lodRect（MP 路徑）")
    -- 大區域經 wire 後同樣不附
    local big = MinidoracatZonesShared.validateZones({
        goodZone({ rects = { { 0, 0, 200, 200 } } }) }).zones[1]
    local brt = MinidoracatZonesShared.unpackZone(MinidoracatZonesShared.packZone(big))
    assert(big.lodRect == nil and brt.lodRect == nil, "大區域兩路都不得附")
end)

check("validator: haloAlpha 正常值透傳、範圍 clamp、型別錯拒絕", function()
    local ok = MinidoracatZonesShared.validateZones({ goodZone({ haloAlpha = 0.5 }) })
    assert(ok.zones[1].haloAlpha == 0.5, "haloAlpha 0.5 應透傳")
    local clamped = MinidoracatZonesShared.validateZones({ goodZone({ haloAlpha = 7 }) })
    assert(clamped.zones[1].haloAlpha == 1, "haloAlpha 超界應 clamp 到 1（與 fillAlpha 同嚴格度）")
    local bad = MinidoracatZonesShared.validateZones({ goodZone({ haloAlpha = "x" }) })
    assert(bad.count == 0 and #bad.errors == 1, "haloAlpha 型別錯應整筆拒絕")
end)

check("validator: 壞條目（缺 rects）記錯不崩潰", function()
    local result = MinidoracatZonesShared.validateZones({ { name = "NoRects" } })
    assert(result.count == 0, "壞條目不應計入 count")
    assert(#result.errors == 1, "應有一筆 error")
end)

check("validator: meta 超過 byte 上限整組捨棄，zone 本身仍合法", function()
    local raw = goodZone({ blob = string.rep("x", 3000) })  -- > maxMetaBytes(2048)
    local result = MinidoracatZonesShared.validateZones({ raw })
    assert(result.count == 1, "zone 本身仍應合法")
    assert(result.zones[1].meta == nil, "超限 meta 應被捨棄")
    local warned = false
    for _, e in ipairs(result.errors) do
        if e:find("meta", 1, true) then warned = true end
    end
    assert(warned, "應記一筆 meta 超限警告")
end)

check("validator: 合法未知欄位透傳進 meta 保留", function()
    local raw = goodZone({ expiresAt = 12345 })
    local result = MinidoracatZonesShared.validateZones({ raw })
    local z = result.zones[1]
    assert(z.meta and z.meta.expiresAt == 12345, "未知欄位應透傳進 meta")
end)

check("validator(B6): raw.meta table 直接落 zone.meta，不被包成 zone.meta.meta", function()
    local raw = goodZone({ meta = { expiresAt = 42 } })
    local result = MinidoracatZonesShared.validateZones({ raw })
    local z = result.zones[1]
    assert(z.meta and z.meta.expiresAt == 42 and z.meta.meta == nil,
        "meta 欄位應被當已知欄位處理，不應巢狀出 zone.meta.meta")
end)

check("validator(B2): JSON null 洞後的合法資料仍被驗證（decoder 填 sentinel，#arr 可信）", function()
    local decoded = MinidoracatZonesJson.decode(
        '[null, {"name":"After Hole","rects":[[0,0,10,10]]}]')
    assert(#decoded == 2, "decode 應以 sentinel 保住陣列長度，得到 #=" .. #decoded)
    local result = MinidoracatZonesShared.validateZones(decoded)
    local foundAfterHole = false
    for _, z in ipairs(result.zones) do
        if z.name == "After Hole" then foundAfterHole = true end
    end
    assert(result.count == 1 and foundAfterHole,
        "null 洞後的合法 zone 應被驗證到，得到 count=" .. result.count)
end)

check("validator(B3): 非有限座標（NaN/inf）應被拒絕", function()
    local infZone = goodZone({ rects = { { 0, 0, math.huge, 10 } } })
    assert(MinidoracatZonesShared.validateZones({ infZone }).count == 0,
        "inf 座標應被拒絕")
    local nan = 0 / 0
    local nanZone = goodZone({ rects = { { 0, 0, nan, 10 } } })
    assert(MinidoracatZonesShared.validateZones({ nanZone }).count == 0,
        "NaN 座標應被拒絕")
end)

check("validator(B4): 超長 id/category 應被拒絕（避免 wire 字串破表）", function()
    local longId = string.rep("a", 40000)
    local result = MinidoracatZonesShared.validateZones({ goodZone({ id = longId }) })
    assert(result.count == 0, "超長 id 應被拒絕")
    local result2 = MinidoracatZonesShared.validateZones({ goodZone({ category = longId }) })
    assert(result2.count == 0, "超長 category 應被拒絕")
end)

check("validator: 無 fillAlpha 但有 alpha（number）別名→採為 fillAlpha，且不透傳進 meta", function()
    local raw = goodZone({ alpha = 0.4 })
    local result = MinidoracatZonesShared.validateZones({ raw })
    assert(result.count == 1, "alias 條目仍應合法")
    local z = result.zones[1]
    assert(z.fillAlpha == 0.4, "fillAlpha 應取 alpha 別名值，得到 " .. tostring(z.fillAlpha))
    assert(z.meta == nil or z.meta.alpha == nil, "alpha 別名一旦採用不應透傳進 meta")
end)

check("validator(enabled): enabled=false 的 zone 跳過不計數＋disabledCount 記 1", function()
    local result = MinidoracatZonesShared.validateZones({
        goodZone({ name = "Shown" }),
        goodZone({ name = "Hidden", enabled = false }),
    })
    assert(result.count == 1, "disabled zone 不應計入 count，得到 " .. result.count)
    assert(result.disabledCount == 1, "disabledCount 應為 1，得到 " .. tostring(result.disabledCount))
    assert(#result.errors == 0, "disabled 非錯誤，不應記 error，得到 " .. #result.errors .. " 筆")
    assert(result.zones[1].name == "Shown", "只應留下顯示中的 zone")
end)

check("validator(enabled): 省略＝視為 true 照常顯示；enabled=true 顯示且不透傳進 meta", function()
    local omitted = MinidoracatZonesShared.validateZones({ goodZone() })
    assert(omitted.count == 1 and omitted.disabledCount == 0,
        "省略 enabled 應照常顯示、disabledCount=0")
    local explicit = MinidoracatZonesShared.validateZones({ goodZone({ enabled = true }) })
    assert(explicit.count == 1, "enabled=true 應照常顯示")
    local z = explicit.zones[1]
    assert(z.meta == nil or z.meta.enabled == nil, "enabled 為已知欄位，不應透傳進 meta")
end)

check("validator(enabled): enabled 非 boolean（字串 yes）→ 記 error 並跳過", function()
    local result = MinidoracatZonesShared.validateZones({ goodZone({ enabled = "yes" }) })
    assert(result.count == 0, "非 boolean enabled 應跳過，不計入 count")
    assert(result.disabledCount == 0, "非 boolean 非 disabled，disabledCount 應為 0")
    assert(#result.errors == 1, "應記一筆 error，得到 " .. #result.errors .. " 筆")
    assert(result.errors[1]:find("enabled must be a boolean", 1, true),
        "error 訊息應含 'enabled must be a boolean'，得到 " .. result.errors[1])
end)

check("validator(maxZones): 恰到上限全收、多一筆截斷；disabled 不佔上限", function()
    local max = MinidoracatZonesShared.LIMITS.maxZones
    local function truncated(result)
        for _, e in ipairs(result.errors) do
            if e:find("truncated", 1, true) then return true end
        end
        return false
    end
    -- max+2 筆、其中 2 筆 disabled → 顯示中恰 max 筆：全收、不截斷
    local raw = {}
    for i = 1, max + 2 do raw[i] = goodZone({ name = "Z" .. i }) end
    raw[100].enabled = false
    raw[300].enabled = false
    local atLimit = MinidoracatZonesShared.validateZones(raw)
    assert(atLimit.count == max, "顯示中恰 " .. max .. " 筆應全收，得到 " .. atLimit.count)
    assert(atLimit.disabledCount == 2, "disabledCount 應為 2，得到 " .. tostring(atLimit.disabledCount))
    assert(not truncated(atLimit), "恰到上限不應截斷")
    assert(atLimit.zones[max].name == "Z" .. (max + 2), "最後一筆應是輸入的最後一筆（disabled 不佔位）")
    -- 再多一筆顯示中的 → 只收前 max 筆並記截斷
    raw[max + 3] = goodZone({ name = "Z" .. (max + 3) })
    local over = MinidoracatZonesShared.validateZones(raw)
    assert(over.count == max, "超過上限應只收 " .. max .. " 筆，得到 " .. over.count)
    assert(truncated(over), "超過上限應記 truncated")
    assert(over.zones[max].name == "Z" .. (max + 2), "截斷應丟掉最後一筆、保留前面的")
end)

check("validator(fix1): zones 欄位非陣列 → fatal＋errors≥1＋count 0（呼叫端保留舊快取）", function()
    local result = MinidoracatZonesShared.validateZones({ zones = "oops" })
    assert(result.fatal == true, "zones 非陣列應回 fatal，得到 " .. tostring(result.fatal))
    assert(#result.errors >= 1, "fatal 應至少一筆 error，得到 " .. #result.errors)
    assert(result.count == 0, "fatal 應 count=0，得到 " .. tostring(result.count))
    -- 頂層非 table 也應 fatal（同保留舊快取語意）
    assert(MinidoracatZonesShared.validateZones("not a table").fatal == true,
        "頂層非 table 應 fatal")
    -- 正常 { zones = {...} } 不應誤判 fatal
    local good = MinidoracatZonesShared.validateZones({ zones = { goodZone() } })
    assert(good.fatal == nil and good.count == 1, "正常 zones 陣列不應 fatal")
end)

check("validator(fix5): 300 個空 table 的 meta 現被估算超限而捨棄（補洞前 total=0 全放行）", function()
    local blobs = {}
    for i = 1, 300 do blobs[i] = {} end  -- 300 個空 table 的陣列
    local result = MinidoracatZonesShared.validateZones({ goodZone({ meta = blobs }) })
    assert(result.count == 1, "zone 本身仍應合法，得到 " .. result.count)
    assert(result.zones[1].meta == nil, "空 table 陣列 meta 補洞後應超限被捨棄")
    local warned = false
    for _, e in ipairs(result.errors) do
        if e:find("meta", 1, true) then warned = true end
    end
    assert(warned, "應記一筆 meta 超限警告")
end)

check("utf8ByteLen(fix6): ASCII 每字元 1 byte", function()
    assert(MinidoracatZonesShared.utf8ByteLen("hello") == 5, "ASCII 應每字元 1 byte")
    assert(MinidoracatZonesShared.utf8ByteLen("") == 0, "空字串應為 0")
end)

check("utf8ByteLen(fix6): code unit 0x80..0x7FF → 2 bytes（如 é=U+00E9）", function()
    -- 桌面 Lua string.char(0xE9) 為單一 byte 233＝模擬 Kahlua 的單一 UTF-16 code unit 0x00E9，
    -- 落 <0x800 分支 → 2 bytes（等同真機 é 的 UTF-8 長度）。
    assert(MinidoracatZonesShared.utf8ByteLen(string.char(0xE9)) == 2, "0xE9 應為 2 bytes")
    assert(MinidoracatZonesShared.utf8ByteLen(string.char(0x80)) == 2, "0x80 邊界應為 2 bytes")
    assert(MinidoracatZonesShared.utf8ByteLen(string.char(0x7F)) == 1, "0x7F 邊界應為 1 byte")
    assert(MinidoracatZonesShared.utf8ByteLen("A" .. string.char(0xE9)) == 3, "'A'(1)+0xE9(2) 應為 3")
end)

check("utf8ByteLen(fix6)[ENV-LIMITED]: >0xFF code unit（CJK 3-byte／surrogate 4-byte）需實機驗證", function()
    -- 桌面/PUC Lua 的 string 為 UTF-8 byte 序列、string.char 僅收 0-255，無法產生單一 >0xFF 的
    -- code unit（每 byte 必 <0x800），故 >=0x800（CJK 3-byte）與 surrogate（lead 4／trail 0）分支
    -- 在此環境不可達，只能由實機 Kahlua（UTF-16 code unit）驗證。此處僅鎖桌面等價事實：
    -- 任一 0x80..0xFF byte 串長度 == 2×byte 數。
    local s = string.char(0xC3, 0xA9)  -- 桌面 Lua 下 'é' 的 UTF-8 兩 byte，各 <0x800 → 各 2
    assert(MinidoracatZonesShared.utf8ByteLen(s) == 4,
        "桌面 Lua 下兩個 0x80+ byte 各算 2（ENV-LIMITED：真機此為單一 CJK code unit=3）")
end)

check("wire: packZone/unpackZone round-trip", function()
    local raw = goodZone({
        category = "test", meta = { expiresAt = 99 }, fill = "#3aa0ff",
        border = { 255, 0, 0 }, fillAlpha = 0.4, borderAlpha = 0.8,
    })
    local zone = MinidoracatZonesShared.validateZones({ raw }).zones[1]
    local roundtrip = MinidoracatZonesShared.unpackZone(MinidoracatZonesShared.packZone(zone))
    assert(roundtrip.id == zone.id, "id 未保留")
    assert(roundtrip.name == zone.name, "name 未保留")
    assert(#roundtrip.rects == #zone.rects
        and roundtrip.rects[1].x1 == zone.rects[1].x1
        and roundtrip.rects[1].x2 == zone.rects[1].x2, "rects 未保留")
    assert(math.abs(roundtrip.fill.r - zone.fill.r) < 1e-9, "fill 未保留")
    assert(roundtrip.fillAlpha == zone.fillAlpha, "fillAlpha 未保留")
    assert(math.abs(roundtrip.border.r - zone.border.r) < 1e-9, "border 未保留")
    assert(roundtrip.borderAlpha == zone.borderAlpha, "borderAlpha 未保留")
    assert(roundtrip.haloAlpha == nil, "未設 haloAlpha 的 zone roundtrip 後應仍為 nil")
    assert(roundtrip.category == zone.category, "category 未保留")
    assert(roundtrip.meta and roundtrip.meta.expiresAt == 99, "meta 未保留")
    -- haloAlpha wire 欄位（ha）：SP 直出與 MP 廣播兩路都要通
    local hz = MinidoracatZonesShared.validateZones({ goodZone({ haloAlpha = 0.5 }) }).zones[1]
    local hrt = MinidoracatZonesShared.unpackZone(MinidoracatZonesShared.packZone(hz))
    assert(hrt.haloAlpha == 0.5, "haloAlpha 未經 wire 保留")
end)

check("wire: wireBytes 估算單一 zone 落在 maxZoneWireBytes 之內（B1 驗證器閘）", function()
    local zone = MinidoracatZonesShared.validateZones({ goodZone() }).zones[1]
    local wb = MinidoracatZonesShared.wireBytes(MinidoracatZonesShared.packZone(zone))
    assert(type(wb) == "number" and wb > 0, "wireBytes 應回傳正數")
    assert(wb <= MinidoracatZonesShared.LIMITS.maxZoneWireBytes, "一般 zone 應遠低於單 zone 上限")
end)

check("validator(B1): 單 zone wire 序列化超過 maxZoneWireBytes 應被拒絕", function()
    -- meta 上限(2048 bytes)本身低於 maxZoneWireBytes(60000)，故用多個 rects 撐大 wire size
    local rects = {}
    for i = 1, 64 do rects[i] = { i, i, i + 1, i + 1 } end  -- maxRectsPerZone=64
    local raw = goodZone({ rects = rects, meta = (function()
        local m = {}
        for i = 1, 40 do m["k" .. i] = string.rep("x", 40) end  -- 遠低於 maxMetaBytes 但推高 wire bytes
        return m
    end)() })
    local result = MinidoracatZonesShared.validateZones({ raw })
    -- 這裡不斷言一定被拒絕（64 rects 不必然超過 60000 bytes）；只驗證：若 wire 超限，count 必為 0，
    -- 且 wireBytes 計算與 validateZones 的拒絕判斷一致（同一套 estimator，見 shared 檔內註解）
    if result.count == 1 then
        local wb = MinidoracatZonesShared.wireBytes(MinidoracatZonesShared.packZone(result.zones[1]))
        assert(wb <= MinidoracatZonesShared.LIMITS.maxZoneWireBytes, "通過驗證的 zone 其 wire bytes 應在上限內")
    else
        assert(result.count == 0 and result.errors[1]:find("wire", 1, true),
            "超限應以 wire 相關 error 拒絕")
    end
end)

check("json(B7): JSON 巢狀深度超過上限應報錯而非炸 stack", function()
    local deep = string.rep("[", 200) .. "1" .. string.rep("]", 200)
    local ok = pcall(MinidoracatZonesJson.decode, deep)
    assert(not ok, "超過深度上限應該 decode_error，而非成功或 stack overflow")
end)

check("json(B5): lone/不合法 surrogate 應被拒絕（不落地壞資料）", function()
    assert(not pcall(MinidoracatZonesJson.decode, '"\\ud800"'), "lone high surrogate 應被拒絕")
    assert(not pcall(MinidoracatZonesJson.decode, '"\\ud800\\ud800"'),
        "high+high（非合法 low surrogate）應被拒絕")
end)

check("json(B5): BMP codepoint <= 0xFF 走 string.char(codepoint) 直存路徑", function()
    -- é = 'é' (U+00E9)，落在桌面 Lua string.char 的 0-255 合法範圍內，
    -- 可在此環境驗證「BMP 直接存 codepoint」這條路徑本身沒有算錯（不驗證真正
    -- Kahlua UTF-16 code unit 語意，那需要 in-game 驗證，見檔頭 NOTE）。
    local decoded = MinidoracatZonesJson.decode('"\\u00e9"')
    assert(#decoded == 1 and decoded:byte(1) == 0xE9,
        "應直接存 codepoint 0xE9 為單一 char，得到 bytes=" .. #decoded)
end)

check("json(B5)[ENV-LIMITED]: 中文等 >0xFF codepoint 在桌面 Lua 下預期 range-error", function()
    -- 目前實作對 BMP 一律 string.char(codepoint)（模擬 Kahlua UTF-16 code unit 儲存）。
    -- 桌面/PUC Lua 的 string.char 只收 0-255，所以 codepoint=0x4E2D（中）在這裡必然
    -- range-error——這是本測試環境的限制，不是本測試要鎖的行為；真正驗證需要
    -- 實機/Kahlua。這裡只確認它是「乾淨地報錯」而非靜默產生亂碼位元組。
    local ok, err = pcall(MinidoracatZonesJson.decode, '"\\u4e2d"')
    assert(not ok and tostring(err):find("char", 1, true),
        "預期 string.char range-error（桌面 Lua 限制，見檔頭 NOTE），實際: " .. tostring(err))
end)

-------------------------------------------------------------------------------
-- 共用 path-aware IO stub 建構器（Section A2/A3 共用）。
-- getFileWriter stub **模擬引擎副檔名白名單**（0.3.0＝42.20.1+ 的 {ini,cfg,txt,log,json}）——
-- 不合白名單回 nil（同引擎靜默行為）。0.1.0 的 stub 無條件回 writer，正是「測試全綠、
-- 42.20.0 實機寫檔全滅」測不到的根因；此後任何寫檔路徑回歸到非白名單副檔名都會在離線階段炸。
--
-- files：path→內容表（getFileReader 依 path 回讀；writer close 後落地回 files，供讀回驗證）。
-- 預設 seed marker（migration no-op）；遷移專屬測試傳 opts.noMarker=true＋opts.legacy 自行布置。
-- readerContent＝正典 zones.json 初始內容（nil=不存在）。opts.legacy＝legacy zones.txt 內容；
-- opts.markerV1=true 額外 seed 0.2.0 的 V1 marker。bakFails=true → 對 *.bak.json 的 getFileWriter
-- 回 nil（模擬 IO 層備份失敗）。bakCorrupt=true → .bak.json 落地內容與寫入不符（模擬 PZ
-- PrintWriter 吞 IO），使 fix3b 讀回驗證失敗。writes 只記「成功取得 writer」的寫入（path/parts）。
-------------------------------------------------------------------------------
local P_CANON = "MinidoracatMiniMapZones/zones.json"      -- 0.3.0 正典
local P_LEGACY = "MinidoracatMiniMapZones/zones.txt"      -- 0.2.0 legacy（只讀）
local P_MARKER = "MinidoracatMiniMapZones/migratedToJsonV2.txt"
local P_MARKER_V1 = "MinidoracatMiniMapZones/legacyMigratedV1.txt"  -- 0.2.0 寫的，本版刻意不讀
local P_PREBAK = "MinidoracatMiniMapZones/zones.premigrate.bak.json"

-- 舊引擎（42.20.1～42.22）getFileWriter 白名單的模擬：取最後一個點之後、大小寫敏感，
-- stub 不得 string.lower。42.23 的 ModStorage 改成黑名單，這裡留作本包命名規約的回歸鎖
-- （只寫小寫 .json/.txt、備份用 .bak.json），不代表 42.23 引擎行為。
local WRITE_WHITELIST = { ini = true, cfg = true, txt = true, log = true, json = true }
local function extAllowed(path)
    local ext = tostring(path):match("%.(%a+)$")
    return ext ~= nil and WRITE_WHITELIST[ext] == true
end

local function newGenHarness(readerContent, bakFails, bakCorrupt, opts)
    opts = opts or {}
    MinidoracatZonesShared._migrateSessionResult = nil  -- 重置遷移 session 快取（每 check 獨立）
    local state = { writes = {}, files = {}, reads = {}, opts = opts }
    local function visible(path)
        if state.files[path] ~= nil then return state.files[path] end
        if opts.oldRoot then return opts.oldRoot[path] end
    end
    if not opts.noMarker then state.files[P_MARKER] = "handled" end
    if opts.markerV1 then state.files[P_MARKER_V1] = "handled" end
    if opts.legacy ~= nil then state.files[P_LEGACY] = opts.legacy end
    if readerContent ~= nil then state.files[P_CANON] = readerContent end
    _G.getFileSeparator = function() return "/" end
    _G.cacheFileExists = function(path)
        if state.opts.cacheExistsThrows then error("cacheFileExists boom") end
        if state.opts.legacyUnreadable and path == P_LEGACY then return true end
        return visible(path) ~= nil
    end
    _G.getFileReader = function(path, _)
        state.reads[path] = (state.reads[path] or 0) + 1
        if state.opts.legacyUnreadable and path == P_LEGACY then return nil end  -- 存在但開檔失敗
        if state.opts.markerUnreadable and path == P_MARKER then return nil end  -- marker 存在但開檔失敗
        if state.opts.canonUnreadable and path == P_CANON then return nil end    -- 正典存在但開檔失敗
        if state.opts.canonAppearsUnreadable and path == P_CANON then
            -- 首次 probe：確定不存在（files 無此鍵）。之後外部建立了檔案，但 reader 暫時
            -- 打不開 → 同樣回 nil。用來驗證「兩次 nil 不等於狀態沒變」。
            state.canonProbes = (state.canonProbes or 0) + 1
            if state.canonProbes >= 2 then
                state.files[P_CANON] = state.opts.canonAppearsUnreadable
                return nil
            end
            return nil
        end
        if state.opts.verifyThrows and path == P_CANON and state.files[path] ~= nil then
            return { readLine = function() error("io boom") end, close = function() end }
        end
        local content = visible(path)
        if content == nil then return nil end  -- 檔不存在
        local pos = 1
        return {
            readLine = function()
                if pos > #content then return nil end
                local nl = content:find("\n", pos, true)
                local line
                if nl then line = content:sub(pos, nl - 1); pos = nl + 1
                else line = content:sub(pos); pos = #content + 1 end
                return line
            end,
            close = function()
                -- TOCTOU 模擬：讀完正典檔後，外部工具寫入新內容（只發生一次）。
                -- 遷移在「讀 existing」與「臨寫前重讀」之間若不比對，就會把它 truncate 掉。
                if state.opts.mutateCanonAfterRead and path == P_CANON then
                    -- mutateAfterNthRead：預設 1（讀完第一次就注入）。生成按鈕流程在寫入前
                    -- 會多讀一次（備份來源），故該測試指定較後的次數。
                    state.canonReads = (state.canonReads or 0) + 1
                    if state.canonReads >= (state.opts.mutateAfterNthRead or 1) then
                        state.files[P_CANON] = state.opts.mutateCanonAfterRead
                        state.opts.mutateCanonAfterRead = nil
                    end
                end
            end,
        }
    end
    _G.getFileWriter = function(path, createIfNull, append)
        assert(createIfNull == true and append == false, "getFileWriter 參數應為 (path,true,false)")
        if not extAllowed(path) then return nil end  -- 副檔名白名單模擬（核心回歸鎖）
        if bakFails and path:find("%.bak%.json$") then return nil end  -- 模擬備份 getFileWriter 失敗
        if state.opts.preBakFails and path == P_PREBAK then return nil end  -- 模擬遷移前備份失敗
        if state.opts.truncateFails and #tostring(path) > 0 and state.opts.truncateTarget == path
            and state.opts.truncateArmed then
            -- 只讓「清空」那一次取不到 writer（清不乾淨），非空寫入照常
            state.opts.truncateArmed = false
            return nil
        end
        if state.opts.canonWriterFailsOnce and path == P_CANON then
            -- 暫時性 getFileWriter 失敗（FileOutputStream IOException）：只失敗第一次，
            -- 之後可成功——用來驗證「沒開成就別去 truncate」（否則 truncate 會成功並清掉原檔）
            state.opts.canonWriterFailsOnce = false
            return nil
        end
        if state.opts.markerFails and path == P_MARKER then return nil end  -- 模擬 marker 寫入失敗
        state.files[path] = "" -- 開 writer 時就截斷，不等 close
        local rec = { path = path, parts = {} }
        state.writes[#state.writes + 1] = rec
        return {
            write = function(_, s) rec.parts[#rec.parts + 1] = s end,
            close = function()
                -- 落地到可讀檔案表（供讀回驗證）；bakCorrupt/canonCorrupt 落地不同內容模擬 PrintWriter 吞 IO
                if state.opts.preBakPartial and path == P_PREBAK and #table.concat(rec.parts, "") > 0 then
                    state.files[path] = rec.parts[1]:sub(1, 8)
                elseif bakCorrupt and path:find("%.bak%.json$") then
                    state.files[path] = "CORRUPTED-BAK-DIFFERENT-FROM-EXPECTED"
                elseif state.opts.canonCorrupt and path == P_CANON and #table.concat(rec.parts, "") > 0 then
                    state.files[path] = rec.parts[1]:sub(1, 8)
                    if state.opts.dropOldCanonOnClose then state.opts.oldRoot[P_CANON] = nil end
                elseif state.opts.replaceOnClose and path == P_CANON and #rec.parts[1] > 0 then
                    state.files[path] = state.opts.replaceOnClose
                else
                    state.files[path] = table.concat(rec.parts, "")
                end
            end,
        }
    end
    if opts.oldRoot then
        local read, write, exists = getFileReader, getFileWriter, cacheFileExists
        local storage = {
            reader = function(_, path) return read(path, false) end,
            writer = function(_, path) return write(path, true, false) end,
            exists = function(_, path) return exists(path) end,
            delete = function(_, path)
                assert(path == P_CANON and state.files[path] ~= nil)
                if opts.deleteFails then return false end
                state.files[path] = nil
                return true
            end,
        }
        _G.getModStorage = function(...)
            assert(select("#", ...) == 0, "storage 必須由當前 Lua 來源決定，不可指定其他 MOD")
            return storage
        end
        _G.getMyDocumentFolder = function() return "/cache" end
        _G.fileExists = function(path)
            if opts.unknownRoot then return nil end
            local current = path:match("^/cache/mod_storage/minidoracatminimapzonesfor42/(.+)$")
            local rel = current or assert(path:match("^/cache/Lua/(.+)$"), path)
            -- unknownPaths[rel]＝n：第 n 次 locations(rel) 起探測無回傳（n＝1 一開始就未知）；
            -- 每次 locations 會各探新、舊根一次，以新根的完整路徑計次。
            local n = opts.unknownPaths and opts.unknownPaths[rel]
            if n then
                state.probes = state.probes or {}
                if current then state.probes[rel] = (state.probes[rel] or 0) + 1 end
                if (state.probes[rel] or 0) >= n then return nil end
            end
            if current then return state.files[current] ~= nil end
            return opts.oldRoot[rel] ~= nil
        end
        -- 退回舊 API 或誤用其他 MOD 的根不能讓測試假綠。
        _G.getFileReader, _G.getFileWriter, _G.cacheFileExists = nil, nil, nil
    end
    return state
end

-- 只取寫到指定 path 的寫入紀錄（marker 等其他寫入不干擾斷言）
local function writesTo(state, path)
    local out = {}
    for _, w in ipairs(state.writes) do
        if w.path == path then out[#out + 1] = w end
    end
    return out
end

-------------------------------------------------------------------------------
-- Section A2: ensureZonesTemplate first-run bootstrap (getFileReader/Writer stub)
-- Stubs the engine globals the function touches; each check sets them fresh.
--
-- 範本改「依遊戲語系用 getText 生成可讀文字」後合法含 UTF-8 多位元組（中文/日文），故舊的
-- 「逐 byte 全 ASCII」硬斷言已移除，改鎖「安全性 + 可解析」：無 BOM、無原始控制字元（<0x20 除
-- 結構 LF；字串內控制字元應被 tplJsonEscape 跳脫）、合法 UTF-8 序列、可被 MinidoracatZonesJson.decode
-- 解析。中文改以「字面 UTF-8」出檔（非 \u escape），桌面 Lua 亦可直接 decode（不再撞 string.char>255）。
-------------------------------------------------------------------------------

-- 範本輸出安全性斷言：無 BOM、無原始控制字元、合法 UTF-8 well-formed。
local function assertTemplateSafe(raw)
    assert(raw:sub(1, 3) ~= "\239\187\191", "範本不應含 UTF-8 BOM")
    for i = 1, #raw do
        local b = string.byte(raw, i)
        assert(b >= 0x20 or b == 0x0a,
            string.format("範本第 %d byte=0x%02X 為原始控制字元（JSON 禁；字串內控制字元應跳脫）", i, b))
    end
    local i, n = 1, #raw
    while i <= n do
        local c = string.byte(raw, i)
        local len
        if c < 0x80 then len = 1
        elseif c >= 0xc2 and c <= 0xdf then len = 2
        elseif c >= 0xe0 and c <= 0xef then len = 3
        elseif c >= 0xf0 and c <= 0xf4 then len = 4
        else error(string.format("範本第 %d byte=0x%02X 非合法 UTF-8 lead byte", i, c)) end
        for j = 1, len - 1 do
            local cc = string.byte(raw, i + j)
            assert(cc and cc >= 0x80 and cc <= 0xbf,
                string.format("範本第 %d byte 非法 UTF-8 continuation", i + j))
        end
        i = i + len
    end
end

check("template(a): 檔缺→getTextOrNull 未載入時退 ASCII fallback，安全性＋數值契約鎖定", function()
    _G.getTextOrNull = nil  -- 無翻譯環境（server 翻譯未載入極端情況）→ tplText 退 ASCII 英文
    local state = newGenHarness(nil)  -- zones.json 不存在（marker 已 seed → 遷移 no-op）
    local ret = MinidoracatZonesShared.ensureZonesTemplate()
    assert(ret == true, "寫入成功應回 true")
    local w = writesTo(state, P_CANON)
    assert(#w == 1, "zones.json 應恰寫入一次，得到 " .. #w)
    local raw = table.concat(w[1].parts, "")

    -- (1) 安全性：無 BOM、無原始控制字元、合法 UTF-8（ASCII fallback 全 ASCII，必然通過）
    assertTemplateSafe(raw)

    -- (2) 可被自家 parser 解析並驗出數值契約（座標/顏色/fillAlpha 結構不變）
    local decoded = MinidoracatZonesJson.decode(raw)
    assert(decoded._doc ~= nil, "範本頂層應含 _doc 說明欄位")
    local result = MinidoracatZonesShared.validateZones(decoded)
    assert(result.count == 4, "範本應驗出 4 個示範區域（_doc 被忽略），得到 " .. result.count)

    local byFrag = function(frag)
        for _, z in ipairs(result.zones) do
            if tostring(z.name):find(frag, 1, true) then return z end
        end
    end
    local wp = byFrag("West Point")
    assert(wp, "應含 West Point 示範區域")
    assert(wp.rects[1].x1 == 11882 and wp.rects[1].y1 == 6928
        and wp.rects[1].x2 == 11918 and wp.rects[1].y2 == 6961, "West Point rects 應為範本值")
    -- fill "#3B82F6" 正規化：r=0x3B/255, g=0x82/255, b=0xF6/255
    assert(math.abs(wp.fill.r - 59 / 255) < 1e-9
        and math.abs(wp.fill.g - 130 / 255) < 1e-9
        and math.abs(wp.fill.b - 246 / 255) < 1e-9, "West Point fill 應為 #3B82F6")
    -- 範本用正式欄位名 fillAlpha（非 alpha 別名），驗其實際生效，非 fallback 到預設 0.25
    assert(wp.fillAlpha == 0.3, "West Point fillAlpha 應為範本值 0.3，得到 " .. tostring(wp.fillAlpha))
    -- West Point 示範「便宜描邊」組合（ZN-1）：無框線＋halo 底襯
    assert(wp.borderAlpha == 0, "West Point 應示範 borderAlpha 0（得 " .. tostring(wp.borderAlpha) .. "）")
    assert(wp.haloAlpha == 0.5, "West Point 應示範 haloAlpha 0.5（得 " .. tostring(wp.haloAlpha) .. "）")
    -- 類別演示：城鎮×3＋野外×1（桌面測試無 getTextOrNull → ASCII fallback 值），
    -- 統一視窗據此長出兩個勾選；類別值須可編碼（無逗號/非 sentinel）
    assert(wp.category == "Demo: Town", "West Point 應帶城鎮類別（得 " .. tostring(wp.category) .. "）")
    assert(wp.lodRect, "West Point（36x33）為建物尺度，應附 lodRect 進 LOD（ZN-3）")
    local rw = byFrag("Rosewood")
    assert(rw and rw.fillAlpha == 0.3, "應含 Rosewood 示範區域且 fillAlpha 0.3")
    assert(rw.category == "Demo: Town", "Rosewood 應帶城鎮類別（得 " .. tostring(rw.category) .. "）")
    local mr = byFrag("March Ridge")
    assert(mr and mr.fillAlpha == 0.3, "應含 March Ridge 示範區域且 fillAlpha 0.3")
    assert(mr.category == "Demo: Field", "March Ridge 地堡應帶野外類別（得 " .. tostring(mr.category) .. "）")
    -- 第四個為多矩形示範（L 形雙矩形，Riverside）＋帶 "enabled": true 展示欄位存在
    local ml = byFrag("Riverside")
    assert(ml, "應含多矩形示範區域（Riverside）")
    assert(#ml.rects == 2, "多矩形示範應含兩個 rects，得到 " .. #ml.rects)
    assert(ml.rects[1].x1 == 6115 and ml.rects[1].y1 == 5235
        and ml.rects[1].x2 == 6150 and ml.rects[1].y2 == 5285, "多矩形示範第一個 rect 應為範本值")
    assert(ml.rects[2].x1 == 6115 and ml.rects[2].y1 == 5285
        and ml.rects[2].x2 == 6180 and ml.rects[2].y2 == 5320, "多矩形示範第二個 rect 應為範本值")

    -- (3) 無翻譯時 name 為 .lua 內建純 ASCII fallback 全文
    assert(wp.name == "Demo zone: West Point Police",
        "無翻譯應退 ASCII fallback，得到 " .. tostring(wp.name))
end)

check("template(a2): getTextOrNull 回中文/特殊字元→UTF-8 原樣＋JSON 跳脫，decode round-trip 正確", function()
    -- WestPoint name 混入 JSON 必跳脫字元（" \ 換行）＋中文，一次驗「跳脫正確」與「中文原樣通過」。
    -- 字面 Chinese 在桌面 Lua 下即 UTF-8 位元組（測試檔 UTF-8 讀入），正是 in-game getText 回傳形狀的等價。
    local trickyName = '示範"a\\b\nc警局'  -- 中文 + " + 反斜線 + 換行 + 中文
    local docText = "以任何語言文字編輯皆可（檔案以 UTF-8 讀取）。"
    local translations = {
        UI_MinidoracatMiniMapZones_TplWestPoint = trickyName,
        UI_MinidoracatMiniMapZones_TplRosewood = "示範區域：Rosewood 消防局",
        UI_MinidoracatMiniMapZones_TplBunker = "示範區域：March Ridge 地堡",
        UI_MinidoracatMiniMapZones_TplDoc = docText,
    }
    _G.getTextOrNull = function(key) return translations[key] end
    local state = newGenHarness(nil)
    local ret = MinidoracatZonesShared.ensureZonesTemplate()
    assert(ret == true, "寫入成功應回 true")
    local raw = table.concat(writesTo(state, P_CANON)[1].parts, "")

    -- 安全性仍成立：字串內的換行/引號/反斜線已被跳脫（無原始控制字元），中文為合法 UTF-8
    assertTemplateSafe(raw)

    -- 中文以字面 UTF-8 出檔，桌面 Lua 直接 decode（無 \u→string.char>255 問題）
    local decoded = MinidoracatZonesJson.decode(raw)
    local result = MinidoracatZonesShared.validateZones(decoded)
    assert(result.count == 4, "範本應驗出 4 個示範區域，得到 " .. result.count)

    -- round-trip：帶 " \ 換行 中文 的 name 經 跳脫→decode 應原樣還原（zones 保序，WestPoint 為第 1 筆）
    local wp = result.zones[1]
    assert(wp.name == trickyName,
        "跳脫/中文 round-trip 失敗：期望 " .. string.format("%q", trickyName)
        .. " 得到 " .. string.format("%q", tostring(wp.name)))
    -- _doc 中文原樣通過
    assert(decoded._doc == docText, "_doc 中文應原樣通過")
end)

check("template(b): 檔已存在（含非空白內容）→不覆寫（getFileWriter 不被呼叫）", function()
    local writerCalls = 0
    local closed = false
    _G.getFileSeparator = function() return "/" end
    _G.cacheFileExists = function() return true end  -- marker 與 zones.json 都在
    -- 新 probe「存在且有非空白內容」才算已存在 → stub 需回非空白內容（yield 一行有內容再 nil）
    _G.getFileReader = function()
        local lines, idx = { '{ "zones": [] }' }, 0
        return { readLine = function() idx = idx + 1; return lines[idx] end,
                 close = function() closed = true end }
    end
    _G.getFileWriter = function()
        writerCalls = writerCalls + 1
        return { write = function() end, close = function() end }
    end
    local ret = MinidoracatZonesShared.ensureZonesTemplate()
    assert(ret == true, "檔已存在應回 true")
    assert(writerCalls == 0, "檔已存在不應呼叫 getFileWriter")
    assert(closed, "探測用 reader 應被 close")
end)

check("template(c): getFileWriter 回 nil→回 false 不拋", function()
    _G.getFileSeparator = function() return "/" end
    _G.cacheFileExists = function(path) return path == P_MARKER end  -- 確定缺檔才會去開 writer
    _G.getFileReader = function() return nil end
    local writerCalls = 0
    _G.getFileWriter = function() writerCalls = writerCalls + 1 return nil end
    local ret = MinidoracatZonesShared.ensureZonesTemplate()
    assert(ret == false, "getFileWriter nil 應回 false（不拋）")
    assert(writerCalls == 1, "應實際嘗試開 writer 一次，得到 " .. writerCalls)
end)

-- Task 1：執行期檔案消失 → ensureZonesTemplateEmpty 重生「空範本」
check("template(empty): ensureZonesTemplateEmpty 寫空範本，decode 得 0 區域＋_doc", function()
    _G.getTextOrNull = nil
    local state = newGenHarness(nil)  -- zones.json 不存在
    local ret = MinidoracatZonesShared.ensureZonesTemplateEmpty()
    assert(ret == true, "寫入成功應回 true")
    local w = writesTo(state, P_CANON)
    assert(#w == 1, "zones.json 應恰寫入一次，得到 " .. #w)
    local raw = table.concat(w[1].parts, "")
    assertTemplateSafe(raw)  -- 無 BOM、無原始控制字元、合法 UTF-8
    local decoded = MinidoracatZonesJson.decode(raw)
    assert(decoded._doc ~= nil, "空範本頂層應含 _doc 說明欄位")
    local result = MinidoracatZonesShared.validateZones(decoded)
    assert(result.count == 0, "空範本應驗出 0 個區域，得到 " .. result.count)
end)

check("template(empty-b): 檔已存在（含非空白內容）→ ensureZonesTemplateEmpty 不覆寫", function()
    _G.getFileSeparator = function() return "/" end
    _G.cacheFileExists = function() return true end
    _G.getFileReader = function()
        local lines, idx = { '{ "zones": [] }' }, 0
        return { readLine = function() idx = idx + 1; return lines[idx] end, close = function() end }
    end
    local writerCalls = 0
    _G.getFileWriter = function()
        writerCalls = writerCalls + 1
        return { write = function() end, close = function() end }
    end
    assert(MinidoracatZonesShared.ensureZonesTemplateEmpty() == true, "檔已存在應回 true")
    assert(writerCalls == 0, "檔已存在不應呼叫 getFileWriter")
end)

check("template(empty-c): getFileWriter 回 nil → ensureZonesTemplateEmpty 回 false 不拋", function()
    _G.getFileSeparator = function() return "/" end
    _G.cacheFileExists = function(path) return path == P_MARKER end
    _G.getFileReader = function() return nil end
    local writerCalls = 0
    _G.getFileWriter = function() writerCalls = writerCalls + 1 return nil end
    assert(MinidoracatZonesShared.ensureZonesTemplateEmpty() == false,
        "getFileWriter nil 應回 false（不拋）")
    assert(writerCalls == 1, "應實際嘗試開 writer 一次，得到 " .. writerCalls)
end)

-- Task 1：0-byte／全空白既有檔 → 新 probe 視同缺失 → 重寫範本（使用者實測踩到的空檔卡死）
check("template(blank-probe): 0-byte／全空白既有檔 → probe 視同缺失，重寫範本", function()
    _G.getTextOrNull = nil
    _G.getFileSeparator = function() return "/" end
    -- 外部工具（VS Code 分頁存空緩衝）弄成 0-byte／全空白：檔「存在但空白」。
    -- 舊 probe 只看存在→永不補寫→卡死；新 probe 需讀到非空白字元才算存在。
    local blankLines, idx = { "", "   ", "\t" }, 0  -- 0-byte 行＋全空白行混合
    _G.cacheFileExists = function() return true end  -- 空白檔確實在新根
    -- landed＝已落地內容（nil＝仍是空白檔）。writeZonesTemplate 現在會寫後讀回驗證，
    -- 故 stub 必須模擬「寫入後讀得回來」，否則驗證永遠失敗。
    local landed = nil
    _G.getFileReader = function()
        if landed ~= nil then
            local pos = 1
            return { readLine = function()
                if pos > #landed then return nil end
                local nl = landed:find("\n", pos, true)
                local line
                if nl then line = landed:sub(pos, nl - 1); pos = nl + 1
                else line = landed:sub(pos); pos = #landed + 1 end
                return line
            end, close = function() end }
        end
        idx = 0
        return { readLine = function() idx = idx + 1; return blankLines[idx] end, close = function() end }
    end
    local written, writerCalls = {}, 0
    _G.getFileWriter = function(_, createIfNull, append)
        writerCalls = writerCalls + 1
        assert(createIfNull == true and append == false, "getFileWriter 參數應為 (path,true,false)")
        return { write = function(_, s) written[#written + 1] = s end,
                 close = function() landed = table.concat(written, "") end }
    end
    local ret = MinidoracatZonesShared.ensureZonesTemplate()
    assert(ret == true, "全空白既有檔應重寫範本並回 true")
    assert(writerCalls == 1, "全空白既有檔應觸發重寫恰一次，得到 " .. writerCalls)
    local raw = table.concat(written, "")
    assertTemplateSafe(raw)
    assert(MinidoracatZonesShared.validateZones(MinidoracatZonesJson.decode(raw)).count == 4,
        "重寫的範本應含 4 個示範區域")
end)

-- Task 1：組字移到建檔之前 → 組字階段拋錯不留空檔（getFileWriter 0 次）。
-- tplText 為 local 無法直接 stub；用 getTextOrNull 回非字串（number）逼 tplText 透傳、
-- tplJsonEscape 對其取 #（length）於組字階段拋錯（#number 拋 "attempt to get length"）。
check("template(assembly-fail): 組字失敗發生在建檔前，zones.json 0 次寫入（不留空檔）", function()
    _G.getTextOrNull = function() return 42 end    -- 非字串 → tplJsonEscape #s 於組字階段拋錯
    local state = newGenHarness(nil)
    local ret = MinidoracatZonesShared.ensureZonesTemplateEmpty()
    assert(ret == false, "組字失敗應回 false（呼叫端 pcall 捕捉）")
    assert(#state.writes == 0, "組字失敗發生在建檔前，不應有任何成功寫入，得到 " .. #state.writes)
end)

-- tplJsonEscape 逐 byte 跳脫（無 gsub/pattern）：JSON 必跳脫者短跳脫、其餘控制字元丟棄、多位元組原樣。
-- tplJsonEscape 為 local，經 ensureZonesTemplate 的 name 間接測（round-trip）。
check("template(esc): 逐 byte 跳脫 \" \\ \\n \\r \\t，其餘控制字元丟棄，多位元組原樣", function()
    local nameIn = 'A"B\\C\tD\12E中'  -- "(跳脫) \(跳脫) TAB(跳脫) FF=0x0C(丟棄) 中文(原樣)
    _G.getTextOrNull = function(key)
        if key == "UI_MinidoracatMiniMapZones_TplWestPoint" then return nameIn end
        return nil  -- 其餘退 ASCII fallback
    end
    local state = newGenHarness(nil)
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "寫入應成功")
    local raw = table.concat(writesTo(state, P_CANON)[1].parts, "")
    assertTemplateSafe(raw)  -- TAB 已跳脫、FF 已丟棄 → 無原始控制字元；中文合法 UTF-8
    local wp = MinidoracatZonesShared.validateZones(MinidoracatZonesJson.decode(raw)).zones[1]
    -- FF(0x0C) 被丟棄，其餘 round-trip 還原（\" → "、\\ → \、\t → TAB）
    assert(wp.name == 'A"B\\C\tDE中',
        "跳脫/丟棄 round-trip 錯：得到 " .. string.format("%q", tostring(wp.name)))
end)

-- Task 1 附帶：靜態鎖 shared 原始碼不得再有「數字轉義字元類」pattern（Kahlua StringLib 會拋）。
check("static(pattern-safe): MinidoracatZonesShared.lua 無數字轉義字元類 pattern", function()
    local f = io.open(sharedDir .. "/MinidoracatZonesShared.lua", "r")
    assert(f, "應能開啟 shared 原始碼")
    local src = f:read("*a")
    f:close()
    -- 偵測 `[` 或 `[^` 後緊跟「反斜線＋數字」的字元類（如 [\0-\31...]）——真機炸點。
    -- 本測試跑在桌面 Lua，grep 原始碼字串安全；shared 原始碼與註解皆不應再含此序列。
    assert(not src:find("%[%^?\\%d"),
        "偵測到數字轉義字元類 pattern（[\\d…）——Kahlua 會拋 malformed pattern，需改逐 byte 掃描")
end)

-------------------------------------------------------------------------------
-- Section A2b: legacy 遷移（zones.txt → zones.json，0.3.0；42.20.1 起 json 回到白名單）
-- marker（migratedToJsonV2.txt）語意：一次性處置完成後，刪 zones.json＝清空區域，
-- 絕不從殘留 legacy 復活舊資料。順序契約：legacy zones.txt 有內容時**優先於**既存的
-- zones.json（後者極可能是 42.19 時代的過期殘骸）。
-------------------------------------------------------------------------------

check("migrate(a): legacy 有內容＋無 marker＋無 zones.json → 原樣搬入 zones.json＋寫 marker", function()
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "existing", "rects": [[1,2,3,4]] } ] }'
    local state = newGenHarness(nil, false, false, { noMarker = true, legacy = legacy })
    local ret = MinidoracatZonesShared.ensureZonesTemplate()
    assert(ret == true, "遷移成功應回 true")
    local w = writesTo(state, P_CANON)
    assert(#w == 1, "zones.json 應恰寫一次（遷移內容，非示範範本），得到 " .. #w)
    assert(table.concat(w[1].parts, "") == legacy, "zones.json 內容應與 legacy 原樣相同")
    assert(state.files[P_MARKER] ~= nil, "遷移完成應寫 marker")
    -- 遷移後內容可被讀取端解析（round-trip）
    local result = MinidoracatZonesShared.validateZones(MinidoracatZonesJson.decode(state.files[P_CANON]))
    assert(result.count == 1, "遷移後應驗出 1 區域，得到 " .. result.count)
end)

check("migrate(b): marker 已在＋殘留 legacy＋zones.json 消失 → 不復活舊資料，重寫示範範本", function()
    _G.getTextOrNull = nil
    local state = newGenHarness(nil, false, false, { legacy = '{ "zones": [ { "name": "stale" } ] }' })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "應寫示範範本並回 true")
    local raw = table.concat(writesTo(state, P_CANON)[1].parts, "")
    local result = MinidoracatZonesShared.validateZones(MinidoracatZonesJson.decode(raw))
    assert(result.count == 4, "應寫 4 區域示範範本（非復活 stale legacy），得到 " .. result.count)
    assert(not raw:find("stale", 1, true), "範本不應含 legacy 舊資料")
end)

check("migrate(c): 順序契約——legacy 有內容時覆寫既存 zones.json，且覆寫前先備份", function()
    -- 0.2.0→0.3.0 升級者的典型磁碟狀態：zones.txt 是真實資料、zones.json 是 42.19 舊副本。
    -- 若沿用 0.2.0「正典已有內容就早退」的順序，舊副本會被保留、使用者資料被丟棄。
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "user-data", "rects": [[1,2,3,4]] } ] }'
    local old4219 = '{ "zones": [ { "name": "old-4219", "rects": [[9,9,10,10]] } ] }'
    local state = newGenHarness(old4219, false, false, { noMarker = true, legacy = legacy })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "遷移成功應回 true")
    assert(state.files[P_CANON] == legacy, "zones.json 應被 legacy 內容覆寫")
    assert(state.files[P_PREBAK] == old4219,
        "覆寫前應把舊 zones.json 原樣備份到 zones.premigrate.bak.json（絕不無備份覆蓋）")
    assert(state.files[P_MARKER] ~= nil, "遷移完成應寫 marker")
end)

check("migrate(c-bak-fail): 覆寫前備份失敗 → 中止，zones.json 一位元組不動、不寫 marker", function()
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "user-data", "rects": [[1,2,3,4]] } ] }'
    local old4219 = '{ "zones": [ { "name": "old-4219", "rects": [[9,9,10,10]] } ] }'
    local state = newGenHarness(old4219, false, false,
        { noMarker = true, legacy = legacy, preBakFails = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "備份失敗應回 false")
    assert(state.files[P_CANON] == old4219, "zones.json 不得被動到")
    assert(state.files[P_MARKER] == nil, "備份失敗不應寫 marker（下次啟動重試）")
end)

check("migrate(c-oversize-canon): 既有 zones.json 超過 1MB（備份不了）→ 中止，不無備份覆寫", function()
    -- 回歸鎖：`probeFileContent(p) == true and readFileCapped(p) or nil` 這種三態寫法會被
    -- `or` 把 false（超限）吞成 nil，導致 oversize 的既有檔被當成「沒有內容」而無備份覆寫。
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "user-data", "rects": [[1,2,3,4]] } ] }'
    local huge = string.rep("x", MinidoracatZonesShared.LIMITS.maxFileBytes + 10)
    local state = newGenHarness(huge, false, false, { noMarker = true, legacy = legacy })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "備份不了應回 false")
    assert(state.files[P_CANON] == huge, "zones.json 不得被無備份覆寫")
    assert(state.files[P_PREBAK] == nil, "不應留下半套備份")
    assert(state.files[P_MARKER] == nil, "不應寫 marker（下次啟動重試）")
end)

check("migrate(c2): 42.19 直上 0.3.0（有 zones.json、無 legacy、無 V1 marker）→ 原封保留", function()
    -- 這台機器從沒跑過 0.2.0，zones.json 就是使用者的有效資料，不得被清空或覆寫。
    _G.getTextOrNull = nil
    local userJson = '{ "zones": [ { "name": "from-4219", "rects": [[1,2,3,4]] } ] }'
    local state = newGenHarness(userJson, false, false, { noMarker = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "應回 true")
    assert(#writesTo(state, P_CANON) == 0, "既有 zones.json 不應被改寫")
    assert(state.files[P_CANON] == userJson, "42.19 使用者資料應原封保留")
    assert(state.files[P_MARKER] ~= nil, "應補寫 marker")
end)

check("migrate(c3): 無 legacy 分支不做任何破壞性動作——既有 zones.json 原封不動", function()
    -- 刻意不以 0.2.0 的 V1 marker 推論「這份 json 是過期殘骸」而清空它：V1 marker 有四種
    -- 寫入情境，三種不代表磁碟上現在有過期的 json，據以刪除會誤刪真實資料。
    -- （V1 marker 在場也一樣不動——本測試即該決策的回歸鎖。）
    _G.getTextOrNull = nil
    local existing = '{ "zones": [ { "name": "keep-me", "rects": [[9,9,10,10]] } ] }'
    local state = newGenHarness(existing, false, false, { noMarker = true, markerV1 = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "應回 true")
    assert(state.files[P_CANON] == existing, "既有 zones.json 不得被清空或覆寫")
    assert(#writesTo(state, P_CANON) == 0, "不應對 zones.json 有任何寫入")
    assert(state.files[P_MARKER] ~= nil, "應寫 marker")
end)

check("migrate(c4): 無 legacy 分支 marker 寫失敗 → 容忍且無副作用，恢復後補寫成功", function()
    -- 本分支不做破壞性動作，故 marker 失敗可容忍：下次啟動重入同分支、狀態完全相同。
    -- （反例：若此分支會 truncate，marker 失敗就會讓下次啟動重複破壞——正是不做推論式刪除的理由。）
    _G.getTextOrNull = nil
    local existing = '{ "zones": [ { "name": "keep-me", "rects": [[9,9,10,10]] } ] }'
    local state = newGenHarness(existing, false, false, { noMarker = true, markerFails = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "marker 失敗仍應回 true（無破壞性動作）")
    assert(state.files[P_CANON] == existing, "zones.json 不得被動到")
    assert(state.files[P_MARKER] == nil, "marker 應寫不出")
    -- 下次啟動（IO 恢復）：狀態完全相同，補寫 marker 成功
    state.opts.markerFails = false
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "恢復後應回 true")
    assert(state.files[P_CANON] == existing, "重入後 zones.json 仍不得被動到")
    assert(state.files[P_MARKER] ~= nil, "marker 應被補寫")
end)

check("migrate(retry-bak-write-once): 重試不得覆寫 premigrate 備份（原檔收據不可被搬運結果蓋掉）", function()
    -- 第一輪：備份 OLD → 搬入 LEGACY → marker 寫失敗（回 false）。
    -- 第二輪：若無條件重寫備份，會把「已是 LEGACY」的 zones.json 當成原檔蓋掉 OLD，原始資料永久消失。
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "legacy-data", "rects": [[1,2,3,4]] } ] }'
    local old4219 = '{ "zones": [ { "name": "old-4219", "rects": [[9,9,10,10]] } ] }'
    local state = newGenHarness(old4219, false, false,
        { noMarker = true, legacy = legacy, markerFails = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "marker 失敗應回 false")
    assert(state.files[P_PREBAK] == old4219, "第一輪備份應為原檔 OLD")
    assert(state.files[P_CANON] == legacy, "第一輪應已搬入 legacy")
    -- 第二輪（marker IO 恢復）
    state.opts.markerFails = false
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "第二輪應補 marker 成功")
    assert(state.files[P_PREBAK] == old4219,
        "premigrate 備份必須 write-once，不得被搬運結果覆寫，實得: " .. tostring(state.files[P_PREBAK]))
    assert(state.files[P_MARKER] ~= nil, "第二輪應寫 marker")
end)

check("migrate(no-rollback): 搬運後 zones.json 被外部改過 → 不得用 legacy 蓋回去（資料回滾）", function()
    -- 承上：第一輪搬運成功但 marker 失敗；該 session 期間外部程式把 zones.json 改成 C。
    -- 第二輪若再讓 legacy 勝出，就是把 C 回滾掉。備份存在＝已搬運過一次，此時一律保持現狀。
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "legacy-data", "rects": [[1,2,3,4]] } ] }'
    local old4219 = '{ "zones": [ { "name": "old-4219", "rects": [[9,9,10,10]] } ] }'
    local external = '{ "zones": [ { "name": "external-new", "rects": [[5,5,6,6]] } ] }'
    local state = newGenHarness(old4219, false, false,
        { noMarker = true, legacy = legacy, markerFails = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "marker 失敗應回 false")
    state.files[P_CANON] = external  -- 外部程式在 session 期間改寫正典檔
    state.opts.markerFails = false
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "應結案回 true")
    assert(state.files[P_CANON] == external,
        "外部寫入不得被 legacy 回滾，實得: " .. tostring(state.files[P_CANON]))
    assert(state.files[P_PREBAK] == old4219, "備份仍應是原檔 OLD")
    assert(state.files[P_MARKER] ~= nil, "應寫 marker 結案，不再重跑遷移")
end)

check("migrate(marker-unreadable): marker 存在但打不開 → fail closed 視為已處置，不重跑遷移", function()
    -- probeFileContent 的 nil 含「存在但打不開」。若當成沒 marker，IO 抖動時會用殘留
    -- legacy 覆蓋掉遷移後才寫進去的新資料。
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "stale-legacy", "rects": [[1,2,3,4]] } ] }'
    local current = '{ "zones": [ { "name": "current-data", "rects": [[5,5,6,6]] } ] }'
    local state = newGenHarness(current, false, false,
        { legacy = legacy, markerUnreadable = true })  -- marker 已 seed 但讀不到
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "應視為已處置並回 true")
    assert(state.files[P_CANON] == current,
        "zones.json 不得被殘留 legacy 覆蓋，實得: " .. tostring(state.files[P_CANON]))
    assert(#writesTo(state, P_CANON) == 0, "不應對 zones.json 有任何寫入")
end)

check("migrate(canon-unreadable): 正典存在但打不開 → 中止，絕不當成空檔無備份覆寫", function()
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "legacy-data", "rects": [[1,2,3,4]] } ] }'
    local current = '{ "zones": [ { "name": "current-data", "rects": [[5,5,6,6]] } ] }'
    local state = newGenHarness(current, false, false,
        { noMarker = true, legacy = legacy, canonUnreadable = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "不可讀應回 false")
    assert(state.files[P_CANON] == current, "zones.json 不得被覆寫")
    assert(state.files[P_PREBAK] == nil, "不應留下備份")
    assert(state.files[P_MARKER] == nil, "不應寫 marker（下次啟動重試）")
end)

check("migrate(writer-nil-no-truncate): 正典 writer 取不到 → 絕不 truncate 一個沒被碰過的檔", function()
    -- getFileWriter 回 nil 可能只是暫時性 IOException；若把它當成「寫壞了」而去 truncate，
    -- 後續那次 truncate 反而會成功，等於親手清空一個我們根本沒動過的檔案。
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "legacy-data", "rects": [[1,2,3,4]] } ] }'
    local current = '{ "zones": [ { "name": "current-data", "rects": [[5,5,6,6]] } ] }'
    local state = newGenHarness(current, false, false,
        { noMarker = true, legacy = legacy, canonWriterFailsOnce = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "writer 取不到應回 false")
    assert(state.files[P_CANON] == current,
        "沒被碰過的 zones.json 不得被 truncate 清空，實得: " .. tostring(state.files[P_CANON]))
    assert(state.files[P_MARKER] == nil, "不應寫 marker")
end)

check("generate(canon-unreadable): 生成按鈕遇正典不可讀 → 中止，不無備份覆寫", function()
    _G.getTextOrNull = nil
    local current = '{ "zones": [ { "name": "current-data", "rects": [[5,5,6,6]] } ] }'
    local state = newGenHarness(current, false, false, { canonUnreadable = true })
    local gen = MinidoracatZonesShared.generateTemplateForLanguage(nil)
    assert(gen.ok == false, "不可讀應中止生成")
    assert(state.files[P_CANON] == current, "zones.json 不得被覆寫")
    assert(#writesTo(state, P_CANON) == 0, "不應對 zones.json 有任何寫入")
end)

check("migrate(prepared-not-applied/writer): 備份成功但 writer 取不到 → 下次啟動必須完成搬運", function()
    -- 「備份存在」只證明 PREPARED，不證明 APPLIED。若只憑備份存在就結案，legacy 會被永久
    -- 忽略、正典永遠停在舊資料——單次暫時性 writer 失敗就造成使用者 0.2.0 的資料再也回不來。
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "legacy-data", "rects": [[1,2,3,4]] } ] }'
    local old4219 = '{ "zones": [ { "name": "old-4219", "rects": [[9,9,10,10]] } ] }'
    local state = newGenHarness(old4219, false, false,
        { noMarker = true, legacy = legacy, canonWriterFailsOnce = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "writer 取不到應回 false")
    assert(state.files[P_CANON] == old4219, "第一輪 zones.json 不得被動到")
    assert(state.files[P_PREBAK] == old4219, "第一輪應已備份原檔")
    assert(state.files[P_MARKER] == nil, "第一輪不得寫 marker")
    -- 第二輪（writer 恢復）：必須真的把 legacy 搬進去，而不是憑「備份存在」就結案
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "第二輪應成功")
    assert(state.files[P_CANON] == legacy,
        "第二輪必須完成搬運（legacy 不得被永久忽略），實得: " .. tostring(state.files[P_CANON]))
    assert(state.files[P_PREBAK] == old4219, "備份仍應是原檔（write-once）")
    assert(state.files[P_MARKER] ~= nil, "第二輪應寫 marker")
end)

check("migrate(prepared-not-applied/verify): 讀回不符被 truncate → 下次啟動必須完成搬運", function()
    -- 同上，但第一輪是「寫了但驗證不符」→ zones.json 被 truncate 成空。空的正典檔同樣代表
    -- 「尚未套用」，不可被當成「已套用後被改過」而結案。
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "legacy-data", "rects": [[1,2,3,4]] } ] }'
    local old4219 = '{ "zones": [ { "name": "old-4219", "rects": [[9,9,10,10]] } ] }'
    local state = newGenHarness(old4219, false, false,
        { noMarker = true, legacy = legacy, canonCorrupt = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "讀回不符應回 false")
    assert(state.files[P_CANON] == "", "半寫的 zones.json 應被 truncate 清空")
    assert(state.files[P_PREBAK] == old4219, "應已備份原檔")
    -- 第二輪（IO 恢復）
    state.opts.canonCorrupt = false
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "第二輪應成功")
    assert(state.files[P_CANON] == legacy,
        "空的正典檔＝尚未套用，第二輪必須完成搬運，實得: " .. tostring(state.files[P_CANON]))
    assert(state.files[P_PREBAK] == old4219, "備份仍應是原檔（write-once）")
end)

check("migrate(toctou): 讀取後、寫入前 zones.json 被外部改寫 → 中止，不得 truncate 掉新內容", function()
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "legacy-data", "rects": [[1,2,3,4]] } ] }'
    local old4219 = '{ "zones": [ { "name": "old-4219", "rects": [[9,9,10,10]] } ] }'
    local fresh = '{ "zones": [ { "name": "external-fresh", "rects": [[7,7,8,8]] } ] }'
    local state = newGenHarness(old4219, false, false,
        { noMarker = true, legacy = legacy, mutateCanonAfterRead = fresh })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "偵測到期間被改寫應中止")
    assert(state.files[P_CANON] == fresh,
        "外部剛寫入的內容不得被 truncate，實得: " .. tostring(state.files[P_CANON]))
    assert(state.files[P_MARKER] == nil, "不應寫 marker（下次啟動重新評估）")
end)

check("template(canon-unreadable): 範本入口遇正典不可讀 → 中止，絕不 truncate 成示範範本", function()
    -- writeZonesTemplate 的 probe 回 nil 有兩義；當成缺檔往下走，getFileWriter(append=false)
    -- 會在建檔當下就把讀不到的真實正典資料輾掉。
    _G.getTextOrNull = nil
    local real = '{ "zones": [ { "name": "real-data", "rects": [[5,5,6,6]] } ] }'
    local state = newGenHarness(real, false, false, { canonUnreadable = true })  -- marker 已 seed
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "不可讀應中止並回 false")
    assert(state.files[P_CANON] == real,
        "讀不到的正典資料不得被範本覆寫，實得: " .. tostring(state.files[P_CANON]))
    assert(#writesTo(state, P_CANON) == 0, "不應對 zones.json 有任何寫入")
    -- 空範本入口（執行期檔案消失路徑）同樣不得覆寫
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplateEmpty() == false, "空範本入口同樣應中止")
    assert(state.files[P_CANON] == real, "空範本入口也不得覆寫")
end)

check("migrate(exists-probe-throws): 存在性探測失敗＝未知 → fail closed，不當成檔不存在", function()
    -- fileExists 若把 pcall 失敗壓成 false，等於謊稱檔案不存在，下游就會無備份覆寫。
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "legacy-data", "rects": [[1,2,3,4]] } ] }'
    local real = '{ "zones": [ { "name": "real-data", "rects": [[5,5,6,6]] } ] }'
    local state = newGenHarness(real, false, false,
        { noMarker = true, legacy = legacy, canonUnreadable = true, cacheExistsThrows = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "未知應 fail closed 回 false")
    assert(state.files[P_CANON] == real,
        "存在性未知時不得覆寫正典，實得: " .. tostring(state.files[P_CANON]))
    assert(state.files[P_PREBAK] == nil, "不應留下備份")
    assert(state.files[P_MARKER] == nil, "不應寫 marker")
end)

check("migrate(partial-backup): 備份半寫失敗須清空 → 下次啟動不得誤判成「已套用後被改過」", function()
    -- 備份寫失敗若留下非空半寫檔，下次啟動 bakDone 只看「非空」就當成有效收據，
    -- 又因 existing ~= bakContent 判成 external edit → 寫 marker → legacy 永久被遮蔽。
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "legacy-data", "rects": [[1,2,3,4]] } ] }'
    local old4219 = '{ "zones": [ { "name": "old-4219", "rects": [[9,9,10,10]] } ] }'
    local state = newGenHarness(old4219, false, false,
        { noMarker = true, legacy = legacy, preBakPartial = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "備份驗證失敗應回 false")
    assert(state.files[P_CANON] == old4219, "zones.json 不得被動到")
    assert(state.files[P_PREBAK] == "", "半寫備份必須被清空（非空備份＝已驗證備份）")
    assert(state.files[P_MARKER] == nil, "不得寫 marker")
    -- 第二輪（IO 恢復）：必須重做備份並完成搬運，而不是把半寫檔當收據結案
    state.opts.preBakPartial = false
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "第二輪應成功")
    assert(state.files[P_PREBAK] == old4219, "第二輪應重做備份為真正的原檔")
    assert(state.files[P_CANON] == legacy,
        "legacy 不得被遮蔽，第二輪須完成搬運，實得: " .. tostring(state.files[P_CANON]))
end)

check("migrate(marker-exists-probe-throws): marker 讀不到＋存在性未知 → fail closed 不重跑遷移", function()
    -- fileExists 三態要在**呼叫點**也正確使用：直接當 boolean 用會讓 nil（未知）等同不存在，
    -- 遷移重跑並用殘留 legacy 覆蓋掉現有正典。
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "stale-legacy", "rects": [[1,2,3,4]] } ] }'
    local current = '{ "zones": [ { "name": "current-data", "rects": [[5,5,6,6]] } ] }'
    local state = newGenHarness(current, false, false,
        { legacy = legacy, markerUnreadable = true, cacheExistsThrows = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "marker 未知，拒絕寫入並回報失敗")
    assert(state.files[P_CANON] == current,
        "現有正典不得被殘留 legacy 覆蓋，實得: " .. tostring(state.files[P_CANON]))
    assert(#writesTo(state, P_CANON) == 0, "不應對 zones.json 有任何寫入")
end)

check("template(toctou): probe 後、寫入前外部寫進真實資料 → 不得被範本覆寫", function()
    _G.getTextOrNull = nil
    local fresh = '{ "zones": [ { "name": "external-fresh", "rects": [[7,7,8,8]] } ] }'
    -- 正典為全空白（probe 視同缺檔）→ 準備寫範本；期間外部寫入 fresh
    local state = newGenHarness("   ", false, false, { mutateCanonAfterRead = fresh })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "已有內容應視為達成，回 true")
    assert(state.files[P_CANON] == fresh,
        "外部剛寫入的內容不得被範本 truncate，實得: " .. tostring(state.files[P_CANON]))
    assert(#writesTo(state, P_CANON) == 0, "不應對 zones.json 有任何寫入")
end)

check("template(write-verify): 範本寫入未落地（PrintWriter 吞 IO）→ 必須回 false，不得謊報成功", function()
    _G.getTextOrNull = nil
    local state = newGenHarness(nil, false, false, { canonCorrupt = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false,
        "寫後讀回不符應回 false（呼叫端才會 log 異常）")
end)

check("generate(toctou): 備份後、覆寫前外部寫進新資料 → 中止，不得銷毀它", function()
    _G.getTextOrNull = nil
    local old4219 = '{ "zones": [ { "name": "old-4219", "rects": [[9,9,10,10]] } ] }'
    local fresh = '{ "zones": [ { "name": "external-fresh", "rects": [[7,7,8,8]] } ] }'
    -- 生成流程讀正典兩次（1: readFileCappedStrict 取備份來源；2: 臨寫前重讀），
    -- 於第 1 次讀完後注入外部寫入
    local state = newGenHarness(old4219, false, false,
        { mutateCanonAfterRead = fresh, mutateAfterNthRead = 1 })
    local gen = MinidoracatZonesShared.generateTemplateForLanguage(nil)
    assert(gen.ok == false, "偵測到期間被改寫應中止")
    assert(state.files[P_CANON] == fresh,
        "外部剛寫入的內容不得被 truncate，實得: " .. tostring(state.files[P_CANON]))
    assert(gen.bakName ~= nil, "備份已寫成，應回報 bakName 讓使用者知道舊內容在哪")
end)

check("generate(write-verify): 覆寫未落地 → ok=false 且照樣回報 bakName", function()
    _G.getTextOrNull = nil
    local old4219 = '{ "zones": [ { "name": "old-4219", "rects": [[9,9,10,10]] } ] }'
    local state = newGenHarness(old4219, false, false, { canonCorrupt = true })
    local gen = MinidoracatZonesShared.generateTemplateForLanguage(nil)
    assert(gen.ok == false, "寫後讀回不符應回 ok=false，不得謊報成功")
    assert(gen.backedUp == true and gen.bakName ~= nil,
        "備份已通過驗證，須回報讓使用者可自行還原")
    assert(state.files["MinidoracatMiniMapZones/" .. gen.bakName] == old4219,
        "備份內容應為覆寫前的原檔")
end)

check("template(preflight-unknown): 兩次 probe 都是 nil 但檔案已被建立 → 不得 fail-open 覆寫", function()
    -- 初始「確定不存在」與 preflight「存在但 reader 打不開」都回 nil；若拿兩值相等當
    -- 「狀態沒變」，就會在未知狀態下 append=false 覆寫掉外部剛建立的真實資料。
    _G.getTextOrNull = nil
    local fresh = '{ "zones": [ { "name": "external-fresh", "rects": [[7,7,8,8]] } ] }'
    local state = newGenHarness(nil, false, false, { canonAppearsUnreadable = fresh })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false,
        "preflight 遇到未知狀態應中止（fail closed）")
    assert(state.files[P_CANON] == fresh,
        "外部剛建立的檔案不得被範本覆寫，實得: " .. tostring(state.files[P_CANON]))
    assert(#writesTo(state, P_CANON) == 0, "不應對 zones.json 有任何寫入")
end)

check("migrate(partial-canon-uncleanable): 半寫正典清不乾淨 → 不得寫 marker 把壞狀態鎖死", function()
    -- 讀回不符 → truncate 也失敗（雙重 IO 失敗）→ 正典留下破格半寫檔。下次啟動若把它
    -- 當成「已套用後被外部改過」而寫 marker，legacy 就永久被遮蔽、且之後刪檔只會重生範本。
    -- 以「內容能否被解析成合法 JSON」區分：破格 → 不寫 marker，回 false 等使用者清掉。
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "legacy-data", "rects": [[1,2,3,4]] } ] }'
    local old4219 = '{ "zones": [ { "name": "old-4219", "rects": [[9,9,10,10]] } ] }'
    local state = newGenHarness(old4219, false, false,
        { noMarker = true, legacy = legacy, canonCorrupt = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "讀回不符應回 false")
    -- 模擬 truncate 也失敗：手動把破格半寫內容放回去（清不乾淨的終態）
    state.files[P_CANON] = "CORRUPTED-TXT-TRUNCA"  -- 截斷的破格 JSON
    state.opts.canonCorrupt = false
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false,
        "破格殘骸不得被當成 external edit 而寫 marker 結案")
    assert(state.files[P_MARKER] == nil,
        "不得寫 marker（寫了就把壞狀態鎖死、legacy 永久遮蔽）")
    assert(state.files[P_CANON] == "CORRUPTED-TXT-TRUNCA", "不得覆蓋（可能是使用者資料）")
    -- 使用者清掉壞檔後，下次啟動自動收斂
    state.files[P_CANON] = nil
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "清掉壞檔後應自動收斂")
    assert(state.files[P_CANON] == legacy, "收斂後應完成搬運")
end)

check("migrate(external-edit-still-closes): 合法 JSON 的外部改寫仍照常補 marker 結案", function()
    -- 與上一則相對：內容能解析＝真的是外部寫的資料，不是殘骸 → 保持現狀、補 marker，
    -- 不可用 legacy 回滾，也不該讓使用者每次啟動都看到失敗 log。
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "legacy-data", "rects": [[1,2,3,4]] } ] }'
    local old4219 = '{ "zones": [ { "name": "old-4219", "rects": [[9,9,10,10]] } ] }'
    local external = '{ "zones": [ { "name": "external-new", "rects": [[5,5,6,6]] } ] }'
    local state = newGenHarness(old4219, false, false,
        { noMarker = true, legacy = legacy, markerFails = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "marker 失敗應回 false")
    state.files[P_CANON] = external
    state.opts.markerFails = false
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "合法 JSON 應補 marker 結案")
    assert(state.files[P_CANON] == external, "外部寫入不得被 legacy 回滾")
    assert(state.files[P_MARKER] ~= nil, "應寫 marker，不讓使用者每次啟動都看到失敗")
end)

check("migrate(partial-bak-uncleanable): 半寫備份清不乾淨 → 不得被當成有效收據而寫 marker", function()
    -- 備份寫失敗 → truncate 也失敗（雙重 IO 失敗）→ 留下截斷的破格備份。若 bakDone 只看
    -- 「非空」，下一輪會把正典誤判成「已套用後被改過」而寫 marker，legacy 永久被遮蔽。
    -- 收據必須「非空且能解析成合法 JSON」才算數：破格 ⇒ 重做備份並完成搬運。
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "legacy-data", "rects": [[1,2,3,4]] } ] }'
    local old4219 = '{ "zones": [ { "name": "old-4219", "rects": [[9,9,10,10]] } ] }'
    local state = newGenHarness(old4219, false, false,
        { noMarker = true, legacy = legacy, preBakPartial = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "備份驗證失敗應回 false")
    -- 模擬 truncate 也失敗：破格半寫備份留在磁碟上
    state.files[P_PREBAK] = '{ "zones": [ { "name": "old-42'  -- 截斷的破格 JSON
    state.opts.preBakPartial = false
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "第二輪應完成搬運")
    assert(state.files[P_MARKER] ~= nil, "第二輪應寫 marker")
    assert(state.files[P_PREBAK] == old4219,
        "破格備份應被重做為真正的原檔，實得: " .. tostring(state.files[P_PREBAK]))
    assert(state.files[P_CANON] == legacy,
        "legacy 不得被遮蔽，須完成搬運，實得: " .. tostring(state.files[P_CANON]))
end)

check("migrate(d): legacy 超過 1MB → 遷移失敗、不寫 marker、不寫範本（下次啟動重試）", function()
    _G.getTextOrNull = nil
    local huge = string.rep("x", MinidoracatZonesShared.LIMITS.maxFileBytes + 10)
    local state = newGenHarness(nil, false, false, { noMarker = true, legacy = huge })
    local ret = MinidoracatZonesShared.ensureZonesTemplate()
    assert(ret == false, "遷移失敗應中止範本寫入並回 false（防示範範本遮蔽 legacy）")
    assert(#state.writes == 0, "不應有任何成功寫入（marker/範本皆不寫），得到 " .. #state.writes)
    assert(state.files[P_MARKER] == nil, "遷移失敗不應寫 marker（保留下次重試）")
end)

check("migrate(e): 命名回歸鎖——每個寫檔路徑都是小寫 .json/.txt、裸 .bak 不用", function()
    _G.getTextOrNull = nil
    local existing = '{ "zones": [ { "name": "existing", "rects": [[1,2,3,4]] } ] }'
    newGenHarness(existing)
    -- stub 模擬引擎：42.20.1+ 的 json 過關，裸 .bak 與大小寫不符者靜默回 nil
    assert(_G.getFileWriter(P_CANON, true, false) ~= nil, "42.20.1+ 的 .json 應可寫")
    assert(_G.getFileWriter("MinidoracatMiniMapZones/zones.20260101-120000.bak", true, false) == nil,
        "裸 .bak 應被白名單拒絕（getFileExtension 只看最後一個點之後）")
    assert(_G.getFileWriter("MinidoracatMiniMapZones/zones.JSON", true, false) == nil,
        "白名單大小寫敏感，.JSON 應被拒絕")
    -- 上面的探測會截斷 zones.json；生成另用一份乾淨的磁碟，才會真的走備份分支
    local state = newGenHarness(existing)
    local gen = MinidoracatZonesShared.generateTemplateForLanguage(nil)
    assert(gen.ok == true and gen.backedUp == true, "生成應先備份再覆寫")
    assert(#writesTo(state, "MinidoracatMiniMapZones/" .. gen.bakName) == 1 and gen.bakName:find("%.bak%.json$"),
        "備份應寫成 .bak.json")
    for _, w in ipairs(state.writes) do
        assert(extAllowed(w.path), "寫檔副檔名應在白名單內，卻寫了 " .. w.path)
    end
end)

check("migrate(f): legacy 尾端空行（\n\n 結尾）→ 剝除後仍成功遷移（驗證冪等）", function()
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "existing", "rects": [[1,2,3,4]] } ] }\n\n'
    local state = newGenHarness(nil, false, false, { noMarker = true, legacy = legacy })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "尾端空行的合法舊檔應成功遷移")
    assert(state.files[P_MARKER] ~= nil, "應寫 marker")
    assert(state.files[P_CANON] == '{ "zones": [ { "name": "existing", "rects": [[1,2,3,4]] } ] }',
        "zones.json 應為剝除尾端空行後的內容")
end)

check("migrate(g): marker 寫入失敗（migrated 分支）→ 回 false 不追認；marker 恢復後補寫成功", function()
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "existing", "rects": [[1,2,3,4]] } ] }'
    local state = newGenHarness(nil, false, false, { noMarker = true, legacy = legacy, markerFails = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false,
        "marker（不變式承載者）寫失敗應回 false")
    assert(state.files[P_MARKER] == nil, "marker 不應存在")
    -- marker IO 恢復（下次啟動）：legacy 內容再搬一次（冪等）→ 補 marker 成功
    state.opts.markerFails = false
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "恢復後應補 marker 並回 true")
    assert(state.files[P_MARKER] ~= nil, "marker 應被補寫")
end)

check("migrate(h): 寫後讀回不符 → truncate 清空正典檔、不寫 marker；下次啟動從 legacy 重試成功", function()
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "existing", "rects": [[1,2,3,4]] } ] }'
    local state = newGenHarness(nil, false, false, { noMarker = true, legacy = legacy, canonCorrupt = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "讀回不符應回 false")
    assert(state.files[P_MARKER] == nil, "讀回不符不應寫 marker（防追認損壞檔）")
    assert(state.files[P_CANON] == "", "損壞的 zones.json 應被 truncate 清空（防下次啟動追認）")
    -- 下次啟動（IO 恢復）：txt 空白 → 從 legacy 重試 → 成功
    state.opts.canonCorrupt = false
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "IO 恢復後重試應成功")
    assert(state.files[P_CANON] == legacy, "重試後 zones.json 應為 legacy 內容")
    assert(state.files[P_MARKER] ~= nil, "重試成功應寫 marker")
end)

check("migrate(i): generateTemplateForLanguage 的遷移閘——legacy 先搬入再備份覆寫", function()
    _G.getTextOrNull = nil  -- ASCII fallback 路徑（可 decode）
    local legacy = '{ "zones": [ { "name": "existing", "rects": [[1,2,3,4]] } ] }'
    local state = newGenHarness(nil, false, false, { noMarker = true, legacy = legacy })
    local gen = MinidoracatZonesShared.generateTemplateForLanguage(nil)
    assert(gen.ok == true, "生成應成功")
    assert(state.files[P_MARKER] ~= nil, "生成前應先完成遷移（marker 已寫）")
    assert(gen.backedUp == true, "遷移後 zones.json 有內容，生成應先備份")
    local bakPath = "MinidoracatMiniMapZones/" .. tostring(gen.bakName)
    assert(state.files[bakPath] == legacy, "備份內容應為遷移進來的 legacy 內容")
    local result = MinidoracatZonesShared.validateZones(MinidoracatZonesJson.decode(state.files[P_CANON]))
    assert(result.count == 4, "zones.json 最終應為 4 區域範本")
end)

check("migrate(j): session 快取——oversize legacy 只實讀一次，重複呼叫不重掃", function()
    _G.getTextOrNull = nil
    local huge = string.rep("x", MinidoracatZonesShared.LIMITS.maxFileBytes + 10)
    local state = newGenHarness(nil, false, false, { noMarker = true, legacy = huge })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "oversize 應回 false")
    local readsAfterFirst = state.reads[P_LEGACY] or 0
    assert(readsAfterFirst >= 1, "首次應實讀 legacy")
    -- 模擬 pollNow 穩態迴圈：不重置快取連續呼叫，不得再開 legacy
    for _ = 1, 3 do
        assert(MinidoracatZonesShared.ensureZonesTemplateEmpty() == false, "快取 false 應持續回 false")
    end
    assert((state.reads[P_LEGACY] or 0) == readsAfterFirst,
        "session 快取應防止 legacy 重掃，讀取次數不應增加")
end)

check("migrate(k): legacy 存在但不可讀（reader nil＋cacheFileExists true）→ false 不寫 marker；恢復後成功", function()
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "existing", "rects": [[1,2,3,4]] } ] }'
    local state = newGenHarness(nil, false, false, { noMarker = true, legacy = legacy, legacyUnreadable = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false,
        "不可讀 legacy 應回 false（防誤寫 no-legacy marker 致永不遷移）")
    assert(state.files[P_MARKER] == nil, "不可讀不應寫 marker")
    state.opts.legacyUnreadable = false
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate() == true, "恢復可讀後應遷移成功")
    assert(state.files[P_CANON] == legacy, "遷移內容應為 legacy 原樣")
end)

check("migrate(l): verify 讀回拋例外 → 收斂 false、不清理未知內容，同 session 不被追認", function()
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "existing", "rects": [[1,2,3,4]] } ] }'
    local state = newGenHarness(nil, false, false, { noMarker = true, legacy = legacy, verifyThrows = true })
    assert(MinidoracatZonesShared.ensureZonesTemplate() == false, "verify 例外應收斂為 false（非上拋）")
    assert(state.files[P_MARKER] == nil, "例外不應寫 marker")
    assert(state.files[P_CANON] == legacy and #writesTo(state, P_CANON) == 1, "不可讀時不能盲目清空")
    assert(MinidoracatZonesShared.ensureZonesTemplateEmpty() == false, "同 session 快取 false，不重跑")
    assert(state.files[P_MARKER] == nil, "同 session 不得經快速路徑追認")
end)

check("generate(migrate-false): 遷移失敗（marker 寫不出）→ 生成中止、不覆寫", function()
    _G.getTextOrNull = nil
    local legacy = '{ "zones": [ { "name": "existing", "rects": [[1,2,3,4]] } ] }'
    local state = newGenHarness(nil, false, false, { noMarker = true, legacy = legacy, markerFails = true })
    local gen = MinidoracatZonesShared.generateTemplateForLanguage(nil)
    assert(gen.ok == false, "遷移失敗生成應中止（belt-and-suspenders 閘）")
    assert(state.files[P_CANON] == legacy, "zones.json 應停在遷移內容，不被示範範本覆寫")
end)

-------------------------------------------------------------------------------
-- Section A3: generateTemplateForLanguage (指定語系範本生成 / 不覆蓋語意)
-- EN 與「跟隨當前」(nil) 走可 decode 的 ASCII 路徑，完整鎖內容＋檔案目標邏輯；
-- CH/CN/JP 的 \u CJK 在桌面 Lua 下 string.char>255 range-error（見檔頭 NOTE），四語逐字
-- 內容鎖定改由 scripts/tests/test_tpl_strings.py 負責（Python 無此限制）。
-------------------------------------------------------------------------------

-- 真實 backupStamp 格式鎖（須在下方 harness stub 之前跑）：YYYYMMDD-HHMMSS，毫秒尾碼可選（fix3a）
check("backupStamp: 真實時鐘輸出為 YYYYMMDD-HHMMSS（毫秒尾碼可選）", function()
    local s = MinidoracatZonesShared.backupStamp()
    -- 此環境無 getTimestampMs stub → 走秒級（無尾碼）；pattern 允許可選 -%d%d%d 尾碼
    assert(type(s) == "string" and (s:match("^%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d$")
        or s:match("^%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d%-%d%d%d$")),
        "backupStamp 應為 YYYYMMDD-HHMMSS[-mmm]，得到 " .. tostring(s))
end)

-- fix3a：getTimestampMs 可用時附加毫秒尾碼（同秒連按不再撞同名 .bak）
check("backupStamp(fix3a): getTimestampMs 可用時附加 -mmm 毫秒尾碼", function()
    _G.getTimestampMs = function() return 1234567789 end  -- %1000 = 789
    local s = MinidoracatZonesShared.backupStamp()
    _G.getTimestampMs = nil  -- 還原，避免污染後續（其餘測試預期秒級）
    assert(s:match("^%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d%-789$"),
        "應附加 -789 毫秒尾碼，得到 " .. tostring(s))
end)

-- 固定時鐘（backupStamp 經 module table 呼叫故可覆蓋）讓備份檔名可斷言。
-- 須在上方兩個「真實時鐘」backupStamp 測試之後才 stub；對本檔後續所有測試生效
-- （含 server 段），server 段故只斷言 bakName 樣式不斷言時刻。
MinidoracatZonesShared.backupStamp = function() return "20260101-120000" end

-- 內容與檔案目標邏輯用「跟隨當前」(nil) 路徑驗證：走 tplText/getText，getTextOrNull 回 ASCII
-- 即可 decode（指定語系 CH/CN/EN/JP 都會整份 decode 到 CH 的 CJK \u 而 range-error，見下 ENV-LIMITED）。
local GEN_NAMES = {
    UI_MinidoracatMiniMapZones_TplWestPoint = "CUR West",
    UI_MinidoracatMiniMapZones_TplRosewood = "CUR Rose",
    UI_MinidoracatMiniMapZones_TplBunker = "CUR Bunk",
    UI_MinidoracatMiniMapZones_TplMultiRect = "CUR Multi Riverside",
    UI_MinidoracatMiniMapZones_TplDoc = "CUR doc",
}

check("generate(nil): 跟隨當前→zones.json，decode 4 區域（含多矩形）＋名稱取自 getText", function()
    _G.getTextOrNull = function(k) return GEN_NAMES[k] end
    local state = newGenHarness(nil)  -- zones.json 不存在 → 寫 zones.json
    local gen = MinidoracatZonesShared.generateTemplateForLanguage(nil)
    assert(gen.ok == true, "生成應成功")
    assert(gen.wrotePath == "zones.json", "空檔應寫 zones.json，得到 " .. tostring(gen.wrotePath))
    assert(gen.backedUp == false, "缺檔生成不應備份，backedUp 應為 false")
    assert(gen.bakName == nil, "缺檔生成 bakName 應為 nil，得到 " .. tostring(gen.bakName))
    assert(#state.writes == 1 and state.writes[1].path == "MinidoracatMiniMapZones/zones.json",
        "應恰寫入 zones.json 一次（無 .bak）")
    local raw = table.concat(state.writes[1].parts, "")
    assertTemplateSafe(raw)
    local result = MinidoracatZonesShared.validateZones(MinidoracatZonesJson.decode(raw))
    assert(result.count == 4, "範本應 4 區域，得到 " .. result.count)
    assert(result.zones[1].name == "CUR West", "第一區域名稱應取自 getText，得到 " .. tostring(result.zones[1].name))
    assert(result.zones[4].name == "CUR Multi Riverside" and #result.zones[4].rects == 2,
        "第四區域應為多矩形（兩 rects）")
end)

check("generate(有內容→備份+套用): zones.json 有內容→先原樣備份 .bak 再覆寫 zones.json", function()
    _G.getTextOrNull = function(k) return GEN_NAMES[k] end
    local oldContent = '{ "zones": [ { "name": "existing" } ] }'
    local state = newGenHarness(oldContent)  -- zones.json 已有內容
    local gen = MinidoracatZonesShared.generateTemplateForLanguage(nil)
    assert(gen.ok == true, "生成應成功")
    assert(gen.wrotePath == "zones.json", "有內容也一律套用到 zones.json，得到 " .. tostring(gen.wrotePath))
    assert(gen.backedUp == true, "有內容應先備份，backedUp 應為 true")
    assert(gen.bakName == "zones.20260101-120000.bak.json",
        "bakName 應為時間戳備份檔名，得到 " .. tostring(gen.bakName))
    -- 順序：先寫 .bak（原樣備份），再寫 zones.json（新範本）
    assert(#state.writes == 2, "應恰兩次寫入（.bak + zones.json），得到 " .. #state.writes)
    assert(state.writes[1].path == "MinidoracatMiniMapZones/zones.20260101-120000.bak.json",
        "第一次寫入應為時間戳 .bak 備份，得到 " .. state.writes[1].path)
    assert(state.writes[2].path == "MinidoracatMiniMapZones/zones.json",
        "第二次寫入應覆寫 zones.json，得到 " .. state.writes[2].path)
    -- (a) .bak 內容與舊 zones.json byte 相同（單行內容 readLine 逐行 concat 完整還原）
    assert(table.concat(state.writes[1].parts, "") == oldContent,
        ".bak 內容應與舊 zones.json byte 相同")
    -- zones.json 為新 4 區域範本
    local result = MinidoracatZonesShared.validateZones(
        MinidoracatZonesJson.decode(table.concat(state.writes[2].parts, "")))
    assert(result.count == 4, "zones.json 應為新 4 區域範本，得到 " .. result.count)
end)

check("generate(備份失敗→中止): .bak 寫入失敗→中止、zones.json 不被寫、ok=false", function()
    _G.getTextOrNull = function(k) return GEN_NAMES[k] end
    local oldContent = '{ "zones": [ { "name": "existing" } ] }'
    local state = newGenHarness(oldContent, true)  -- *.bak.json 的 getFileWriter 回 nil（備份失敗）
    local gen = MinidoracatZonesShared.generateTemplateForLanguage(nil)
    assert(gen.ok == false, "備份失敗應回 ok=false，得到 " .. tostring(gen.ok))
    assert(gen.wrotePath == nil, "備份失敗不應回 wrotePath，得到 " .. tostring(gen.wrotePath))
    assert(gen.backedUp == false, "備份失敗 backedUp 應為 false")
    assert(gen.bakName == nil, "備份失敗 bakName 應為 nil，得到 " .. tostring(gen.bakName))
    -- 關鍵：zones.json 一位元組不動（getFileWriter 從未成功寫過 zones.json）
    for _, w in ipairs(state.writes) do
        assert(w.path ~= "MinidoracatMiniMapZones/zones.json",
            "備份失敗絕不可寫 zones.json，卻寫了 " .. w.path)
    end
    assert(#state.writes == 0, "備份失敗不應留下任何成功寫入，得到 " .. #state.writes)
end)

check("generate(fix3b): bak 讀回驗證失敗（PrintWriter 吞 IO）→中止、zones.json 不被寫、ok=false", function()
    _G.getTextOrNull = function(k) return GEN_NAMES[k] end
    local oldContent = '{ "zones": [ { "name": "existing" } ] }'
    local state = newGenHarness(oldContent, false, true)  -- .bak 落地內容與寫入不符
    local gen = MinidoracatZonesShared.generateTemplateForLanguage(nil)
    assert(gen.ok == false, "讀回驗證失敗應回 ok=false，得到 " .. tostring(gen.ok))
    assert(gen.wrotePath == nil, "讀回驗證失敗不應回 wrotePath，得到 " .. tostring(gen.wrotePath))
    assert(gen.backedUp == false and gen.bakName == nil, "讀回驗證失敗不應宣稱備份成功")
    -- 關鍵：zones.json 一位元組不動（.bak 寫過但 zones.json 從未被寫）
    for _, w in ipairs(state.writes) do
        assert(w.path ~= "MinidoracatMiniMapZones/zones.json",
            "讀回驗證失敗絕不可寫 zones.json，卻寫了 " .. w.path)
    end
end)

check("generate(blank→zones.json): zones.json 全空白視同缺檔→寫 zones.json（非 example）", function()
    _G.getTextOrNull = function(k) return GEN_NAMES[k] end
    local state = newGenHarness("   \n\t\n")  -- 存在但全空白
    local gen = MinidoracatZonesShared.generateTemplateForLanguage(nil)
    assert(gen.wrotePath == "zones.json", "全空白應視同缺檔寫 zones.json，得到 " .. tostring(gen.wrotePath))
    assert(gen.backedUp == false, "全空白視同缺檔不應備份，backedUp 應為 false")
    assert(#state.writes == 1 and state.writes[1].path == "MinidoracatMiniMapZones/zones.json",
        "應恰寫 zones.json 一次（無 .bak）")
end)

check("generate(指定語系)[ENV-LIMITED]: 桌面 Lua decode CJK \\u range-error → pcall 吞成 ok=false", function()
    -- TPL_STRINGS_JSON 為單一 JSON 物件，decode 會整份解析；第一個語系 CH 的中文 \u 於桌面/PUC Lua
    -- string.char>255 即 range-error，故「任一」指定語系（含純 ASCII 的 EN）在桌面 Lua 皆 decode 失敗，
    -- 由 generateTemplateForLanguage 外層 pcall 吞成 { ok=false }（不炸 harness）。實機 Kahlua 以 UTF-16
    -- code unit 儲存 BMP codepoint 故四語皆正常生成；四語逐字內容由 test_tpl_strings.py 鎖定（見檔頭 NOTE）。
    _G.getTextOrNull = nil
    local state = newGenHarness(nil)
    for _, lang in ipairs({ "CH", "CN", "EN", "JP", "ZZ" }) do
        local gen = MinidoracatZonesShared.generateTemplateForLanguage(lang)
        assert(gen.ok == false and gen.wrotePath == nil,
            lang .. " 在桌面 Lua 下應 ok=false（ENV-LIMITED/未知語系），得到 ok=" .. tostring(gen.ok))
    end
    assert(#state.writes == 0, "decode 失敗不應留下任何寫入")
end)

-------------------------------------------------------------------------------
-- Section B: server cache replacement + byte budget (Events/engine stub)
-------------------------------------------------------------------------------

-- 共用的引擎 stub 建構器：每個 check() 各自呼叫一次，取得獨立作用域的
-- handlers/fileContent/captured，避免跨 check 互相污染狀態。
local function newServerHarness()
    MinidoracatZonesShared._migrateSessionResult = nil  -- 重置遷移 session 快取（每 check 獨立）
    -- path-aware：zones.json 走 fileContent（既有測試介面不變）；marker 預設「已處理」
    -- （migration no-op，維持既有測試的 writerCalls 語意）；legacy zones.json 預設不存在；
    -- 其他路徑（.bak.json 等）落 state.files（writer close 後落地，供讀回驗證）。
    local state = { fileContent = nil, markerContent = "handled", legacyContent = nil,
                    files = {}, handlers = {}, sent = {}, written = {}, writerCalls = 0 }
    local function contentFor(path)
        if path == P_MARKER then return state.markerContent end
        if path == P_LEGACY then return state.legacyContent end
        if path == P_CANON then return state.fileContent end
        return state.files[path]
    end
    _G.cacheFileExists = function(path) return contentFor(path) ~= nil end
    _G.getFileReader = function(path, _)
        local text = contentFor(path)
        if text == nil then return nil end
        local pos = 1
        return {
            readLine = function()
                if pos > #text then return nil end
                local nl = text:find("\n", pos, true)
                local line
                if nl then
                    line = text:sub(pos, nl - 1)
                    pos = nl + 1
                else
                    line = text:sub(pos)
                    pos = #text + 1
                end
                return line
            end,
            close = function() end,
        }
    end
    _G.getFileSeparator = function() return "/" end
    -- 空範本重生（ensureZonesTemplateEmpty）用：捕捉寫出內容與呼叫次數。
    -- getTextOrNull=nil → 範本 _doc 走 ASCII fallback（server 測試不校驗翻譯文字，求確定性）。
    _G.getTextOrNull = nil
    _G.getFileWriter = function(path, _, _)
        if not extAllowed(path) then return nil end  -- 副檔名白名單模擬（核心回歸鎖）
        if path == P_MARKER then
            -- marker 寫入不計入 writerCalls（既有測試斷言只針對範本/zones.json 寫入）
            return { write = function(_, s) state.markerContent = (state.markerContent or "") .. s end,
                     close = function() end }
        end
        state.writerCalls = state.writerCalls + 1
        local parts = {}
        return { write = function(_, s) parts[#parts + 1] = s; state.written[#state.written + 1] = s end,
                 close = function()
                     state.files[path] = table.concat(parts, "")
                     -- zones.json 寫入落地回 fileContent：後續 pollNow 讀到「剛寫出的內容」
                     -- （修 codex 抓到的假綠：生成後廣播的其實是舊快取）
                     if path == P_CANON then state.fileContent = state.files[path] end
                 end }
    end
    _G.isServer = function() return true end
    _G.getTimestampMs = function() return 0 end
    _G.SandboxVars = nil
    _G.Capability = { ManipulateMods = "ManipulateMods" }
    _G.Events = {
        OnServerStarted = { Add = function(fn) state.handlers.onServerStarted = fn end },
        OnClientCommand = { Add = function(fn) state.handlers.onClientCommand = fn end },
        OnTick = { Add = function(fn) state.handlers.onTick = fn end },
        EveryOneMinute = { Add = function(fn) state.handlers.onEveryMinute = fn end },
    }
    _G.sendServerCommand = function(...)
        state.sent[#state.sent + 1] = { ... }
    end
    -- Task 3：語系重同步 stub。預設「選項語言＝生效語言」一致 → resyncTranslatorLanguage no-op，
    -- 現有 server 測試不受影響；Task 3 專屬測試呼叫 newServerHarness 後再覆寫 optionLang/currentLang
    -- 觸發不一致。loadFiles 預設把 currentLang 對齊 optionLang 並計數。
    state.loadFilesCalls = 0
    state.optionLang = "EN"
    state.currentLang = "EN"
    _G.getCore = function()
        return { getOptionLanguageName = function() return state.optionLang end }
    end
    _G.Translator = {
        getLanguage = function() return { name = function() return state.currentLang end } end,
        loadFiles = function()
            state.loadFilesCalls = state.loadFilesCalls + 1
            state.currentLang = state.optionLang
        end,
    }
    dofile(serverDir .. "/MinidoracatMiniMapZonesServer.lua")
    return state
end

check("server: pollNow 對 decode 成功原子替換快取／decode 失敗保留快取", function()
    local state = newServerHarness()
    assert(state.handlers.onServerStarted, "OnServerStarted 未註冊")
    assert(state.handlers.onClientCommand, "OnClientCommand 未註冊")

    state.fileContent = '[{"name":"Z1","rects":[[0,0,10,10]]}]'
    state.handlers.onServerStarted()

    local player = { getRole = function() return { hasCapability = function() return true end } end }

    -- 壞 JSON → reloadResult.ok=false，快取應保留原本 1 筆
    state.sent = {}
    state.fileContent = "{not valid json"
    state.handlers.onClientCommand("MinidoracatMiniMapZones", "reloadZones", player, {})
    local reloadResult
    for _, call in ipairs(state.sent) do
        if call[3] == "reloadResult" then reloadResult = call[4] end
    end
    assert(reloadResult, "應送出 reloadResult")
    assert(reloadResult.ok == false, "壞 JSON 應回報 ok=false")
    assert(reloadResult.count == 1, "快取應保留原本 1 筆，得到 " .. tostring(reloadResult.count))

    -- 好 JSON（2 個 zone）→ 快取應原子替換為 2
    state.sent = {}
    state.fileContent = '[{"name":"Z1","rects":[[0,0,10,10]]},{"name":"Z2","rects":[[20,20,30,30]]}]'
    state.handlers.onClientCommand("MinidoracatMiniMapZones", "reloadZones", player, {})
    reloadResult = nil
    for _, call in ipairs(state.sent) do
        if call[3] == "reloadResult" then reloadResult = call[4] end
    end
    assert(reloadResult and reloadResult.ok == true and reloadResult.count == 2,
        "好 JSON 應原子替換快取為 2 筆")
end)

check("server(B1): enqueueFullSync 依 wire byte budget 分包，不只看 zone 數", function()
    local state = newServerHarness()

    -- 150 個 zone（count-based 舊上限）、每個 name 190 字元 → 若分包只看數量
    -- (150/包) 會遠超 maxPacketWireBytes；現在應依 byte budget 切成多包
    local zones = {}
    local longName = string.rep("N", 190)
    for i = 1, 150 do
        zones[i] = string.format('{"name":"%s%d","rects":[[%d,%d,%d,%d]]}',
            longName, i, i, i, i + 10, i + 10)
    end
    state.fileContent = "[" .. table.concat(zones, ",") .. "]"
    state.handlers.onServerStarted()
    for _ = 1, 20 do state.handlers.onTick() end  -- 消化送包佇列（≤2 包/tick）

    local packets = {}
    for _, call in ipairs(state.sent) do
        if call[2] == "zoneData" then packets[#packets + 1] = call[3] end
    end
    assert(#packets > 1, "150 個長 name zone 應被切成多包，得到 " .. #packets .. " 包")

    local budget = MinidoracatZonesShared.LIMITS.maxPacketWireBytes
    local totalZones = 0
    for i, packet in ipairs(packets) do
        local packetBytes = 0
        for _, wireZone in ipairs(packet.zones) do
            packetBytes = packetBytes + MinidoracatZonesShared.wireBytes(wireZone)
        end
        totalZones = totalZones + #packet.zones
        assert(packetBytes <= budget,
            string.format("封包 #%d 為 %d bytes，超過 budget %d", i, packetBytes, budget))
        -- 同時遠離引擎 1MB 死鎖線，留大量安全邊際
        assert(packetBytes < 200000, string.format("封包 #%d 為 %d bytes，遠超預期安全邊際", i, packetBytes))
    end
    assert(totalZones == 150, "分包後 zone 總數應仍為 150，得到 " .. totalZones)
end)

check("server(task1): 執行期檔案消失 → pollNow 重生空範本恰一次且套用空集(count=0)", function()
    local state = newServerHarness()
    -- 啟動時檔案存在（1 zone）→ ensureZonesTemplate probe 命中，不寫範本
    state.fileContent = '[{"name":"Z1","rects":[[0,0,10,10]]}]'
    state.handlers.onServerStarted()
    assert(state.writerCalls == 0, "檔案存在時啟動不應寫範本，得到 " .. state.writerCalls)

    -- 檔案在執行期消失（getFileReader 回 nil）
    state.fileContent = nil
    state.sent = {}
    local player = { getRole = function() return { hasCapability = function() return true end } end }
    state.handlers.onClientCommand("MinidoracatMiniMapZones", "reloadZones", player, {})

    -- 恰重生一次（reloadZones→pollNow(true)→readFileCapped nil→ensureZonesTemplateEmpty→getFileWriter 一次）
    assert(state.writerCalls == 1, "檔案消失應重生空範本恰一次，得到 " .. state.writerCalls)
    -- 寫出的內容 decode 後為 0 區域＋含 _doc
    local raw = table.concat(state.written, "")
    assertTemplateSafe(raw)
    local decoded = MinidoracatZonesJson.decode(raw)
    assert(decoded._doc ~= nil, "重生的空範本應含 _doc")
    assert(MinidoracatZonesShared.validateZones(decoded).count == 0, "空範本應驗出 0 區域")
    -- 套用空集：reloadResult.count == 0
    local reloadResult
    for _, call in ipairs(state.sent) do
        if call[3] == "reloadResult" then reloadResult = call[4] end
    end
    assert(reloadResult and reloadResult.ok == true and reloadResult.count == 0,
        "重生後套用空集，reloadResult.count 應為 0")
end)

check("server(task1-ws): runtime 全空白內容 → 視同空集 count=0，不 decode 不報 parse error", function()
    local state = newServerHarness()
    -- 啟動時 1 zone（probe 命中非空白 → 不寫範本、載入 1 筆）
    state.fileContent = '[{"name":"Z1","rects":[[0,0,10,10]]}]'
    state.handlers.onServerStarted()
    -- 執行期檔案被弄成全空白（外部工具存空緩衝：檔存在但只有空白）
    state.fileContent = "   \n\t \n  "
    state.sent = {}
    local writerBefore = state.writerCalls
    local player = { getRole = function() return { hasCapability = function() return true end } end }
    state.handlers.onClientCommand("MinidoracatMiniMapZones", "reloadZones", player, {})
    local reloadResult
    for _, call in ipairs(state.sent) do
        if call[3] == "reloadResult" then reloadResult = call[4] end
    end
    assert(reloadResult and reloadResult.ok == true and reloadResult.count == 0,
        "全空白內容應視同空集 count=0 ok=true，得到 ok=" .. tostring(reloadResult and reloadResult.ok)
        .. " count=" .. tostring(reloadResult and reloadResult.count))
    assert(#reloadResult.errors == 0, "全空白不應產生 parse error，得到 " .. #reloadResult.errors .. " 筆")
    -- 檔案「存在但空白」非「不存在」→ 不觸發空範本重生（只有 readFileCapped 回 nil 才重生）
    assert(state.writerCalls == writerBefore,
        "全空白（檔案存在）不應觸發空範本重生，得到 " .. (state.writerCalls - writerBefore) .. " 次額外寫入")
end)

-- Task 3：伺服器 init 排序 quirk 補救——範本生成前，選項語言≠生效語言時重同步 Translator。
check("server(task3): 選項語言≠生效語言 → OnServerStarted 重同步呼叫 loadFiles 恰一次", function()
    local state = newServerHarness()
    state.optionLang = "CH"     -- options.ini 的 language=CH
    state.currentLang = "EN"    -- 被 init quirk 卡死的生效語言
    state.fileContent = '[{"name":"Z1","rects":[[0,0,10,10]]}]'
    state.handlers.onServerStarted()
    assert(state.loadFilesCalls == 1,
        "語言不一致應觸發 loadFiles 恰一次，得到 " .. state.loadFilesCalls)
    assert(state.currentLang == "CH", "重同步後生效語言應為 CH，得到 " .. state.currentLang)
end)

check("server(task3): 選項語言==生效語言 → 不觸發 loadFiles", function()
    local state = newServerHarness()
    state.optionLang = "CH"
    state.currentLang = "CH"
    state.fileContent = '[{"name":"Z1","rects":[[0,0,10,10]]}]'
    state.handlers.onServerStarted()
    assert(state.loadFilesCalls == 0,
        "語言一致不應觸發 loadFiles，得到 " .. state.loadFilesCalls)
end)

check("server(task3): loadFiles 拋錯 → 補救 pcall 吞掉不炸，OnServerStarted 照常跑完", function()
    local state = newServerHarness()
    state.optionLang = "CH"
    state.currentLang = "EN"
    _G.Translator.loadFiles = function() error("boom") end
    state.fileContent = '[{"name":"Z1","rects":[[0,0,10,10]]}]'
    local ok = pcall(function() state.handlers.onServerStarted() end)
    assert(ok, "loadFiles 拋錯不應讓 OnServerStarted 崩潰")
    assert(state.handlers.onTick ~= nil, "OnServerStarted 應跑完並掛上 OnTick 輪詢")
end)

-- generateTemplate OnClientCommand：capability 閘、不覆蓋語意、pollNow 廣播（EN＝可 decode 路徑）
check("server(gen): 非 admin 的 generateTemplate 被拒（不生成、不回 generateResult）", function()
    local state = newServerHarness()
    state.fileContent = '[{"name":"Z1","rects":[[0,0,10,10]]}]'
    state.handlers.onServerStarted()
    local before = state.writerCalls
    state.sent = {}
    local nonAdmin = { getRole = function() return { hasCapability = function() return false end } end }
    state.handlers.onClientCommand("MinidoracatMiniMapZones", "generateTemplate", nonAdmin, { lang = "EN" })
    for _, call in ipairs(state.sent) do
        assert(call[3] ~= "generateResult", "非 admin 不應收到 generateResult")
    end
    assert(state.writerCalls == before, "非 admin 不應觸發任何檔案寫入，得到 "
        .. (state.writerCalls - before) .. " 次")
end)

check("server(gen): admin＋zones.json 有內容→備份+套用 zones.json＋廣播恰一次、backedUp=true", function()
    local state = newServerHarness()
    state.fileContent = '[{"name":"Z1","rects":[[0,0,10,10]]}]'  -- zones.json 已有內容
    state.handlers.onServerStarted()
    for _ = 1, 5 do state.handlers.onTick() end  -- 沖掉暖啟動廣播
    state.sent = {}
    local admin = { getRole = function() return { hasCapability = function() return true end } end }
    state.handlers.onClientCommand("MinidoracatMiniMapZones", "generateTemplate", admin, {})
    for _ = 1, 5 do state.handlers.onTick() end
    local genResult, broadcastCount = nil, 0
    for _, call in ipairs(state.sent) do
        if call[3] == "generateResult" then genResult = call[4] end
        if call[2] == "zoneData" then broadcastCount = broadcastCount + 1 end
    end
    assert(genResult and genResult.ok == true, "應回 generateResult ok=true")
    assert(genResult.path == "zones.json",
        "有內容也一律套用 zones.json，path 得到 " .. tostring(genResult.path))
    assert(genResult.backedUp == true, "有內容應先備份，backedUp 應為 true")
    assert(type(genResult.bakName) == "string" and genResult.bakName:match("^zones%..+%.bak%.json$"),
        "generateResult 應轉發時間戳 bakName，得到 " .. tostring(genResult.bakName))
    assert(broadcastCount == 1, "成功套用 zones.json 應觸發 pollNow 全體廣播恰一次，得到 " .. broadcastCount .. " 包")
    local zoneTotal = 0
    for _, call in ipairs(state.sent) do
        if call[2] == "zoneData" then zoneTotal = zoneTotal + #((call[3] or {}).zones or {}) end
    end
    assert(zoneTotal == 4, "廣播內容應為新寫入的 4 區域範本（非舊快取），得到 " .. zoneTotal)
end)

check("server(gen): admin＋zones.json 空→寫 zones.json＋pollNow 廣播、path=zones.json", function()
    local state = newServerHarness()
    state.fileContent = '[{"name":"Z1","rects":[[0,0,10,10]]}]'
    state.handlers.onServerStarted()
    for _ = 1, 5 do state.handlers.onTick() end  -- 沖掉暖啟動廣播
    state.fileContent = nil  -- 執行期 zones.json 消失 → generateTemplate 應寫 zones.json
    state.sent = {}
    local admin = { getRole = function() return { hasCapability = function() return true end } end }
    state.handlers.onClientCommand("MinidoracatMiniMapZones", "generateTemplate", admin, {})
    for _ = 1, 5 do state.handlers.onTick() end
    local genResult, broadcast = nil, false
    for _, call in ipairs(state.sent) do
        if call[3] == "generateResult" then genResult = call[4] end
        if call[2] == "zoneData" then broadcast = true end
    end
    assert(genResult and genResult.ok == true and genResult.path == "zones.json",
        "空檔應寫 zones.json，path 得到 " .. tostring(genResult and genResult.path))
    assert(genResult.backedUp == false, "空檔生成不應備份，backedUp 應為 false")
    assert(broadcast, "寫 zones.json 應觸發 pollNow 全體廣播（zoneData）")
end)

local zoneObject = '{"name":"Z","rects":[[0,0,1,1]]}'
local invalidLists = {
    '{"zones":"x"}', '{"zones":false}', '{"zones":null}', '{}', '{"zones":{}}',
    '{"zones":{"name":null}}', '{"zones":' .. zoneObject .. '}', zoneObject,
}

check("validator: Lua 物件不是陣列，直接傳入的空陣列仍可清空", function()
    local validate = MinidoracatZonesShared.validateZones
    assert(validate(goodZone()).fatal and validate({zones = goodZone()}).fatal)
    assert(not validate({}).fatal and not validate({zones = {}}).fatal)
end)

check("server: 錯誤外層保留快取且不廣播，明確空陣列可清空，再載入可恢復", function()
    local state = newServerHarness()
    state.fileContent = '[' .. zoneObject .. ']'
    state.handlers.onServerStarted()
    state.handlers.onTick()
    local player = { getRole = function() return { hasCapability = function() return true end } end }
    local function reload(raw, ok, count)
        state.fileContent = raw
        state.sent = {}
        state.handlers.onClientCommand("MinidoracatMiniMapZones", "reloadZones", player, {})
        state.handlers.onTick()
        local result, broadcasts = nil, 0
        for _, call in ipairs(state.sent) do
            if call[3] == "reloadResult" then result = call[4] end
            if call[2] == "zoneData" then
                broadcasts = broadcasts + 1
                assert(call[3].count == count, raw)
            end
        end
        assert(result and result.ok == ok and result.count == count, raw)
        assert(ok or (#result.errors > 0 and result.errors[1]:find("array")), raw)
        assert(broadcasts == (ok and 1 or 0), raw)
    end
    for _, raw in ipairs(invalidLists) do reload(raw, false, 1) end
    for _, raw in ipairs({'[]', '{"zones":[]}'}) do
        reload(raw, true, 0)
        reload('{"zones":[' .. zoneObject .. ']}', true, 1)
    end
end)

check("server: zones.json 超過檔案上限 → 保留舊快取、不清空不廣播", function()
    -- 上限筆數 × 長名稱會先撞到 maxFileBytes：整檔不載入（不是截斷），已載入的區域要留著
    local state = newServerHarness()
    state.fileContent = '[{"name":"Z1","rects":[[0,0,10,10]]}]'
    state.handlers.onServerStarted()
    for _ = 1, 5 do state.handlers.onTick() end  -- 沖掉暖啟動廣播
    local name = string.rep("N", MinidoracatZonesShared.LIMITS.maxNameBytes)
    local parts = {}
    for i = 1, MinidoracatZonesShared.LIMITS.maxZones do
        parts[i] = '{"name":"' .. name .. '","rects":[[0,0,10,10]]}'
    end
    state.fileContent = "[" .. table.concat(parts, ",\n") .. "]"
    assert(#state.fileContent > MinidoracatZonesShared.LIMITS.maxFileBytes, "測試資料要超過檔案上限")
    state.sent = {}
    local player = { getRole = function() return { hasCapability = function() return true end } end }
    state.handlers.onClientCommand("MinidoracatMiniMapZones", "reloadZones", player, {})
    for _ = 1, 5 do state.handlers.onTick() end
    local reloadResult, broadcast = nil, false
    for _, call in ipairs(state.sent) do
        if call[3] == "reloadResult" then reloadResult = call[4] end
        if call[2] == "zoneData" then broadcast = true end
    end
    assert(reloadResult and reloadResult.ok == false, "超過檔案上限應回 ok=false")
    assert(reloadResult.count == 1, "快取應保留原本 1 筆，得到 " .. tostring(reloadResult.count))
    assert(not broadcast, "超過檔案上限不應廣播 zoneData（不清空既有 client）")
end)

-- 送包佇列（fix4 原為「滿了整批淘汰」，maxZones 提高後改成不丟批次、先到先送）。
-- 依送出順序整理：order＝各 target 第一包出現的順序（廣播記成 "broadcast"），count＝各 target 包數。
local function drainServerQueue(state, ticks)
    state.sent = {}
    for _ = 1, ticks do state.handlers.onTick() end
    local order, count, last = {}, {}, {}
    for _, call in ipairs(state.sent) do
        local target, args
        if call[2] == "zoneData" then
            target, args = "broadcast", call[3]
        elseif call[3] == "zoneData" then
            target, args = call[1], call[4]
        end
        if target then
            if not count[target] then
                count[target] = 0
                order[#order + 1] = target
            end
            count[target] = count[target] + 1
            last[target] = args
        end
    end
    return order, count, last
end

-- 每 zone 64 rects 撐大 wire：n 筆約 n/10 包
local function heavyZonesJson(n)
    local rects = {}
    for r = 1, 64 do rects[r] = "[0,0,1,1]" end
    local body = '","rects":[' .. table.concat(rects, ",") .. "]}"
    local parts = {}
    for i = 1, n do parts[i] = '{"name":"Z' .. i .. body end
    return "[" .. table.concat(parts, ",") .. "]"
end

check("server(重型檔): 多人同時進場 → 廣播與每位玩家都整批收到、先到先送", function()
    -- 1000 筆、每筆 64 rects（約 665KB，檔案上限 1MB 內）：每批約 100 包。廣播入列後、送出前湧進
    -- 40 個 requestZones（共約 4,100 包）。丟掉廣播：已同步的玩家沒收到任何一包、不會補要，停在
    -- 舊區域。丟掉或不收玩家的批次：進場重送只有 12 次，排在後面的玩家會用完次數。
    local state = newServerHarness()
    state.fileContent = heavyZonesJson(1000)
    state.handlers.onServerStarted()  -- 首讀＝廣播一批入列，還沒 onTick
    local players = {}
    for p = 1, 40 do
        players[p] = { id = p }
        state.handlers.onClientCommand("MinidoracatMiniMapZones", "requestZones", players[p], {})
    end
    -- 還在排隊的玩家重送（client 每 10 秒一次；時鐘撥過 3 秒冷卻、不到輪詢間隔）：不重排、不多送
    _G.getTimestampMs = function() return 10000 end
    state.handlers.onClientCommand("MinidoracatMiniMapZones", "requestZones", players[1], {})
    local order, count, last = drainServerQueue(state, 3000)
    local tot = last.broadcast and last.broadcast.tot
    assert(tot and tot > 64, "這份檔每批要夠大才測得到，每批 " .. tostring(tot) .. " 包")
    assert(count.broadcast == tot, "廣播應整批送出，得到 " .. count.broadcast .. "/" .. tot .. " 包")
    assert(order[1] == "broadcast", "廣播先入列，應先送")
    for p = 1, 40 do
        assert(count[players[p]] == tot, "玩家 " .. p .. " 應恰好收到一整批，得到 " .. tostring(count[players[p]]) .. "/" .. tot .. " 包")
        assert(order[p + 1] == players[p], "先到先送：第 " .. p .. " 位請求的玩家應排第 " .. p .. " 個")
    end
    -- 每批共用同一份分包：佇列不設上限的前提（否則 41 批各握一份 64,000 個矩形）
    assert(last[players[1]].zones == last[players[40]].zones, "各批的 zone 資料應是同一份 table")
end)

check("server: 請求排著隊時改檔 → 廣播取代還沒開始送的請求、在送的那批送完、之後的請求拿到新內容", function()
    -- 排隊中的玩家批次各握一份舊分包；不取代的話，排隊期間每改一次檔就多留一整份。廣播送給每條
    -- 連線，排隊中的玩家會從廣播拿到新內容。
    local state = newServerHarness()
    state.fileContent = heavyZonesJson(60)  -- 約 6 包/批
    state.handlers.onServerStarted()
    drainServerQueue(state, 100)  -- 送掉開機廣播
    local players = {}
    for p = 1, 20 do
        players[p] = { id = p }
        state.handlers.onClientCommand("MinidoracatMiniMapZones", "requestZones", players[p], {})
    end
    state.sent = {}
    state.handlers.onTick()  -- 玩家 1 的批次送出前 2 包
    -- 管理員改檔並 /reloadzones
    state.fileContent = '[{"name":"NEW","rects":[[0,0,1,1]]}]'
    local admin = { getRole = function() return { hasCapability = function() return true end } end }
    state.handlers.onClientCommand("MinidoracatMiniMapZones", "reloadZones", admin, {})
    local late = { id = "late" }
    state.handlers.onClientCommand("MinidoracatMiniMapZones", "requestZones", late, {})
    local before = state.sent
    local order, count, last = drainServerQueue(state, 400)
    local first = 0
    for _, call in ipairs(before) do
        if call[1] == players[1] and call[3] == "zoneData" then first = first + 1 end
    end
    assert(first == 2 and last[players[1]] and count[players[1]] + first == last[players[1]].tot,
        "在送的玩家 1 那批應整批送完，得到 " .. first .. "+" .. tostring(count[players[1]]) .. " 包")
    for p = 2, 20 do
        assert(count[players[p]] == nil, "還沒開始送的玩家 " .. p .. " 批次應被廣播取代，卻送了 " .. tostring(count[players[p]]) .. " 包")
    end
    assert(order[1] == players[1] and order[2] == "broadcast", "廣播應緊接在送完的那批之後")
    assert(count.broadcast == 1 and MinidoracatZonesShared.unpackZone(last.broadcast.zones[1]).name == "NEW",
        "改檔的廣播應整批送出且是新內容，得到 " .. tostring(count.broadcast) .. " 包")
    assert(last.broadcast.bid > last[players[1]].bid, "廣播的 bid 要比舊批次新，client 才會以它為準")
    assert(count[late] == 1 and MinidoracatZonesShared.unpackZone(last[late].zones[1]).name == "NEW",
        "改檔後才請求的玩家應拿到新內容，得到 " .. tostring(count[late]) .. " 包")
end)

check("server: 連續改檔 → 還沒開始送的舊廣播被新的取代、已送出幾包的舊廣播整批送完", function()
    local state = newServerHarness()
    local admin = { getRole = function() return { hasCapability = function() return true end } end }
    local function reload(name)
        state.fileContent = heavyZonesJson(60):gsub('"Z1"', '"' .. name .. '"', 1)
        state.handlers.onClientCommand("MinidoracatMiniMapZones", "reloadZones", admin, {})
    end
    -- 依送出順序列出廣播批次（以第一包的第一個區域名稱辨認內容），並確認每批整批送完
    local function sentBroadcasts()
        local perBid, batches = {}, {}
        for _, call in ipairs(state.sent) do
            if call[2] == "zoneData" then
                local a = call[3]
                perBid[a.bid] = (perBid[a.bid] or 0) + 1
                if a.seq == 1 then
                    batches[#batches + 1] = { bid = a.bid, tot = a.tot, name = MinidoracatZonesShared.unpackZone(a.zones[1]).name }
                end
            end
        end
        for _, b in ipairs(batches) do
            assert(b.tot > 2 and perBid[b.bid] == b.tot, "廣播 " .. b.name .. " 應整批送完，得到 " .. perBid[b.bid] .. "/" .. b.tot .. " 包")
        end
        return batches
    end
    -- (1) 開機廣播 A 還沒送 → 改檔 B：只送 B
    state.fileContent = heavyZonesJson(60)  -- 約 6 包/批
    state.handlers.onServerStarted()
    reload("B")
    drainServerQueue(state, 100)
    local batches = sentBroadcasts()
    assert(#batches == 1 and batches[1].name == "B", "還沒開始送的舊廣播應被取代，只送 B，得到 " .. #batches .. " 批")
    -- (2) 廣播 C 送出前 2 包 → 改檔 D → 再改檔 E：C 送完，D 被 E 取代
    reload("C")
    state.sent = {}
    state.handlers.onTick()
    reload("D")
    reload("E")
    for _ = 1, 100 do state.handlers.onTick() end
    batches = sentBroadcasts()
    assert(#batches == 2 and batches[1].name == "C" and batches[2].name == "E",
        "應依序送出 C、E 兩批，得到 " .. #batches .. " 批")
end)

-------------------------------------------------------------------------------
-- Section C: client 版本守衛（fix2）＋ STALE 逾時重請求（fix4）
-- client 檔呼叫主 MOD API（MinidoracatMiniMapAPI.*）與 PZ 引擎 globals；每個 check 各自
-- 用 newClientHarness 取得獨立 stub。放 server 段之後，client 的全域 stub 不污染 server 測試。
-------------------------------------------------------------------------------
local clientDir = repoRoot ..
    "/MOD/MinidoracatMiniMapZonesFor42/Contents/mods/MinidoracatMiniMapZonesFor42/42/media/lua/client"

-- opts: { noProvider, noAction, apiVersion(預設1；false＝非數字型別案例), isSP }。
-- 預設＝完整 zone API＋MP。
local function newClientHarness(opts)
    opts = opts or {}
    local state = { providerRegistered = false, actionRegistered = false,
                    handlers = {}, sent = {}, nowMs = 0 }
    -- 不用 `or 1`：apiVersion=false（型別錯案例）會被 or 換成 1
    local apiVersion = opts.apiVersion
    if apiVersion == nil then apiVersion = 1 end
    local api = { zoneApiVersion = apiVersion }
    if not opts.noProvider then
        api.registerZoneProvider = function(owner, fn)
            state.providerRegistered = true
            state.providerFn = fn -- 供案例斷言 serverZones 套用（provider 恆回快取參照）
        end
    end
    if not opts.noAction then api.registerZoneAction = function() state.actionRegistered = true end end
    _G.MinidoracatMiniMapAPI = api
    _G.Events = {
        OnServerCommand = { Add = function(fn) state.handlers.onServerCommand = fn end },
        OnTick = { Add = function(fn) state.handlers.onTick = fn end },
        EveryOneMinute = { Add = function(fn) state.handlers.everyMinute = fn end },
        OnGameStart = { Add = function(fn) state.handlers.onGameStart = fn end },
    }
    -- 引擎 globals（僅 handler 執行期用到；載入時守衛/註冊不觸及）
    state.player = { id = "P" }
    _G.getPlayer = function() return state.player end
    _G.sendClientCommand = function(...) state.sent[#state.sent + 1] = { ... } end
    _G.getTimestampMs = function() return state.nowMs end
    _G.getFileSeparator = function() return "/" end
    _G.getText = function() return "txt" end
    _G.ISChat = nil
    _G.HaloTextHelper = nil
    _G.luautils = { stringStarts = function() return false end }
    -- spFallbackActive = not isClient() and not isServer()；isSP=true → SP fallback
    _G.isClient = function() return not opts.isSP end
    _G.isServer = function() return false end
    dofile(clientDir .. "/MinidoracatMiniMapZonesClient.lua")
    return state
end

local oldZone = '{"zones":[{"name":"RC4Probe","rects":[[3000,4000,3020,4020]]}]}'
local newZone = '{"zones":[{"name":"RC4Probe","rects":[[1000,2000,1020,2020]]}]}'

check("RC4: SP 讀舊不搬，新檔優先，遮蔽、不可讀及損毀保留快取；明確清空與刪新回讀", function()
    local old = { [P_CANON] = oldZone, [P_MARKER] = "", [P_LEGACY] = newZone }
    local disk = newGenHarness(nil, false, false, { oldRoot = old, noMarker = true })
    local sp = newClientHarness({ isSP = true })
    sp.handlers.onGameStart()
    assert(sp.providerFn()[1].rects[1].x1 == 3000 and #disk.writes == 0)
    local function poll(text)
        disk.files[P_CANON] = text
        sp.nowMs = sp.nowMs + 61000
        sp.handlers.onTick()
        return sp.providerFn()
    end
    local valid = poll(newZone)
    assert(valid[1].rects[1].x1 == 1000)
    assert(poll("") == valid and poll(" ") == valid and poll("{") == valid)
    disk.opts.canonUnreadable = true
    assert(poll(oldZone) == valid)
    disk.opts.canonUnreadable = false
    assert(#poll('{"zones":[]}') == 0)
    assert(poll(nil)[1].rects[1].x1 == 3000 and #disk.writes == 0)
end)

check("RC4: 舊檔生成先備份到新根，重開兩次不動舊檔也不覆蓋同名備份", function()
    local old = { [P_CANON] = oldZone, [P_MARKER] = "handled" }
    local disk = newGenHarness(nil, false, false, { oldRoot = old, noMarker = true })
    local shared = MinidoracatZonesShared
    local gen = shared.generateTemplateForLanguage(nil)
    assert(gen.ok and gen.backedUp and old[P_CANON] == oldZone)
    local bak = "MinidoracatMiniMapZones/" .. gen.bakName
    assert(disk.files[bak] == oldZone and disk.files[P_MARKER] == nil)
    for _ = 1, 2 do
        shared._migrateSessionResult = nil
        assert(shared.ensureZonesTemplate())
        assert(shared.validateZones(MinidoracatZonesJson.decode(shared.readZonesForPoll())).count == 4)
    end
    assert(not shared.generateTemplateForLanguage(nil).ok and disk.files[bak] == oldZone)
    assert(#disk.writes == 2 and old[P_CANON] == oldZone)
end)

check("RC4: 雙根空檔或位置未知時，範本與生成不能遮掉舊資料；單根空白照常修復", function()
    for _, unknown in ipairs({ false, true }) do
        local disk = newGenHarness("", false, false, {
            oldRoot = unknown and {} or { [P_CANON] = oldZone }, unknownRoot = unknown,
        })
        assert(not MinidoracatZonesShared.ensureZonesTemplate())
        assert(not MinidoracatZonesShared.generateTemplateForLanguage(nil).ok)
        assert(#disk.writes == 0 and disk.files[P_CANON] == "")
    end
    local disk = newGenHarness("", false, false, { oldRoot = {} })
    assert(MinidoracatZonesShared.ensureZonesTemplate())
    assert(MinidoracatZonesShared.validateZones(MinidoracatZonesJson.decode(disk.files[P_CANON])).count == 4)
end)

check("42.23: 舊 TXT 不是合法 JSON 時不搬、不補 marker，重開仍不動（新根與舊根各一次）", function()
    for _, inOld in ipairs({ false, true }) do
        local old = inOld and { [P_LEGACY] = "not json {" } or nil
        local disk = newGenHarness(nil, false, false, { oldRoot = old, noMarker = true,
            legacy = not inOld and "not json {" or nil })
        for _ = 1, 2 do
            MinidoracatZonesShared._migrateSessionResult = nil
            assert(MinidoracatZonesShared.migrateLegacyZones() == false)
            assert(not MinidoracatZonesShared.ensureZonesTemplate())
        end
        assert(#disk.writes == 0 and not disk.files[P_MARKER])
        assert((inOld and old[P_LEGACY] or disk.files[P_LEGACY]) == "not json {")
    end
end)

check("42.23: 有內容但位置未知或與讀取結果不符時，生成不備份也不覆寫", function()
    for _, case in ipairs({ { unknownRoot = true }, { missingRoot = true } }) do
        local disk = newGenHarness(newZone, false, false, { oldRoot = {}, unknownRoot = case.unknownRoot })
        if case.missingRoot then _G.fileExists = function() return false end end
        assert(not MinidoracatZonesShared.generateTemplateForLanguage(nil).ok)
        assert(#disk.writes == 0 and disk.files[P_CANON] == newZone)
    end
end)

check("42.23: TXT 或 JSON 單獨位置未知時，遷移不補 marker、不寫檔", function()
    -- 無 TXT 但 TXT 位置未知：不能當「沒有舊檔」結案
    local disk = newGenHarness(nil, false, false, { oldRoot = {}, noMarker = true, unknownPaths = { [P_LEGACY] = 1 } })
    assert(MinidoracatZonesShared.migrateLegacyZones() == false and #disk.writes == 0)
    -- 舊根有 TXT，但 JSON 位置未知：不能把 TXT 搬進去
    disk = newGenHarness(nil, false, false, {
        oldRoot = { [P_LEGACY] = oldZone }, noMarker = true, unknownPaths = { [P_CANON] = 1 } })
    assert(MinidoracatZonesShared.migrateLegacyZones() == false and #disk.writes == 0)
end)

check("42.23: 臨寫前位置變成未知，遷移與生成都不寫正典", function()
    -- 遷移：JSON 或 TXT 第一次查得到位置，臨寫前重查變未知（內容仍相同）；兩者分開測，
    -- 否則 `or` 在 JSON 那項短路，拿掉 TXT 重查也不會紅。
    local disk
    for _, rel in ipairs({ P_CANON, P_LEGACY }) do
        disk = newGenHarness(nil, false, false, {
            oldRoot = { [P_LEGACY] = oldZone }, noMarker = true, unknownPaths = { [rel] = 2 } })
        assert(MinidoracatZonesShared.migrateLegacyZones() == false, rel)
        assert(#writesTo(disk, P_CANON) == 0 and not disk.files[P_MARKER], rel)
        assert(disk.probes[rel] == 2, rel)  -- 真的走到臨寫前重查，不是在第一次檢查就退
    end
    -- 生成：備份可先寫，臨寫前位置變未知就不得覆寫正典
    disk = newGenHarness(newZone, false, false, { oldRoot = {}, unknownPaths = { [P_CANON] = 2 } })
    local gen = MinidoracatZonesShared.generateTemplateForLanguage(nil)
    assert(not gen.ok and #writesTo(disk, P_CANON) == 0 and disk.files[P_CANON] == newZone)
    assert(gen.backedUp and gen.bakName and disk.probes[P_CANON] == 2)
end)

check("42.23: 生成半寫後舊根已不在，不刪新根的檔（避免兩根都空）", function()
    local old = { [P_CANON] = oldZone }
    local disk = newGenHarness(nil, false, false, { oldRoot = old, canonCorrupt = true, dropOldCanonOnClose = true })
    assert(not MinidoracatZonesShared.generateTemplateForLanguage(nil).ok)
    -- 新根要留著非空的半寫前綴（輪詢保留快取），不能被一般清空分支改成空檔（會當空集套用）
    assert(old[P_CANON] == nil and #writesTo(disk, P_CANON) == 1)
    assert(disk.files[P_CANON] and disk.files[P_CANON] ~= "")
end)

check("static(storage-only): MOD Lua 不呼叫 42.22 舊讀寫 API", function()
    local files = { sharedDir .. "/MinidoracatZonesShared.lua", sharedDir .. "/MinidoracatZonesJson.lua",
        serverDir .. "/MinidoracatMiniMapZonesServer.lua",
        repoRoot .. "/MOD/MinidoracatMiniMapZonesFor42/Contents/mods/MinidoracatMiniMapZonesFor42/42/media/lua/client/MinidoracatMiniMapZonesClient.lua" }
    for _, file in ipairs(files) do
        local n = 0
        for line in io.lines(file) do
            n = n + 1
            local code = line:gsub("%-%-.*$", "")
            for _, api in ipairs({ "getFileReader", "getFileWriter", "cacheFileExists" }) do
                -- 不要求後接 `(`：`pcall(cacheFileExists, …)` 或區域別名也算回頭路
                assert(not code:find("%f[%w_]" .. api .. "%f[^%w_]"), file .. ":" .. n .. " 用到舊 API " .. api)
            end
        end
    end
end)

check("RC4: 雙根 TXT 或來源未知不得結案，排除空白遮蔽後能從舊檔遷移", function()
    local old = { [P_LEGACY] = oldZone }
    for _,txt in ipairs({ "", "  ", newZone }) do
        local disk = newGenHarness(nil, false, false, { oldRoot = old, noMarker = true, legacy = txt })
        for i = 1, 2 do
            MinidoracatZonesShared._migrateSessionResult = nil
            assert(not MinidoracatZonesShared.ensureZonesTemplate() and #disk.writes == 0)
        end
        disk.files[P_LEGACY] = nil
        disk.opts.unknownRoot = true
        MinidoracatZonesShared._migrateSessionResult = nil
        assert(not MinidoracatZonesShared.ensureZonesTemplate() and #disk.writes == 0)
        disk.opts.unknownRoot = false
        MinidoracatZonesShared._migrateSessionResult = nil
        assert(MinidoracatZonesShared.ensureZonesTemplate() and disk.files[P_CANON] == oldZone)
    end
end)

check("RC4: 只有舊 TXT，首次搬運半寫清空後不用備份也能恢復，再重開不重寫", function()
    local old = { [P_LEGACY] = oldZone }
    local disk = newGenHarness(nil, false, false, { oldRoot = old, noMarker = true, canonCorrupt = true })
    assert(not MinidoracatZonesShared.ensureZonesTemplate())
    assert(disk.files[P_CANON] == "" and not disk.files[P_PREBAK] and not disk.files[P_MARKER])
    disk.opts.canonCorrupt = false
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate())
    assert(disk.files[P_CANON] == oldZone and disk.files[P_MARKER] and not disk.files[P_PREBAK])
    local n = #disk.writes
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate() and #disk.writes == n and old[P_LEGACY] == oldZone)
end)

check("遷移關檔時外部換入新資料，讀回不符不得清空或結案", function()
    for _,external in ipairs({ newZone, "{changed" }) do
        local disk = newGenHarness(nil, false, false, { noMarker = true, legacy = oldZone, replaceOnClose = external })
        assert(not MinidoracatZonesShared.ensureZonesTemplate())
        assert(disk.files[P_CANON] == external and #writesTo(disk, P_CANON) == 1 and not disk.files[P_MARKER])
    end
end)

check("RC4: 無 V2 跨根 TXT 不覆蓋 JSON，同根遷移半寫後可憑原備份重試", function()
    local old = { [P_LEGACY] = oldZone }
    local disk = newGenHarness(newZone, false, false, { oldRoot = old, noMarker = true })
    assert(not MinidoracatZonesShared.ensureZonesTemplate() and #disk.writes == 0)
    old[P_CANON] = newZone
    disk = newGenHarness(nil, false, false, { oldRoot = old, noMarker = true, canonCorrupt = true })
    assert(not MinidoracatZonesShared.ensureZonesTemplate())
    assert(disk.files[P_CANON] == nil and disk.files[P_PREBAK] == newZone and not disk.files[P_MARKER])
    disk.opts.canonCorrupt = false
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate())
    assert(disk.files[P_CANON] == oldZone and disk.files[P_MARKER] and old[P_CANON] == newZone)
    assert(#writesTo(disk, P_PREBAK) == 1)
end)

check("RC4: 升版前已備份或舊 JSON 原為空白，搬運中斷後仍能重試", function()
    for _, original in ipairs({ "", newZone }) do
        local old = { [P_LEGACY] = oldZone, [P_CANON] = original }
        if original ~= "" then old[P_PREBAK] = original end
        local disk = newGenHarness(nil, false, false, { oldRoot = old, noMarker = true, canonCorrupt = true })
        assert(not MinidoracatZonesShared.ensureZonesTemplate())
        assert(not disk.files[P_CANON] and old[P_CANON] == original and not disk.files[P_MARKER])
        -- 已有收據時，即便上一次清理只清空、沒有移除新根，也應能收斂。
        if old[P_PREBAK] then disk.files[P_CANON] = "" end
        disk.opts.canonCorrupt = false
        MinidoracatZonesShared._migrateSessionResult = nil
        assert(MinidoracatZonesShared.ensureZonesTemplate() and disk.files[P_CANON] == oldZone)
        assert(disk.files[P_MARKER] and not disk.files[P_PREBAK] and old[P_CANON] == original)
    end
end)

check("RC4: 搬運已落地但 marker 失敗，後續外部編輯不回滾，只補 marker", function()
    local old = { [P_LEGACY] = oldZone, [P_CANON] = newZone }
    local disk = newGenHarness(nil, false, false, { oldRoot = old, noMarker = true, markerFails = true })
    assert(not MinidoracatZonesShared.ensureZonesTemplate() and disk.files[P_CANON] == oldZone)
    disk.files[P_CANON] = '{"zones":[]}'
    disk.opts.markerFails = false
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(MinidoracatZonesShared.ensureZonesTemplate() and disk.files[P_MARKER])
    assert(disk.files[P_CANON] == '{"zones":[]}' and disk.files[P_PREBAK] == newZone and old[P_CANON] == newZone)
end)

check("RC4: 生成失敗只回復本次建立的半寫檔，保留原檔尾端空行與外部換入的檔案", function()
    local source = oldZone .. "\n\n"
    local old = { [P_CANON] = source }
    local disk = newGenHarness(nil, false, false, { oldRoot = old, canonCorrupt = true })
    local result = MinidoracatZonesShared.generateTemplateForLanguage(nil)
    assert(not result.ok and result.backedUp and disk.files["MinidoracatMiniMapZones/" .. result.bakName] == source)
    assert(disk.files[P_CANON] == nil and old[P_CANON] == source)
    disk = newGenHarness(nil, false, false, { oldRoot = old, replaceOnClose = newZone })
    assert(not MinidoracatZonesShared.generateTemplateForLanguage(nil).ok and disk.files[P_CANON] == newZone)
    disk = newGenHarness(nil, false, false, { oldRoot = old, canonCorrupt = true, deleteFails = true })
    assert(not MinidoracatZonesShared.generateTemplateForLanguage(nil).ok)
    assert(disk.files[P_CANON] and old[P_CANON] == source)
end)

check("IO: exists 無回傳或非布林、readLine 中途無回傳，都不得覆寫", function()
    local disk = newGenHarness(oldZone, false, false, { canonUnreadable = true })
    local exists = cacheFileExists
    for _, probe in ipairs({ function() end, function() return nil end, function() return 0 end }) do
        _G.cacheFileExists = function(path)
            if path == P_CANON then return probe() end
            return exists(path)
        end
        assert(not MinidoracatZonesShared.ensureZonesTemplate())
    end
    _G.cacheFileExists = exists
    _G.getFileReader = function()
        local first = true
        return { readLine = function() if first then first = false; return " " end end, close = function() end }
    end
    assert(not MinidoracatZonesShared.generateTemplateForLanguage(nil).ok)
    assert(disk.files[P_CANON] == oldZone and #disk.writes == 0)
end)

check("IO: 備份 writer 第一次回 nil 不得再開來清空，marker 例外不清掉已搬內容", function()
    local disk = newGenHarness(newZone, false, false, { noMarker = true, legacy = oldZone })
    local write = getFileWriter
    local attempts = 0
    _G.getFileWriter = function(path, ...)
        if path == P_PREBAK then
            attempts = attempts + 1
            if attempts == 1 then return nil end
        end
        if path == P_MARKER then error("marker IO") end
        return write(path, ...)
    end
    assert(not MinidoracatZonesShared.ensureZonesTemplate())
    assert(attempts == 1 and not disk.files[P_PREBAK] and disk.files[P_CANON] == newZone)
    MinidoracatZonesShared._migrateSessionResult = nil
    assert(not MinidoracatZonesShared.ensureZonesTemplate())
    assert(disk.files[P_CANON] == oldZone and disk.files[P_PREBAK] == newZone)
end)

check("server: 缺檔重生寫成空檔，兩次 reload 均失敗且不廣播；外部補回後恢復", function()
    local state = newServerHarness()
    state.fileContent = oldZone
    state.handlers.onServerStarted()
    state.handlers.onTick()
    local admin = { getRole = function() return { hasCapability = function() return true end } end }
    local function reload()
        state.sent = {}
        state.handlers.onClientCommand("MinidoracatMiniMapZones", "reloadZones", admin, {})
        state.handlers.onTick()
        return state.sent[1][4]
    end
    state.fileContent = nil
    local writer = getFileWriter
    _G.getFileWriter = function(...)
        local w = writer(...)
        w.write = function() end
        return w
    end
    for i = 1, 2 do
        local result = reload()
        assert(state.fileContent == "" and not result.ok and result.count == 1 and #state.sent == 1)
    end
    state.fileContent = newZone
    assert(reload().ok and MinidoracatZonesShared.unpackZone(state.sent[2][3].zones[1]).rects[1].x1 == 1000)
end)

check("RC4: 單機缺檔重生只寫出空檔，保留快取到外部補回", function()
    local disk = newGenHarness(oldZone, false, false, { oldRoot = {} })
    local sp = newClientHarness({ isSP = true })
    sp.handlers.onGameStart()
    local cached = sp.providerFn()
    assert(cached[1].rects[1].x1 == 3000)
    disk.files[P_CANON] = nil
    local storage = getModStorage()
    local writer = storage.writer
    storage.writer = function(...)
        local w = writer(...)
        w.write = function() end
        return w
    end
    local function poll()
        sp.nowMs = sp.nowMs + 61000
        sp.handlers.onTick()
        return sp.providerFn()
    end
    assert(poll() == cached and disk.files[P_CANON] == "" and poll() == cached)
    disk.files[P_CANON] = newZone
    assert(poll()[1].rects[1].x1 == 1000)
end)

check("server: reader 暫時失敗不廣播空集；缺檔重生前外部補回，直接採新座標", function()
    local state = newServerHarness()
    state.fileContent = oldZone
    state.handlers.onServerStarted()
    state.handlers.onTick()
    state.sent = {}
    local read = getFileReader
    local admin = { getRole = function() return { hasCapability = function() return true end } end }
    local function reload()
        state.handlers.onClientCommand("MinidoracatMiniMapZones", "reloadZones", admin, {})
        state.handlers.onTick()
    end
    _G.getFileReader = function() return nil end
    reload()
    local result = state.sent[1][4]
    assert(not result.ok and result.count == 1 and #state.sent == 1 and state.writerCalls == 0)
    state.fileContent, state.sent = nil, {}
    local first = true
    _G.getFileReader = function(path, ...)
        if first then first = false; return nil end
        state.fileContent = newZone
        return read(path, ...)
    end
    reload()
    local packet = state.sent[2][3]
    assert(state.sent[1][4].ok and state.writerCalls == 0 and packet.count == 1)
    assert(MinidoracatZonesShared.unpackZone(packet.zones[1]).rects[1].x1 == 1000)
end)

check("SP: 錯誤外層不換快取，明確空陣列清空，正常檔可恢復", function()
    local io = newGenHarness('[' .. zoneObject .. ']')
    local state = newClientHarness({isSP = true})
    state.handlers.onGameStart()
    local initial = state.providerFn()
    assert(#initial == 1 and initial[1].name == "Z")
    local function poll(raw)
        io.files[P_CANON] = raw
        state.nowMs = state.nowMs + 61000
        state.handlers.onTick()
        return state.providerFn()
    end
    for _, raw in ipairs(invalidLists) do assert(poll(raw) == initial, raw) end
    for _, raw in ipairs({'[]', '{"zones":[]}'}) do
        assert(#poll(raw) == 0, raw)
        assert(poll('{"zones":[' .. zoneObject .. ']}')[1].name == "Z")
    end
end)

check("client(fix2): 完整 zone API（provider＋action＋zoneApiVersion>=1）→ 註冊 provider＋action", function()
    local state = newClientHarness()
    assert(state.providerRegistered, "完整 API 應註冊 provider")
    assert(state.actionRegistered, "完整 API 應註冊 action")
    assert(state.handlers.onGameStart ~= nil, "應掛上 OnGameStart 事件")
end)

check("client(fix2): 缺 registerZoneAction → C1 守衛降級，不註冊 provider/action", function()
    local state = newClientHarness({ noAction = true })
    assert(not state.providerRegistered, "zone API 不完整應降級不註冊 provider")
    assert(not state.actionRegistered, "降級不應註冊 action")
    assert(state.handlers.onGameStart == nil, "降級應早退，不掛任何事件")
end)

check("client: zoneApiVersion 高於所需（additive 升版）→ 仍正常註冊，不得安靜停用", function()
    local state = newClientHarness({ apiVersion = 2 })
    assert(state.providerRegistered, "zoneApiVersion 2 >= 1 應照常註冊 provider")
    assert(state.actionRegistered, "zoneApiVersion 2 >= 1 應照常註冊 action")
    assert(state.handlers.onGameStart ~= nil, "不應早退")
end)

check("client: zoneApiVersion 低於所需 → 守衛降級不註冊", function()
    local state = newClientHarness({ apiVersion = 0 })
    assert(not state.providerRegistered, "zoneApiVersion 0 < 1 應降級")
    assert(state.handlers.onGameStart == nil, "降級應早退")
end)

check("client: zoneApiVersion 非數字（缺欄位/型別錯）→ 守衛降級，不得比較拋錯", function()
    local state = newClientHarness({ apiVersion = false })
    assert(not state.providerRegistered, "無版本欄位應降級")
    assert(state.handlers.onGameStart == nil, "降級應早退")
end)

local function packet(state, bid, seq, tot, name)
    local zone = MinidoracatZonesShared.validateZones({ { name = name, rects = { { 0, 0, 1, 1 } } } }).zones[1]
    state.handlers.onServerCommand("MinidoracatMiniMapZones", "zoneData",
        { bid = bid, seq = seq, tot = tot, count = 1, zones = { MinidoracatZonesShared.packZone(zone) } })
end

check("client: 進場只收到廣播尾包仍重試；亂序收齊才套用，重複與舊批不倒退", function()
    local s = newClientHarness()
    s.handlers.onGameStart()
    s.player.getOnlineID = function() return 7 end
    packet(s, 1, 2, 2, "tail")
    local function tick(ms, sent)
        s.nowMs = ms
        s.handlers.onTick()
        assert(#s.sent == sent, "requestZones at " .. ms .. ": " .. #s.sent)
    end
    tick(1000, 1)
    assert(s.sent[1][3] == "requestZones")
    packet(s, 2, 2, 2, "second")
    packet(s, 2, 2, 2, "duplicate")
    tick(10999, 1)
    tick(11000, 2)
    assert(#s.providerFn() == 0)
    packet(s, 2, 1, 2, "first")
    local applied = s.providerFn()
    assert(#applied == 2 and applied[1].name == "first" and applied[2].name == "second")
    packet(s, 1, 1, 1, "old")
    packet(s, 2, 1, 1, "replay")
    tick(21000, 2)
    tick(71000, 2)
    s.handlers.everyMinute()
    assert(s.providerFn() == applied and #s.sent == 2)
end)

check("client: 假空集、缺項、解包失敗與矛盾的總包數都不能結束進場重試", function()
    local s = newClientHarness()
    s.handlers.onGameStart()
    s.player.getOnlineID = function() return 7 end
    local before = s.providerFn()
    local function receive(count, zones)
        s.handlers.onServerCommand("MinidoracatMiniMapZones", "zoneData",
            { bid = 3, seq = 1, tot = 1, count = count, zones = zones })
        assert(s.providerFn() == before)
    end
    receive(0, nil)
    receive(nil, {})
    receive(1, {})
    receive(0, {{}})
    receive(1, {{}})
    receive(1, {{[MinidoracatZonesShared.FIELD.rects] = "bad"}})
    receive(MinidoracatZonesShared.LIMITS.maxZones + 1, {})
    packet(s, 1 / 0, 1, 1, "bad")
    packet(s, 0.5, 1, 1, "bad")
    packet(s, 3, 2, 2, "end")
    packet(s, 3, 1, 1, "inconsistent")
    s.handlers.onServerCommand("MinidoracatMiniMapZones", "zoneData",
        { bid = 3, seq = 1, tot = 2, count = 0, zones = {} })
    s.handlers.onServerCommand("MinidoracatMiniMapZones", "zoneData",
        { bid = 3, seq = 1, tot = 2, count = MinidoracatZonesShared.LIMITS.maxZones + 1 })
    s.handlers.onServerCommand("MinidoracatMiniMapZones", "zoneData",
        { bid = 3, seq = 1, tot = 2, count = MinidoracatZonesShared.LIMITS.maxZones, zones = {} })
    s.handlers.onTick()
    assert(s.providerFn() == before and #s.sent == 1)
    packet(s, 3, 1, 2, "start")
    assert(#s.providerFn() == 2 and s.providerFn()[1].name == "start")
end)

check("client: 首批未齊時逾時清理不與進場重試重複索取", function()
    local s = newClientHarness()
    s.handlers.onGameStart()
    s.player.getOnlineID = function() return 7 end
    packet(s, 1, 2, 2, "tail")
    s.handlers.onTick()
    assert(#s.sent == 1)
    s.nowMs = 61000
    s.handlers.everyMinute()
    s.handlers.onTick()
    assert(#s.sent == 2)
end)

check("client(fix4): MP 逾時批次丟棄後補發 requestZones，冷卻窗內不重發", function()
    local state = newClientHarness()  -- MP
    state.nowMs = 0
    state.handlers.onGameStart()  -- 修正5 起 MP 分支不直接送（進場請求交 OnTick 重送迴圈）
    state.sent = {}
    packet(state, 4, 1, 1, "initial")
    packet(state, 5, 1, 2, "partial")
    state.nowMs = 100000  -- > STALE_MS(60000)
    state.handlers.everyMinute()  -- 逾時丟棄 + 補發（lastStaleRequestMs 0→100000）
    local req1 = 0
    for _, call in ipairs(state.sent) do
        if call[3] == "requestZones" then req1 = req1 + 1 end
    end
    assert(req1 == 1, "逾時丟棄後應補發一次 requestZones，得到 " .. req1)
    -- 冷卻：批次2 回溯 ts=40000，於上次補發後僅 5s（<10s 冷卻）觸發逾時 → 不應重發
    state.nowMs = 40000
    packet(state, 6, 1, 2, "partial")
    state.sent = {}
    state.nowMs = 105000  -- 批次2 逾時(65s)，但距上次補發僅 5s < 冷卻 10s
    state.handlers.everyMinute()
    local req2 = 0
    for _, call in ipairs(state.sent) do
        if call[3] == "requestZones" then req2 = req2 + 1 end
    end
    assert(req2 == 0, "冷卻窗內(<10s)不應重發 requestZones，得到 " .. req2)
end)

check("client(fix5): MP 進場請求等 onlineID 就緒＋節流重送，套用完整空集即停", function()
    local state = newClientHarness()  -- MP
    state.nowMs = 0
    state.handlers.onGameStart()
    -- 缺 bid/seq/tot 不算完成。
    state.handlers.onServerCommand("MinidoracatMiniMapZones", "zoneData", { junk = true })
    assert(#state.sent == 0, "OnGameStart 不應直接送 requestZones（連線未就緒窗口），得 " .. #state.sent)
    -- 未就緒（player 無 getOnlineID 方法 → pcall 失敗＝未就緒）：不送
    state.handlers.onTick()
    assert(#state.sent == 0, "onlineID 未就緒不應送出")
    -- onlineID = -1（連線未指派）：仍不送
    state.player.getOnlineID = function() return -1 end
    state.nowMs = 2000
    state.handlers.onTick()
    assert(#state.sent == 0, "onlineID=-1 不應送出")
    -- 就緒：送出第一發
    state.player.getOnlineID = function() return 7 end
    state.nowMs = 4000
    state.handlers.onTick()
    assert(#state.sent == 1 and state.sent[1][3] == "requestZones",
        "就緒後應送 requestZones，得 " .. #state.sent)
    -- 重試間隔（10s）內不重送
    state.nowMs = 9000
    state.handlers.onTick()
    assert(#state.sent == 1, "重試間隔內不應重送")
    -- 超過重試間隔：第二發
    state.nowMs = 15000
    state.handlers.onTick()
    assert(#state.sent == 2, "超過重試間隔應重送，得 " .. #state.sent)
    local before = state.providerFn()
    state.handlers.onServerCommand("MinidoracatMiniMapZones", "zoneData",
        { bid = 1, seq = 1, tot = 1, count = 0, zones = {} })
    assert(state.providerFn() ~= before and #state.providerFn() == 0)
    state.nowMs = 60000
    state.handlers.onTick()
    assert(#state.sent == 2, "收到 zoneData 後不應再重送，得 " .. #state.sent)
end)

check("client(fix5): server 無回應時送滿上限即放棄，不無限重送", function()
    local state = newClientHarness()
    state.player.getOnlineID = function() return 7 end
    state.nowMs = 0
    state.handlers.onGameStart()
    for i = 1, 40 do
        state.nowMs = i * 11000  -- 每輪都超過重試間隔
        state.handlers.onTick()
    end
    local reqs = 0
    for _, call in ipairs(state.sent) do
        if call[3] == "requestZones" then reqs = reqs + 1 end
    end
    assert(reqs == 12, "應恰送滿上限 12 次後放棄，得 " .. reqs)
    -- 進場重試已結束，之後收到的新殘包須由 STALE 補要。
    packet(state, 1, 2, 2, "tail")
    state.nowMs = state.nowMs + 61000
    state.handlers.everyMinute()
    assert(#state.sent == 13 and state.sent[13][3] == "requestZones")
end)

check("client(fix5): 同 process 重登（OnGameStart 重入）重置批號，重試迴圈重新啟動", function()
    local state = newClientHarness()
    state.player.getOnlineID = function() return 7 end
    state.nowMs = 0
    state.handlers.onGameStart()
    state.nowMs = 1000
    state.handlers.onTick()
    state.handlers.onServerCommand("MinidoracatMiniMapZones", "zoneData",
        { bid = 5, seq = 1, tot = 1, count = 0, zones = {} }) -- 前場套用 bid=5
    -- 重登：Lua 不重載，不能沿用前場的批號與重試狀態。
    state.sent = {}
    state.handlers.onGameStart()
    state.nowMs = 5000
    state.handlers.onTick()
    local reqs = 0
    for _, call in ipairs(state.sent) do
        if call[3] == "requestZones" then reqs = reqs + 1 end
    end
    assert(reqs == 1, "重登後重試迴圈應重新啟動並送出請求，得 " .. reqs)
    -- server 重啟過：以 provider 參照變化證明重登後低 bid 仍可套用。
    local before = state.providerFn()
    state.handlers.onServerCommand("MinidoracatMiniMapZones", "zoneData",
        { bid = 1, seq = 1, tot = 1, count = 0, zones = {} })
    assert(state.providerFn() ~= before,
        "重登後 server 重啟的低 bid 全量應被套用（lastAppliedBid 未歸零＝被判 stale）")
end)

check("client: 下一批的前幾包比這批最後一包先到 → 這批套用後下一批照樣集滿套用", function()
    -- server 送完一批緊接著送下一批（在送的批次後面接新廣播）；ClientCommand 無序，下一批的包可能先到
    local state = newClientHarness()
    state.handlers.onGameStart()
    packet(state, 6, 1, 2, "older")  -- 較舊、沒送完的批次（之後被 bid 7 取代）
    packet(state, 7, 1, 2, "old")
    packet(state, 8, 1, 2, "new")  -- 下一批的第 1 包先到
    packet(state, 7, 2, 2, "old")  -- 這批集滿套用
    assert(state.providerFn()[1].name == "old", "bid 7 應先套用")
    packet(state, 8, 2, 2, "new")
    local zones = state.providerFn()
    assert(#zones == 2 and zones[1].name == "new", "bid 8 應集滿套用（先到的第 1 包不能被清掉）")
    -- 套用時要清掉 bid ≤ 本批的批次（bid 6 已被取代；bid 8 自己也要移出）；留著的話 STALE 逾時會補要一整批全量
    state.sent = {}
    state.nowMs = (state.nowMs or 0) + 100000
    state.handlers.everyMinute()
    for _, call in ipairs(state.sent) do
        assert(call[3] ~= "requestZones", "已套用較新的全量，不應因舊的未完成批次逾時而補要")
    end
end)

-- count 筆經真 server（讀檔→驗證→分包→送包佇列）→ 真 client（倒序收包重組）。
-- 回傳 server 送出的 zoneData 包與 client provider 拿到的 zone 陣列。
local function roundTrip(count, zoneJson)
    local server = newServerHarness()
    local parts = {}
    for i = 1, count do parts[i] = zoneJson(i) end
    server.fileContent = "[" .. table.concat(parts, ",") .. "]"
    assert(#server.fileContent < MinidoracatZonesShared.LIMITS.maxFileBytes,
        "測試資料要在檔案上限內，得到 " .. #server.fileContent .. " bytes")
    server.handlers.onServerStarted()
    for _ = 1, count do server.handlers.onTick() end  -- ≤2 包/tick、tot ≤ count：必排乾
    local packets = {}
    for _, call in ipairs(server.sent) do
        if call[2] == "zoneData" then packets[#packets + 1] = call[3] end
    end
    local client = newClientHarness()
    for i = #packets, 1, -1 do  -- RELIABLE 但無序：倒著餵
        client.handlers.onServerCommand("MinidoracatMiniMapZones", "zoneData", packets[i])
    end
    return packets, client.providerFn()
end

check("sync(maxZones): 上限筆數、名稱長到檔案上限容許的最大 → 一筆不漏送到 client", function()
    local max = MinidoracatZonesShared.LIMITS.maxZones
    -- 每筆固定部分約 60 bytes；名稱補到整檔約 0.9MB（不超過 maxNameBytes）
    local padLen = math.min(MinidoracatZonesShared.LIMITS.maxNameBytes - 4, math.floor(900000 / max) - 60)
    local pad = string.rep("N", padLen)
    local packets, zones = roundTrip(max, function(i)
        return string.format('{"name":"%s%04d","rects":[[%d,0,%d,2]],"category":"C%d"}',
            pad, i, i, i + 48, i % 9)
    end)
    assert(#packets == packets[1].tot, "送出的包數應等於 tot，得到 " .. #packets .. "/" .. packets[1].tot)
    assert(#zones == max, "client 應拿到 " .. max .. " 筆，得到 " .. #zones)
    assert(zones[1].name == pad .. "0001" and zones[max].name == pad .. string.format("%04d", max),
        "倒序收包後順序應照 seq 還原")
    assert(zones[max].rects[1].x1 == max and zones[max].category == "C" .. (max % 9), "欄位過 wire 不變")
end)

check("sync(重型檔): 合規重型檔單批超過百包 → 整批仍送達", function()
    -- 1000 筆、每 zone 64 rects＋100 個數字的 meta：檔案仍 <1MB，這份檔單批約 143 包。
    -- 送包佇列照包數設上限（舊版 128 包）的話，這份檔永遠送不到任何 client。
    local count = 1000
    local rects, nums = {}, {}
    for r = 1, 64 do rects[r] = "[0,0,1,1]" end
    for k = 1, 100 do nums[k] = "0" end
    local body = '","rects":[' .. table.concat(rects, ",") .. '],"meta":{"a":[' .. table.concat(nums, ",") .. "]}}"
    local packets, zones = roundTrip(count, function(i) return '{"name":"' .. i .. body end)
    assert(#zones == count, "client 應拿到 " .. count .. " 筆，得到 " .. #zones .. "（送出 " .. #packets .. " 包）")
    assert(#packets > 128, "這份檔要能撐破舊的送包佇列上限才測得到，得到 " .. #packets .. " 包")
    assert(#zones[count].rects == 64 and #zones[count].meta.a == 100, "rects 與 meta 過 wire 不變")
end)

-------------------------------------------------------------------------------
print(string.format("\n%d/%d passed", passCount, passCount + #failed))
if #failed > 0 then
    print("failed: " .. table.concat(failed, "; "))
    os.exit(1)
end
