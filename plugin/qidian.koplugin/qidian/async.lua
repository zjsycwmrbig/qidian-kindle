-- Non-blocking subprocess runner for KOReader (keeps UI responsive during HTTP).
local ok_ffi, ffiutil = pcall(require, "ffi/util")
local UIManager = require("ui/uimanager")
local logger = require("logger")

local Async = {}

local function available()
    return ok_ffi and ffiutil
        and type(ffiutil.runInSubProcess) == "function"
        and type(ffiutil.writeToFD) == "function"
        and type(ffiutil.readAllFromFD) == "function"
        and type(ffiutil.getNonBlockingReadSize) == "function"
        and type(ffiutil.isSubProcessDone) == "function"
end

-- Serialize Lua primitives/tables into a chunk loadable with loadstring.
local function serialize(v, depth)
    depth = depth or 0
    if depth > 24 then return "nil" end
    local t = type(v)
    if t == "string" then
        return string.format("%q", v)
    elseif t == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return "0" end
        return tostring(v)
    elseif t == "boolean" then
        return v and "true" or "false"
    elseif t == "table" then
        local out = { "{" }
        for k, val in pairs(v) do
            local kt = type(k)
            if kt == "string" then
                out[#out + 1] = string.format("[%q]=%s,", k, serialize(val, depth + 1))
            elseif kt == "number" then
                out[#out + 1] = string.format("[%s]=%s,", tostring(k), serialize(val, depth + 1))
            end
        end
        out[#out + 1] = "}"
        return table.concat(out)
    end
    return "nil"
end

Async.serialize = serialize

-- Run `work_fn()` in a child process. `on_done(ok, a, b, c)` runs on the UI thread.
-- Returns handle `{ cancel = function() ... end }`.
function Async.run(work_fn, on_done)
    local cancelled = false
    if not available() then
        UIManager:scheduleIn(0.05, function()
            if cancelled then return end
            local ok, a, b, c = pcall(work_fn)
            if cancelled then return end
            if not ok then on_done(false, nil, tostring(a)) else on_done(true, a, b, c) end
        end)
        return { cancel = function() cancelled = true end }
    end

    local pid, read_fd = ffiutil.runInSubProcess(function(_pid, write_fd)
        local ok, a, b, c = pcall(work_fn)
        local payload = ok and { ok = true, a = a, b = b, c = c }
            or { ok = false, err = tostring(a) }
        ffiutil.writeToFD(write_fd, "return " .. serialize(payload), true)
    end, true)

    if not pid then
        logger.warn("qidian.async: fork failed, falling back to sync")
        local ok, a, b, c = pcall(work_fn)
        if not ok then on_done(false, nil, tostring(a)) else on_done(true, a, b, c) end
        return { cancel = function() end }
    end

    local chunks = {}
    local done = false

    local function finish(raw)
        if done then return end
        done = true
        if cancelled then return end
        if not raw or raw == "" then
            on_done(false, nil, "请求子进程异常退出")
            return
        end
        local fn, lerr = loadstring(raw)
        if not fn then
            on_done(false, nil, "解析子进程数据失败: " .. tostring(lerr))
            return
        end
        local ok, res = pcall(fn)
        if not ok or type(res) ~= "table" then
            on_done(false, nil, "读取子进程结果失败")
            return
        end
        if res.ok then
            on_done(true, res.a, res.b, res.c)
        else
            on_done(false, nil, res.err or "未知错误")
        end
    end

    local function poll()
        if done or cancelled then return end
        local sz = ffiutil.getNonBlockingReadSize(read_fd)
        if sz and sz > 0 then
            local part = ffiutil.readAllFromFD(read_fd)
            if part and part ~= "" then chunks[#chunks + 1] = part end
        end
        if ffiutil.isSubProcessDone(pid) then
            local rest = ffiutil.readAllFromFD(read_fd)
            if rest and rest ~= "" then chunks[#chunks + 1] = rest end
            finish(table.concat(chunks))
            return
        end
        UIManager:scheduleIn(0.2, poll)
    end
    UIManager:scheduleIn(0.2, poll)

    return {
        cancel = function()
            if done or cancelled then return end
            cancelled = true
            done = true
            pcall(ffiutil.terminateSubProcess, pid)
            pcall(ffiutil.readAllFromFD, read_fd)
        end,
    }
end

return Async
