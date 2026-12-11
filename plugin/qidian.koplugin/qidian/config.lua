-- Persistent settings in LuaSettings (server, keepalive probe, shelf display, comment drawer).
local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")

local Config = {}
local store

local function s()
    if not store then
        store = LuaSettings:open(DataStorage:getSettingsDir() .. "/qidian.lua")
    end
    return store
end

function Config:getServer()
    local v = s():readSetting("server") or "http://192.168.1.100:8765"
    return (v:gsub("/+$", ""))
end
function Config:setServer(v) s():saveSetting("server", v); s():flush() end

function Config:getToken() return s():readSetting("token") or "" end
function Config:setToken(v) s():saveSetting("token", v); s():flush() end

function Config:getPrefetch() return s():readSetting("prefetch") == true end
function Config:setPrefetch(v) s():saveSetting("prefetch", v and true or false); s():flush() end

function Config:getPrefetchCount()
    local v = tonumber(s():readSetting("prefetch_count")) or 2
    if v < 1 then v = 1 elseif v > 5 then v = 5 end
    return v
end
function Config:setPrefetchCount(v)
    v = tonumber(v) or 2
    if v < 1 then v = 1 elseif v > 5 then v = 5 end
    s():saveSetting("prefetch_count", v)
    s():flush()
end

-- Whether chapter caching/prefetching also caches comments (default true).
function Config:getCacheIncludeComments()
    local v = s():readSetting("cache_include_comments")
    if v == nil then return true end
    return v == true
end
function Config:setCacheIncludeComments(v)
    s():saveSetting("cache_include_comments", v and true or false)
    s():flush()
end

-- Comment cache filter mode: "hot_or_count" (default) | "hot" | "count" | "all"
function Config:getCommentCacheMode()
    local v = s():readSetting("comment_cache_mode")
    if v == "hot" or v == "count" or v == "all" or v == "hot_or_count" then return v end
    return "hot_or_count"
end
function Config:setCommentCacheMode(v)
    if v ~= "hot" and v ~= "count" and v ~= "all" and v ~= "hot_or_count" then v = "hot_or_count" end
    s():saveSetting("comment_cache_mode", v)
    s():flush()
end

-- Comment count threshold when filtering by count (default 10).
function Config:getCommentMinCount()
    local v = tonumber(s():readSetting("comment_min_count"))
    if not v or v < 1 then return 10 end
    return v
end
function Config:setCommentMinCount(v)
    v = tonumber(v) or 10
    if v < 1 then v = 1 end
    s():saveSetting("comment_min_count", v)
    s():flush()
end

-- Connection probe / keepalive interval in seconds (0 = disabled, default = 10).
function Config:getProbeInterval()
    local v = s():readSetting("probe_interval")
    if v == nil then return 10 end
    return tonumber(v) or 10
end
function Config:setProbeInterval(v) s():saveSetting("probe_interval", tonumber(v) or 0); s():flush() end

-- Bookshelf display mode: "grid" | "list"
function Config:getShelfMode()
    local v = s():readSetting("shelf_mode")
    return (v == "list") and "list" or "grid"
end
function Config:setShelfMode(v) s():saveSetting("shelf_mode", v == "list" and "list" or "grid"); s():flush() end

-- Bookshelf grid columns: 3 | 4
function Config:getShelfCols()
    local v = tonumber(s():readSetting("shelf_cols"))
    return (v == 4) and 4 or 3
end
function Config:setShelfCols(v) s():saveSetting("shelf_cols", tonumber(v) == 4 and 4 or 3); s():flush() end

-- Bookshelf grid rows: 0 (auto) | 3 | 4
function Config:getShelfRows()
    local v = tonumber(s():readSetting("shelf_rows"))
    if v == 3 or v == 4 then return v end
    return 0
end
function Config:setShelfRows(v)
    v = tonumber(v) or 0
    s():saveSetting("shelf_rows", (v == 3 or v == 4) and v or 0)
    s():flush()
end

-- Comment inline tag: enabled (default true), hold threshold in ms (default 300).
function Config:getCommentEnabled()
    local v = s():readSetting("comment_enabled")
    if v == nil then return true end
    return v == true
end
function Config:setCommentEnabled(v)
    s():saveSetting("comment_enabled", v and true or false)
    s():flush()
end

function Config:getCommentHoldMs()
    local v = tonumber(s():readSetting("comment_hold_ms")) or 300
    if v < 80 then v = 80 elseif v > 1000 then v = 1000 end
    return v
end
function Config:setCommentHoldMs(v)
    v = tonumber(v) or 300
    if v < 80 then v = 80 elseif v > 1000 then v = 1000 end
    s():saveSetting("comment_hold_ms", v)
    s():flush()
end

-- Comment side sheet: "left" | "right" (default "right"), width percentage: 55..85 (default 70)
function Config:getCommentSide()
    return s():readSetting("comment_side") == "left" and "left" or "right"
end
function Config:setCommentSide(v)
    s():saveSetting("comment_side", v == "left" and "left" or "right")
    s():flush()
end

function Config:getCommentWidth()
    local v = tonumber(s():readSetting("comment_width")) or 70
    if v < 50 then v = 50 elseif v > 95 then v = 95 end
    return v
end
function Config:setCommentWidth(v)
    v = tonumber(v) or 70
    if v < 50 then v = 50 elseif v > 95 then v = 95 end
    s():saveSetting("comment_width", v)
    s():flush()
end

function Config:getCommentFontSize()
    local v = tonumber(s():readSetting("comment_font_size")) or 16
    if v < 12 then v = 12 elseif v > 26 then v = 26 end
    return v
end
function Config:setCommentFontSize(v)
    v = tonumber(v) or 16
    if v < 12 then v = 12 elseif v > 26 then v = 26 end
    s():saveSetting("comment_font_size", v)
    s():flush()
end

-- Encrypted chapter decode mode on bridge: "auto" (default, OCR + composite fallback) | "ocr" | "composite"
function Config:getDecodeMode()
    local v = s():readSetting("decode_mode")
    if v == "auto" or v == "ocr" or v == "composite" then return v end
    return "auto"
end
function Config:setDecodeMode(v)
    if v ~= "auto" and v ~= "ocr" and v ~= "composite" then v = "auto" end
    s():saveSetting("decode_mode", v)
    s():flush()
end

-- Bookstore layout mode: "grid" | "list"
function Config:getStoreMode()
    local v = s():readSetting("store_mode")
    return (v == "list") and "list" or "grid"
end
function Config:setStoreMode(v) s():saveSetting("store_mode", v == "list" and "list" or "grid"); s():flush() end

-- Bookstore default channel
function Config:getStoreChannel()
    local v = s():readSetting("store_channel")
    if type(v) == "string" and v ~= "" then return v end
    return "hotsales"
end
function Config:setStoreChannel(v)
    if type(v) == "string" and v ~= "" then
        s():saveSetting("store_channel", v)
        s():flush()
    end
end

-- TOC order: false = ascending (default), true = descending
function Config:getTocDesc() return s():readSetting("toc_desc") == true end
function Config:setTocDesc(v) s():saveSetting("toc_desc", v and true or false); s():flush() end

-- Reading progress per book: { [book_id] = { chapter_id=, title= } }
function Config:getProgress(book_id)
    local all = s():readSetting("progress") or {}
    return all[tostring(book_id)]
end
function Config:setProgress(book_id, data)
    local all = s():readSetting("progress") or {}
    if type(data) == "table" and not data.updated_at then
        data.updated_at = os.time()
    end
    all[tostring(book_id)] = data
    s():saveSetting("progress", all)
    s():flush()
end

-- Current opened chapter metadata.
function Config:getCurrent() return s():readSetting("current") end
function Config:setCurrent(cur) s():saveSetting("current", cur); s():flush() end

return Config
