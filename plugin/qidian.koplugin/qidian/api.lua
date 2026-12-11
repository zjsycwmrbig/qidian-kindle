-- HTTP wrapper for the bridge (sync primitives + non-blocking async helper).
local http = require("socket.http")
local ltn12 = require("ltn12")
local socketutil = require("socketutil")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local logger = require("logger")
local Config = require("qidian.config")
local Async = require("qidian.async")
local _ = require("gettext")

local JSON
do
    local ok, m = pcall(require, "rapidjson")
    if ok then
        JSON = {
            decode = function(s) return m.decode(s) end,
            encode = function(t) return m.encode(t) end,
        }
    else
        local jm = require("json")
        JSON = {
            decode = function(s) return jm.decode(s) end,
            encode = function(t) return jm.encode(t) end,
        }
    end
end

local TIMEOUT = 130

local ERR_TEXT = {
    agent_offline = "Mac 浏览器脚本未连接",
    not_logged_in = "起点未登录，请在 Mac 浏览器中登录起点",
    not_found = "资源不存在",
    locked = "该章节需订阅后阅读",
    upstream = "起点页面异常或网络错误",
    busy = "桥接服务忙，请稍后再试",
    bad_request = "请求参数错误",
    captcha = "请在 Mac 浏览器里手动完成验证",
    forbidden = "操作被服务端拒绝",
    conflict = "请求状态冲突",
    subscribe_disabled = "中转端未启用 VIP 订阅（需设置 QD_ENABLE_SUBSCRIBE=1 与 QD_TOKEN）",
    subscribe_token_required = "启用 VIP 订阅前必须在中转端配置 QD_TOKEN",
    reconcile_required = "本章存在待核对的订阅记录，请先核对订阅状态",
    quote_expired = "报价已失效或已使用，请重新获取报价",
    cap_exceeded = "超出订阅金额上限",
    idempotency_conflict = "重复请求标识冲突",
}

local Api = {}
local active_handle = nil

function Api.nz(v)
    if v == nil or type(v) == "userdata" or type(v) == "function" then return nil end
    return v
end

-- Sanitize decoded JSON recursively so rapidjson.null (userdata) never leaks across fork/serialize.
local function clean(v)
    local t = type(v)
    if t == "table" then
        local out = {}
        for k, val in pairs(v) do
            local cv = clean(val)
            if cv ~= nil then out[k] = cv end
        end
        return out
    elseif t == "userdata" or t == "function" then
        return nil
    end
    return v
end

local function doRequest(server, tok, method, path, body, timeout_s)
    local sink = {}
    local headers = { ["Accept"] = "application/json" }
    if tok and tok ~= "" then headers["X-Token"] = tok end
    local source
    if body then
        headers["Content-Length"] = tostring(#body)
        headers["Content-Type"] = "application/json"
        source = ltn12.source.string(body)
    else
        headers["Content-Length"] = "0"
    end
    local t = timeout_s or TIMEOUT
    socketutil:set_timeout(t, t)
    local ok, code = pcall(function()
        local _, c = http.request{
            url = server .. path,
            method = method,
            headers = headers,
            source = source,
            sink = socketutil.table_sink(sink),
        }
        return c
    end)
    socketutil:reset_timeout()
    if not ok then return nil, tostring(code) end
    if type(code) ~= "number" then return nil, "网络错误: " .. tostring(code) end
    local text = table.concat(sink)
    local okj, data = pcall(JSON.decode, text)
    if not okj or type(data) ~= "table" then
        logger.warn("qidian: bad json", code, text:sub(1, 100))
        return nil, "服务器响应无效 (HTTP " .. code .. ")"
    end
    data = clean(data)
    if code >= 400 then
        local ec = data.error
        local msg = data.message or (ec and ERR_TEXT[ec]) or ec or ("HTTP " .. code)
        return nil, msg, ec, data
    end
    return data
end

local function withRefresh(path, refresh)
    if not refresh then return path end
    return path .. (path:find("?", 1, true) and "&refresh=1" or "?refresh=1")
end

-- Sync API calls (safe to invoke inside Async.run child process).
function Api.health() return doRequest(Config:getServer(), Config:getToken(), "GET", "/health", nil, 6) end
function Api.healthPing(server, tok)
    return doRequest(server or Config:getServer(), tok or Config:getToken(), "GET", "/health?ping=1", nil, 6)
end
local function urlEncode(str)
    return (tostring(str or ""):gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

function Api.shelf(refresh)
    return doRequest(Config:getServer(), Config:getToken(), "GET", withRefresh("/shelf", refresh))
end
function Api.storeChannels()
    return doRequest(Config:getServer(), Config:getToken(), "GET", "/store/channels", nil, 10)
end
function Api.store(channel, page, query, refresh)
    local path = string.format("/store?channel=%s&page=%d",
        urlEncode(channel or "hotsales"), math.max(1, tonumber(page) or 1))
    if type(query) == "string" and query ~= "" then
        path = path .. "&q=" .. urlEncode(query)
    end
    return doRequest(Config:getServer(), Config:getToken(), "GET", withRefresh(path, refresh))
end
function Api.bookDetail(book_id, refresh)
    return doRequest(Config:getServer(), Config:getToken(), "GET",
        withRefresh("/books/" .. tostring(book_id) .. "/detail", refresh))
end
function Api.addToShelf(book_id)
    return doRequest(Config:getServer(), Config:getToken(), "POST",
        "/books/" .. tostring(book_id) .. "/shelf", "{}", 30)
end
function Api.subscribeQuote(book_id, cid)
    return doRequest(Config:getServer(), Config:getToken(), "POST",
        "/books/" .. tostring(book_id) .. "/chapters/" .. tostring(cid) .. "/subscribe/quote", "{}", 60)
end
function Api.subscribeConfirm(book_id, cid, quote_token, idempotency_key)
    local body = JSON.encode({
        quote_token = tostring(quote_token or ""),
        idempotency_key = tostring(idempotency_key or ""),
    })
    return doRequest(Config:getServer(), Config:getToken(), "POST",
        "/books/" .. tostring(book_id) .. "/chapters/" .. tostring(cid) .. "/subscribe/confirm", body, 70)
end
function Api.subscribeReconcile(book_id, cid, tx_id)
    local tbl = {}
    if tx_id and tostring(tx_id) ~= "" then tbl.tx_id = tostring(tx_id) end
    return doRequest(Config:getServer(), Config:getToken(), "POST",
        "/books/" .. tostring(book_id) .. "/chapters/" .. tostring(cid) .. "/subscribe/reconcile", JSON.encode(tbl), 60)
end
function Api.toc(book_id, refresh)
    return doRequest(Config:getServer(), Config:getToken(), "GET",
        withRefresh("/books/" .. tostring(book_id) .. "/toc", refresh))
end
local function ensureChapterFonts(ch)
    if type(ch) ~= "table" or type(ch.fonts) ~= "table" or #ch.fonts == 0 then return end
    local Cache = require("qidian.cache")
    for _i, f in ipairs(ch.fonts) do
        if type(f) == "table" and type(f.file) == "string" and f.file ~= "" then
            if not Cache.hasFont(f.file) then
                Api.downloadFont(f.file, Cache.fontPath(f.file))
            end
        end
    end
end

function Api.chapter(book_id, cid, refresh)
    local mode = Config:getDecodeMode()
    local path = "/books/" .. tostring(book_id) .. "/chapters/" .. tostring(cid)
        .. "?decode_mode=" .. tostring(mode)
    local data, err, code = doRequest(Config:getServer(), Config:getToken(), "GET",
        withRefresh(path, refresh))
    if data then ensureChapterFonts(data) end
    return data, err, code
end
function Api.getSettings()
    return doRequest(Config:getServer(), Config:getToken(), "GET", "/settings", nil, 8)
end
function Api.setDecodeMode(mode)
    local body = JSON.encode({ decode_mode = tostring(mode or "auto") })
    return doRequest(Config:getServer(), Config:getToken(), "POST", "/settings", body, 8)
end
function Api.comments(book_id, cid, segment, page, refresh)
    local p = string.format("/books/%s/chapters/%s/comments?segment=%d&page=%d",
        tostring(book_id), tostring(cid), tonumber(segment) or -1, tonumber(page) or 1)
    return doRequest(Config:getServer(), Config:getToken(), "GET", withRefresh(p, refresh))
end
function Api.replies(book_id, cid, root_id, segment, page, refresh)
    local p = string.format("/books/%s/chapters/%s/comments/%s/replies?segment=%d&page=%d",
        tostring(book_id), tostring(cid), tostring(root_id), tonumber(segment) or -1, tonumber(page) or 1)
    return doRequest(Config:getServer(), Config:getToken(), "GET", withRefresh(p, refresh))
end

-- Mac-side batch task APIs (fast LAN calls, never wait on browser).
function Api.batchList()
    return doRequest(Config:getServer(), Config:getToken(), "GET", "/batch/tasks", nil, 10)
end
function Api.batchCreate(payload)
    return doRequest(Config:getServer(), Config:getToken(), "POST", "/batch/tasks", JSON.encode(payload), 15)
end
function Api.batchPost(path)
    return doRequest(Config:getServer(), Config:getToken(), "POST", path, "{}", 10)
end
function Api.batchDelete(task_id)
    return doRequest(Config:getServer(), Config:getToken(), "DELETE", "/batch/tasks/" .. tostring(task_id), nil, 10)
end
function Api.batchPull(book_id, chapter_ids)
    local body = JSON.encode({
        book_id = tostring(book_id),
        chapter_ids = chapter_ids,
        decode_mode = Config:getDecodeMode(),
    })
    local data, err, code = doRequest(Config:getServer(), Config:getToken(), "POST", "/batch/pull", body, 30)
    if data and type(data.chapters) == "table" then
        for _i, ch in ipairs(data.chapters) do ensureChapterFonts(ch) end
    end
    return data, err, code
end
function Api.syncReading(book_id, chapter_id)
    local body = JSON.encode({ book_id = tostring(book_id), chapter_id = tostring(chapter_id) })
    return doRequest(Config:getServer(), Config:getToken(), "POST", "/reading/sync", body, 4)
end

function Api.downloadFont(filename, dest_path)
    local server = Config:getServer()
    local tok = Config:getToken()
    local headers = {}
    if tok and tok ~= "" then headers["X-Token"] = tok end
    local sink = {}
    socketutil:set_timeout(20, 20)
    local ok, code = pcall(function()
        local _, c = http.request{
            url = server .. "/fonts/" .. tostring(filename),
            method = "GET",
            headers = headers,
            sink = socketutil.table_sink(sink),
        }
        return c
    end)
    socketutil:reset_timeout()
    if not ok or code ~= 200 then return false end
    local body = table.concat(sink)
    if #body < 256 then return false end
    local tmp = dest_path .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then return false end
    f:write(body)
    f:close()
    os.remove(dest_path)
    os.rename(tmp, dest_path)
    return true
end

function Api.downloadCover(book_id, dest_path)
    local server = Config:getServer()
    local tok = Config:getToken()
    local headers = {}
    if tok and tok ~= "" then headers["X-Token"] = tok end
    local sink = {}
    socketutil:set_timeout(15, 15)
    local ok, code = pcall(function()
        local _, c = http.request{
            url = server .. "/books/" .. tostring(book_id) .. "/cover",
            method = "GET",
            headers = headers,
            sink = socketutil.table_sink(sink),
        }
        return c
    end)
    socketutil:reset_timeout()
    if not ok or code ~= 200 then return false end
    local body = table.concat(sink)
    if #body < 200 then return false end
    local tmp = dest_path .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then return false end
    f:write(body)
    f:close()
    os.rename(tmp, dest_path)
    return true
end

-- Non-blocking request with cancellable loading dialog.
-- `work_fn` runs in a subprocess and should return `(data, err, code)`.
function Api.async(work_fn, loading_text, on_done, opts)
    opts = opts or {}
    local cancellable = opts.cancellable ~= false
    if active_handle then
        UIManager:show(InfoMessage:new{ text = _("已有请求进行中，请稍候"), timeout = 2 })
        if type(opts.on_cancel) == "function" then opts.on_cancel() end
        return
    end
    local cancelled = false
    local handle
    local dialog
    local base_text = loading_text or _("正在通过 Mac 浏览器取数据，请稍候…")
    dialog = InfoMessage:new{
        text = cancellable and (base_text .. "\n" .. _("（轻触屏幕可取消）")) or base_text,
        dismissable = cancellable,
        dismiss_callback = function()
            if not cancellable then return end
            if handle and not cancelled then
                cancelled = true
                handle.cancel()
                active_handle = nil
                if type(opts.on_cancel) == "function" then opts.on_cancel() end
            end
        end,
    }
    UIManager:show(dialog)

    handle = Async.run(work_fn, function(ok, data, err, code, payload)
        active_handle = nil
        if cancelled then return end
        dialog.dismiss_callback = nil
        UIManager:close(dialog)
        if not ok then
            on_done(nil, err or "请求失败")
        else
            on_done(data, err, code, payload)
        end
    end, opts.timeout_s and { timeout_s = opts.timeout_s } or nil)
    active_handle = handle
end

return Api
