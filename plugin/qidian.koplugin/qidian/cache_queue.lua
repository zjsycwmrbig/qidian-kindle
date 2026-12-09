-- Mac-delegated batch cache queue client:
-- Heavy multi-tab crawling runs on Mac Bridge; Kindle submits 1 request, polls status lightly
-- only when Cache tab is visible, and pulls finished chapters + comments in bulk bundles.
local UIManager = require("ui/uimanager")
local Api = require("qidian.api")
local Async = require("qidian.async")
local Cache = require("qidian.cache")
local Config = require("qidian.config")

local Queue = {}

local _state = {
    paused = false,
    captcha = false,
    workers_online = 0,
    tasks = {},
}
local _listeners = {}
local _poll_timer = nil
local _polling = false
local _syncing = false
local _auto_synced_marks = {} -- task_id -> last synced ch_done count (prevents duplicate auto-sync)

local function notify()
    for fn in pairs(_listeners) do
        pcall(fn, _state)
    end
end

function Queue.state() return _state end
function Queue.list() return _state.tasks or {} end
function Queue.isGlobalPaused() return _state.paused == true end
function Queue.workersOnline() return tonumber(_state.workers_online) or 0 end

function Queue.tasksForBook(book_id)
    local out = {}
    local bid = tostring(book_id)
    for _i, t in ipairs(_state.tasks or {}) do
        if tostring(t.book_id) == bid then out[#out + 1] = t end
    end
    return out
end

-- Count how many chapters of a Mac batch task are already synced onto Kindle's local disk.
function Queue.localSyncedCount(task)
    local ready = task.cached_chapter_ids or {}
    if #ready == 0 then return 0 end
    local set = Cache.chapterSet(task.book_id)
    local n = 0
    for _i, cid in ipairs(ready) do
        if set[tostring(cid)] then n = n + 1 end
    end
    return n
end

local checkAutoSync

function Queue.refresh(cb)
    if _polling then
        if cb then cb(true, _state) end
        return
    end
    _polling = true
    Async.run(function()
        return Api.batchList()
    end, function(ok, r, err)
        _polling = false
        if ok and r and type(r.tasks) == "table" then
            _state = {
                paused = r.paused == true,
                captcha = r.captcha == true,
                workers_online = tonumber(r.workers_online) or 0,
                tasks = r.tasks,
            }
            notify()
            if cb then pcall(cb, true, _state) end
            checkAutoSync()
        else
            if cb then pcall(cb, false, err) end
        end
    end, { background = true, timeout_s = 15 })
end

local function schedulePoll()
    if _poll_timer then UIManager:unschedule(_poll_timer); _poll_timer = nil end
    local has_any = false
    for _ in pairs(_listeners) do has_any = true; break end
    if not has_any then return end
    _poll_timer = function()
        _poll_timer = nil
        local active = false
        for _ in pairs(_listeners) do active = true; break end
        if not active then return end
        -- Only poll when there are unfinished tasks (zero chatter when idle!).
        local need_poll = false
        for _i, t in ipairs(_state.tasks or {}) do
            if t.state == "running" or t.state == "queued" then need_poll = true; break end
        end
        if need_poll then Queue.refresh() end
        schedulePoll()
    end
    UIManager:scheduleIn(10, _poll_timer)
end

function Queue.attach(fn)
    if fn then _listeners[fn] = true end
    Queue.refresh()
    schedulePoll()
end

function Queue.detach(fn)
    if fn then _listeners[fn] = nil end
    local has_any = false
    for _ in pairs(_listeners) do has_any = true; break end
    if not has_any and _poll_timer then
        UIManager:unschedule(_poll_timer)
        _poll_timer = nil
    end
end

-- Create a Mac-side batch task in ONE single HTTP call.
function Queue.enqueue(book_id, book_title, chapters, opts, on_done)
    opts = opts or {}
    local inc_cmt = opts.include_comments
    if inc_cmt == nil then inc_cmt = Config:getCacheIncludeComments() end
    local mode = inc_cmt and (opts.comment_mode or Config:getCommentCacheMode()) or "none"
    local min_cnt = opts.comment_min_count or Config:getCommentMinCount()

    local ch_payload = {}
    for _i, ch in ipairs(chapters or {}) do
        ch_payload[#ch_payload + 1] = {
            id = tostring(ch.chapter_id or ch.id),
            title = ch.title or "",
        }
    end
    if #ch_payload == 0 then
        if on_done then on_done(nil, "没有可缓存的章节") end
        return
    end

    local payload = {
        book_id = tostring(book_id),
        book_title = book_title or ("书号 " .. tostring(book_id)),
        label = opts.label or string.format("批量 %d 章", #ch_payload),
        chapters = ch_payload,
        comment_mode = mode,
        comment_min_count = min_cnt,
    }
    Api.async(function() return Api.batchCreate(payload) end, "正在提交批量任务到 Mac…", function(res, err)
        if not res then
            if on_done then on_done(nil, err) end
            return
        end
        Queue.refresh(function()
            if on_done then on_done(res, nil) end
        end)
    end)
end

local function postAction(path, cb)
    Async.run(function() return Api.batchPost(path) end, function(ok, r, err)
        Queue.refresh(function()
            if cb then pcall(cb, ok, r, err) end
        end)
    end)
end

function Queue.pauseTask(id, cb) postAction("/batch/tasks/" .. tostring(id) .. "/pause", cb) end
function Queue.resumeTask(id, cb) postAction("/batch/tasks/" .. tostring(id) .. "/resume", cb) end
function Queue.retryTask(id, cb) postAction("/batch/tasks/" .. tostring(id) .. "/retry", cb) end
function Queue.pauseAll(cb) postAction("/batch/pause_all", cb) end
function Queue.resumeAll(cb) postAction("/batch/resume_all", cb) end
function Queue.retryAllFailed(cb) postAction("/batch/retry_all", cb) end
function Queue.clearFinished(cb) postAction("/batch/clear_finished", cb) end

function Queue.removeTask(id, cb)
    Async.run(function() return Api.batchDelete(id) end, function(ok, r, err)
        Queue.refresh(function()
            if cb then pcall(cb, ok, r, err) end
        end)
    end)
end

-- Bulk-pull Mac-cached chapters + comments to Kindle disk in 5-chapter chunks.
-- All disk I/O (comments, HTML/EPUB packing, font downloads) runs INSIDE the Async.run child
-- process so megabytes of chapter/comment data never cross the IPC pipe or block the UI thread!
function Queue.pullTask(task, on_done, silent)
    if _syncing then
        if on_done then on_done(0, 0, "正在同步中，请稍候") end
        return
    end
    local ready = task.cached_chapter_ids or {}
    if #ready == 0 then
        if on_done then on_done(0, 0, "Mac 端尚无已完成章节") end
        return
    end
    local bid = tostring(task.book_id)
    local btitle = task.book_title
    -- Skip chapters already cached locally during silent auto-sync so 1 missing chapter never re-pulls 100+ chapters.
    local targets = ready
    if silent then
        local local_set = Cache.chapterSet(bid)
        targets = {}
        for _i, cid in ipairs(ready) do
            if not local_set[tostring(cid)] then
                targets[#targets + 1] = tostring(cid)
            end
        end
        if #targets == 0 then
            _auto_synced_marks[task.id] = #ready
            if on_done then on_done(0, 0, nil) end
            return
        end
    end
    local chunks = {}
    for i = 1, #targets, 5 do
        local chunk = {}
        for j = i, math.min(#targets, i + 4) do chunk[#chunk + 1] = tostring(targets[j]) end
        chunks[#chunks + 1] = chunk
    end

    _syncing = true
    local Reader = require("qidian.reader")
    local ch_saved, cmt_saved = 0, 0

    local function nextChunk(idx)
        if idx > #chunks then
            _syncing = false
            _auto_synced_marks[task.id] = #(task.cached_chapter_ids or {})
            notify()
            if on_done then on_done(ch_saved, cmt_saved, nil) end
            return
        end
        local chunk = chunks[idx]
        local function workerPullAndSave()
            local res, err = Api.batchPull(bid, chunk)
            if not res then return nil, err end
            local c_n, m_n = 0, 0
            -- Bulk-save comments before buildHtml marks solid border.
            for cid, seg_map in pairs(res.comments or {}) do
                m_n = m_n + Cache.saveChapterComments(bid, cid, seg_map)
            end
            for _i, ch in ipairs(res.chapters or {}) do
                local cid = tostring(ch.chapter_id)
                local meta = Reader.makeMeta(bid, ch, btitle)
                Cache.saveChapter(bid, cid, Reader.buildHtml(ch, bid), meta)
                c_n = c_n + 1
            end
            return { ch_saved = c_n, cmt_saved = m_n }
        end

        local function handleChunk(res, err)
            if not res then
                _syncing = false
                if on_done then on_done(ch_saved, cmt_saved, err) end
                return
            end
            ch_saved = ch_saved + (tonumber(res.ch_saved) or 0)
            cmt_saved = cmt_saved + (tonumber(res.cmt_saved) or 0)
            nextChunk(idx + 1)
        end

        if silent then
            Async.run(workerPullAndSave, function(ok, res, err)
                handleChunk(ok and res or nil, err)
            end, { background = true, timeout_s = 60 })
        else
            Api.async(workerPullAndSave,
                string.format("正在同步到本机（第 %d/%d 批）…", idx, #chunks), handleChunk)
        end
    end
    nextChunk(1)
end

-- Automatically & silently pull any finished Mac batch task that still has unsynced chapters on Kindle.
checkAutoSync = function()
    if _syncing then return end
    for _i, t in ipairs(_state.tasks or {}) do
        local ready_n = #(t.cached_chapter_ids or {})
        if (t.state == "done" or t.state == "partial") and ready_n > 0 then
            local loc_n = Queue.localSyncedCount(t)
            if loc_n < ready_n and _auto_synced_marks[t.id] ~= ready_n then
                _auto_synced_marks[t.id] = ready_n
                Queue.pullTask(t, function(ch_n, cmt_n, err)
                    if not err and ch_n > 0 then
                        local InfoMessage = require("ui/widget/infomessage")
                        UIManager:show(InfoMessage:new{
                            text = string.format("缓存任务完成，已自动同步《%s》%s（%d章 · %d段评）",
                                t.book_title, t.label or "", ch_n, cmt_n),
                            timeout = 3,
                        })
                    end
                    checkAutoSync()
                end, true)
                return
            end
        end
    end
end

function Queue.pullAllReady(on_done)
    local todo = {}
    for _i, t in ipairs(_state.tasks or {}) do
        if #(t.cached_chapter_ids or {}) > 0 then todo[#todo + 1] = t end
    end
    if #todo == 0 then
        if on_done then on_done(0, 0, "Mac 端暂无可同步章节") end
        return
    end
    local total_ch, total_cmt = 0, 0
    local function step(i)
        if i > #todo then
            if on_done then on_done(total_ch, total_cmt, nil) end
            return
        end
        Queue.pullTask(todo[i], function(ch_n, cmt_n, err)
            total_ch = total_ch + (ch_n or 0)
            total_cmt = total_cmt + (cmt_n or 0)
            if err then
                if on_done then on_done(total_ch, total_cmt, err) end
                return
            end
            step(i + 1)
        end)
    end
    step(1)
end

return Queue
