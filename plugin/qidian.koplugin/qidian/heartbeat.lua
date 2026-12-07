-- Periodic background connection probe & userscript keepalive (default every 10s).
-- Runs independently of Api.async so it never blocks UI or conflicts with user requests.
local UIManager = require("ui/uimanager")
local Api = require("qidian.api")
local Async = require("qidian.async")
local Config = require("qidian.config")

local Heartbeat = {}

local _state = {
    status = "unknown",     -- "online"|"agent_offline"|"captcha"|"busy"|"unreachable"|"checking"|"unknown"
    text = "尚未探测",
    short = "○ 未探测",
    checked_at = nil,
    raw = nil,
}
local _listeners = {}
local _running = false
local _in_flight = false
local _timer_cb = nil

local function notify()
    for fn in pairs(_listeners) do
        pcall(fn, _state)
    end
end

local function applyResult(ok, r, err)
    _state.checked_at = os.time()
    if not ok or not r then
        _state.status = "unreachable"
        _state.raw = nil
        _state.text = "桥接不可达: " .. tostring(err or "连接失败")
        _state.short = "○ 桥接离线"
    elseif r.job_state == "captcha" then
        _state.status = "captcha"
        _state.raw = r
        _state.text = "在线 · Mac 浏览器出现验证码，请手动完成"
        _state.short = "△ 待验证"
    elseif not r.agent_online then
        _state.status = "agent_offline"
        _state.raw = r
        local ago = Api.nz(r.last_seen_ago)
        _state.text = ago
            and string.format("桥接在线 · 脚本未连接（上次活跃 %d 秒前）", math.floor(tonumber(ago) or 0))
            or "桥接在线 · Mac 浏览器脚本未连接"
        _state.short = "○ 脚本离线"
    elseif r.busy then
        _state.status = "busy"
        _state.raw = r
        local w = tonumber(Api.nz(r.workers_online)) or 1
        _state.text = string.format("在线（%d 个工作页）· 正在抓取 (%s)", w, tostring(Api.nz(r.job_state) or "running"))
        _state.short = string.format("● 抓取中(%d页)", w)
    else
        _state.status = "online"
        _state.raw = r
        local w = tonumber(Api.nz(r.workers_online)) or 1
        local ago = Api.nz(r.last_seen_ago)
        _state.text = ago
            and string.format("已连接 · %d 个工作页在线（%d 秒前活跃）", w, math.floor(tonumber(ago) or 0))
            or string.format("已连接 · %d 个工作页在线", w)
        _state.short = w > 1 and string.format("● 已连接(%d页)", w) or "● 已连接"
    end
    notify()
end

function Heartbeat.state()
    return _state
end

-- Immediate async probe (does not block UI; safe to call from button or timer).
function Heartbeat.probeNow(cb)
    if _in_flight then
        if cb then cb(_state) end
        return
    end
    _in_flight = true
    if _state.status == "unknown" then
        _state.status = "checking"
        _state.text = "正在探测连接…"
        _state.short = "◌ 探测中"
        notify()
    end
    local server = Config:getServer()
    local tok = Config:getToken()
    Async.run(function()
        return Api.healthPing(server, tok)
    end, function(ok, r, err)
        _in_flight = false
        applyResult(ok, r, err)
        if cb then pcall(cb, _state) end
    end, { background = true, timeout_s = 12 })
end

local function scheduleNext()
    if _timer_cb then
        UIManager:unschedule(_timer_cb)
        _timer_cb = nil
    end
    if not _running then return end
    local interval = Config:getProbeInterval()
    if interval <= 0 then return end
    _timer_cb = function()
        _timer_cb = nil
        if not _running then return end
        Heartbeat.probeNow()
        scheduleNext()
    end
    UIManager:scheduleIn(interval, _timer_cb)
end

function Heartbeat.attach(listener)
    if listener then _listeners[listener] = true end
    if not _running then
        _running = true
        Heartbeat.probeNow()
        scheduleNext()
    else
        if listener then pcall(listener, _state) end
    end
end

function Heartbeat.detach(listener)
    if listener then _listeners[listener] = nil end
    local has_any = false
    for _ in pairs(_listeners) do has_any = true; break end
    if not has_any then
        _running = false
        if _timer_cb then
            UIManager:unschedule(_timer_cb)
            _timer_cb = nil
        end
    end
end

function Heartbeat.reschedule()
    if _running then scheduleNext() end
end

return Heartbeat
