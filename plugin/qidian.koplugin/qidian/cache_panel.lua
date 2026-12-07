-- Hierarchical Cache Management & Batch Task Queue UI (Suwayomi tasks.lua style).
local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local Api = require("qidian.api")
local Cache = require("qidian.cache")
local CacheQueue = require("qidian.cache_queue")
local Config = require("qidian.config")
local UIKit = require("qidian.ui_kit")
local _ = require("gettext")

local CachePanel = {}

local STATE_LABEL = {
    running = "下载中",
    queued = "排队中",
    paused = "已暂停",
    done = "已完成",
    partial = "部分失败",
    failed = "失败",
}

local function confirm(txt, on_ok)
    UIManager:show(ConfirmBox:new{
        text = txt, ok_text = _("确定"), cancel_text = _("取消"),
        ok_callback = on_ok,
    })
end

local function flattenToc(toc)
    local out = {}
    for _i, v in ipairs(toc and toc.volumes or {}) do
        for _j, ch in ipairs(v.chapters or {}) do out[#out + 1] = ch end
    end
    return out
end

local function resolveStartChapterId(book, explicit_cid)
    if explicit_cid and tostring(explicit_cid) ~= "" then
        return tostring(explicit_cid)
    end
    local bid = book and tostring(book.book_id) or ""
    -- If KOReader currently has a chapter of this book open, always trust that live document.
    local ok_r, ReaderUI = pcall(require, "apps/reader/readerui")
    if ok_r and ReaderUI and ReaderUI.instance and ReaderUI.instance.document then
        local file = ReaderUI.instance.document.file or ""
        local fbid, fcid = file:match("/chapters/([^/]+)/([^/]+)%.html$")
        if fbid == bid and fcid and fcid ~= "" then
            return tostring(fcid)
        end
    end
    local prog = Config:getProgress(bid)
    if prog and prog.chapter_id and tostring(prog.chapter_id) ~= "" then
        return tostring(prog.chapter_id)
    end
    local cur = Config:getCurrent()
    if cur and tostring(cur.book_id) == bid and cur.chapter_id and tostring(cur.chapter_id) ~= "" then
        return tostring(cur.chapter_id)
    end
    if book and book.read_chapter_id and tostring(book.read_chapter_id) ~= "" then
        return tostring(book.read_chapter_id)
    end
    return nil
end

local function sliceNextChapters(book, toc, count, explicit_cid)
    local all = flattenToc(toc)
    if #all == 0 then return {}, 0, 0 end
    local target = resolveStartChapterId(book, explicit_cid)
    local start_idx = 1
    if target then
        for i, ch in ipairs(all) do
            if tostring(ch.chapter_id) == target then start_idx = i; break end
        end
    end
    local out = {}
    local stop = count > 0 and math.min(#all, start_idx + count - 1) or #all
    for i = start_idx, stop do
        out[#out + 1] = all[i]
    end
    return out, start_idx, stop
end

local CN_DIGIT = {
    ["零"] = 0, ["〇"] = 0, ["一"] = 1, ["二"] = 2, ["两"] = 2, ["兩"] = 2,
    ["三"] = 3, ["四"] = 4, ["五"] = 5, ["六"] = 6, ["七"] = 7, ["八"] = 8, ["九"] = 9,
}
local CN_UNIT = { ["十"] = 10, ["百"] = 100, ["千"] = 1000, ["万"] = 10000, ["萬"] = 10000 }

local function parseChineseNum(str)
    if not str or str == "" then return nil end
    local total, section, num = 0, 0, 0
    local seen = false
    for ch in str:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        local d = CN_DIGIT[ch]
        local u = CN_UNIT[ch]
        if d ~= nil then
            num = num * 10 + d
            seen = true
        elseif u ~= nil then
            seen = true
            if u == 10000 then
                section = (section + num) * u
                total = total + section
                section, num = 0, 0
            else
                if num == 0 and u == 10 then num = 1 end
                section = section + num * u
                num = 0
            end
        else
            return nil
        end
    end
    if not seen then return nil end
    return total + section + num
end

-- Parse real chapter number from title (e.g. "第一千五百三十九章 抉路" -> 1539, "第31章" -> 31).
local function extractChapterNum(title)
    if type(title) ~= "string" or title == "" then return nil end
    local n = title:match("第%s*(%d+)%s*章")
        or title:match("第%s*(%d+)%s*节")
        or title:match("第%s*(%d+)%s*回")
    if n then return tonumber(n) end
    for _i, suffix in ipairs({ "章", "节", "回" }) do
        local cn = title:match("第%s*(.-)%s*" .. suffix)
        if cn and #cn > 0 and #cn <= 36 then
            local v = parseChineseNum(cn)
            if v and v > 0 then return v end
        end
    end
    local lead = title:match("^%s*(%d+)[%.%s]") or title:match("^%s*(%d+)、")
    if lead then return tonumber(lead) end
    return nil
end

local function volumeRange(toc, vol)
    local all = flattenToc(toc)
    local first_id = vol and vol.chapters and vol.chapters[1] and tostring(vol.chapters[1].chapter_id)
    if not first_id then return 1, #(vol and vol.chapters or {}) end
    for i, ch in ipairs(all) do
        if tostring(ch.chapter_id) == first_id then
            return i, i + #vol.chapters - 1
        end
    end
    return 1, #vol.chapters
end

-- Build human-readable range label using actual chapter numbers from titles when available,
-- falling back to TOC flat indices only if chapters have no numeric titles.
local function chaptersRangeLabel(chs, s_idx, e_idx, prefix)
    local first_n, last_n
    if chs and #chs > 0 then
        for i = 1, #chs do
            first_n = extractChapterNum(chs[i].title)
            if first_n then break end
        end
        for i = #chs, 1, -1 do
            last_n = extractChapterNum(chs[i].title)
            if last_n then break end
        end
    end
    local base
    if first_n and last_n then
        base = (first_n == last_n)
            and string.format("第%d章", first_n)
            or string.format("第%d~%d章", first_n, last_n)
    elseif s_idx == e_idx then
        base = string.format("目录第%d篇", s_idx)
    else
        base = string.format("目录%d~%d", s_idx, e_idx)
    end
    if prefix and prefix ~= "" then
        local clean = prefix:gsub("·共%d+章$", "")
        return clean .. " " .. base
    end
    return base
end

local MODE_LABEL = {
    hot_or_count = "热评或阈值",
    hot = "仅热评",
    count = "按阈值",
    all = "全部段",
    none = "仅正文",
}

-- Cache a single chapter (with comments strictly following current settings) via Mac bridge.
function CachePanel.cacheSingleChapter(home, book, ch)
    if not book or not ch then return end
    local inc_cmt = Config:getCacheIncludeComments()
    local mode = inc_cmt and Config:getCommentCacheMode() or "none"
    local min_cnt = Config:getCommentMinCount()
    local cmt_desc = not inc_cmt and "仅正文"
        or (mode == "hot" and "仅热评(红)"
            or mode == "all" and "全部段评"
            or mode == "count" and string.format("≥%d评", min_cnt)
            or string.format("热评或≥%d评", min_cnt))
    local lbl = ch.title or ("章节 " .. tostring(ch.chapter_id or ch.id))
    CacheQueue.enqueue(book.book_id, book.title, { ch }, {
        label = lbl,
        include_comments = inc_cmt,
        comment_mode = mode,
        comment_min_count = min_cnt,
    }, function(task, err)
        if not task then
            UIManager:show(InfoMessage:new{ text = "创建缓存任务失败: " .. tostring(err), timeout = 3 })
            return
        end
        UIManager:show(InfoMessage:new{
            text = string.format("已提交缓存：%s（%s）\n完成后会自动同步到本机。", lbl, cmt_desc),
            timeout = 2,
        })
        if home and home.alive then home:refresh() end
    end)
end

-- Open batch-cache picker for a book (submits ONE request to Mac multi-tab batch engine).
function CachePanel.openBatchDialog(home, book, toc, current_vol, explicit_start_cid)
    local function showMenu(t)
        local inc_cmt = Config:getCacheIncludeComments()
        local mode = inc_cmt and Config:getCommentCacheMode() or "none"
        local min_cnt = Config:getCommentMinCount()
        local cmt_desc = not inc_cmt and "仅正文"
            or (mode == "hot" and "仅热评(红)"
                or mode == "all" and "全部段评"
                or mode == "count" and string.format("≥%d评", min_cnt)
                or string.format("热评或≥%d评", min_cnt))

        local function enqueueChapters(chs, label)
            CacheQueue.enqueue(book.book_id, book.title, chs, {
                label = label,
                include_comments = inc_cmt,
                comment_mode = mode,
                comment_min_count = min_cnt,
            }, function(task, err)
                if not task then
                    UIManager:show(InfoMessage:new{ text = "创建任务失败: " .. tostring(err), timeout = 3 })
                    return
                end
                UIManager:show(InfoMessage:new{
                    text = string.format("已交给 Mac 后台缓存：《%s》%s（%d章 · %s）\n完成后会自动同步到本机。",
                        book.title, label, task.ch_total, cmt_desc),
                    timeout = 3,
                })
                if home and home.alive then home:refresh() end
            end)
        end

        local btns = {}
        local dlg
        local function addBtn(txt, fn)
            btns[#btns + 1] = {{ text = txt, callback = function()
                UIManager:close(dlg)
                fn()
            end }}
        end

        local function addRangeBtn(n)
            local chs, s_i, e_i = sliceNextChapters(book, t, n, explicit_start_cid)
            if #chs == 0 then return end
            local lbl = chaptersRangeLabel(chs, s_i, e_i)
            addBtn(string.format("缓存 %s（%d章 · %s）", lbl, #chs, cmt_desc), function()
                enqueueChapters(chs, lbl)
            end)
        end

        addRangeBtn(10)
        addRangeBtn(30)
        addRangeBtn(50)
        if current_vol and current_vol.chapters and #current_vol.chapters > 0 then
            local vs, ve = volumeRange(t, current_vol)
            local vlbl = chaptersRangeLabel(current_vol.chapters, vs, ve, current_vol.name)
            addBtn(string.format("缓存本卷 %s（%d章）", chaptersRangeLabel(current_vol.chapters, vs, ve), #current_vol.chapters), function()
                enqueueChapters(current_vol.chapters, vlbl)
            end)
        end
        addBtn("自定义缓存章数…", function()
            local idlg
            idlg = InputDialog:new{
                title = "从当前起点缓存章数",
                input = "20",
                input_type = "number",
                buttons = {{
                    { text = "取消", callback = function() UIManager:close(idlg) end },
                    { text = "开始缓存", is_enter_default = true, callback = function()
                        local n = tonumber(idlg:getInputText())
                        UIManager:close(idlg)
                        if not n or n < 1 then
                            UIManager:show(InfoMessage:new{ text = "请输入有效章数", timeout = 2 })
                            return
                        end
                        local chs, s_i, e_i = sliceNextChapters(book, t, math.floor(n), explicit_start_cid)
                        enqueueChapters(chs, chaptersRangeLabel(chs, s_i, e_i))
                    end },
                }},
            }
            UIManager:show(idlg)
            idlg:onShowKeyboard()
        end)
        local all_chs, all_s, all_e = sliceNextChapters(book, t, 0, explicit_start_cid)
        if #all_chs > 0 then
            local albl = chaptersRangeLabel(all_chs, all_s, all_e)
            addBtn(string.format("缓存剩余全部 %s（%d章）", albl, #all_chs), function()
                enqueueChapters(all_chs, albl)
            end)
        end

        local start_title = all_chs[1] and all_chs[1].title or nil
        local dlg_title = start_title
            and string.format("批量缓存《%s》\n起点：%s", book.title or "", start_title)
            or string.format("批量缓存《%s》", book.title or "")

        dlg = ButtonDialog:new{
            title = dlg_title,
            buttons = btns,
        }
        UIManager:show(dlg)
    end

    if toc and toc.volumes and #toc.volumes > 0 then
        showMenu(toc)
        return
    end
    local cached = Cache.getToc(book.book_id)
    if cached and cached.volumes and #cached.volumes > 0 then
        showMenu(cached)
        return
    end
    Api.async(function() return Api.toc(book.book_id, false) end, "正在获取目录以创建缓存任务…", function(res, err)
        if not res then
            UIManager:show(InfoMessage:new{ text = "获取目录失败: " .. tostring(err) })
            return
        end
        res.updated_at = os.time()
        Cache.saveToc(book.book_id, res)
        showMenu(res)
    end)
end

-- Task action menu (pull to Kindle / pause / resume / retry / open book cache / delete).
local function openTaskMenu(home, t)
    local dlg
    local btns = {}
    local function add(txt, fn)
        btns[#btns + 1] = {{ text = txt, callback = function()
            UIManager:close(dlg)
            fn()
        end }}
    end
    local ready_n = #(t.cached_chapter_ids or {})
    if ready_n > 0 then
        add(string.format("同步已完成章节到本机（%d 章）", ready_n), function()
            CacheQueue.pullTask(t, function(ch_n, cmt_n, err)
                local msg = err and ("同步中断: " .. tostring(err))
                    or string.format("已同步 %d 章 · %d 段评论到 Kindle", ch_n, cmt_n)
                UIManager:show(InfoMessage:new{ text = msg, timeout = 3 })
                if home.alive then home:refresh() end
            end)
        end)
    end
    if t.state == "running" or t.state == "queued" then
        add("暂停 Mac 端任务", function() CacheQueue.pauseTask(t.id) end)
    elseif t.state == "paused" then
        add("继续 Mac 端任务", function() CacheQueue.resumeTask(t.id) end)
    end
    if (t.ch_failed or 0) > 0 or t.state == "failed" or t.state == "partial" then
        add(string.format("重试失败项（%d 章）", t.ch_failed or 0), function()
            CacheQueue.retryTask(t.id, function()
                UIManager:show(InfoMessage:new{ text = "已重新排队失败章节", timeout = 2 })
            end)
        end)
    end
    add("管理《" .. t.book_title .. "》本机缓存", function()
        home.cache_sub = "books"
        home.cache_book = { book_id = t.book_id, title = t.book_title }
        home.cache_page = 1
        home:refresh()
    end)
    add("删除此任务", function() CacheQueue.removeTask(t.id) end)

    dlg = ButtonDialog:new{
        title = string.format("《%s》· %s", t.book_title, t.label or ""),
        buttons = btns,
    }
    UIManager:show(dlg)
end

local function taskProgressText(t)
    local ch_s = string.format("Mac %d/%d章", t.ch_done or 0, t.ch_total or 0)
    if (t.ch_failed or 0) > 0 then ch_s = ch_s .. string.format("(失%d)", t.ch_failed) end
    local cmt_s = t.comment_mode == "none" and "仅正文"
        or string.format("评论 %d/%d", t.cmt_done or 0, t.cmt_total or 0)
    local loc_n = CacheQueue.localSyncedCount(t)
    return string.format("%s · %s · 本机 %d章", ch_s, cmt_s, loc_n)
end

local function taskDetailText(t)
    local st = STATE_LABEL[t.state] or tostring(t.state)
    local act = t.active_chapters
    if t.state == "running" and act and #act > 0 then
        return string.format("%s(%d页并行): %s", st, #act, table.concat(act, " / "))
    elseif t.last_error and (t.state == "failed" or t.state == "partial") then
        return st .. " · " .. tostring(t.last_error)
    end
    local ml = MODE_LABEL[t.comment_mode or "hot_or_count"] or ""
    return st .. (ml ~= "" and (" · " .. ml) or "") .. (t.updated_at and (" · " .. Cache.formatTime(t.updated_at)) or "")
end

-- Build Sub-view 1: Task Queue
local function buildQueueView(home, sw, bh, seg_bar, seg_h)
    local s = UIKit.scale
    local pad_x = s(16)
    local inner_w = sw - pad_x * 2
    local qst = CacheQueue.state()
    local tasks = qst.tasks or {}
    local paused = qst.paused == true

    local info_line = FrameContainer:new{
        width = sw, padding_left = pad_x, padding_right = pad_x,
        padding_top = s(5), padding_bottom = s(3),
        margin = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE,
        TextWidget:new{
            text = string.format("Mac 并行工作页: %d 个%s（在浏览器点 +工作页 可加速）",
                tonumber(qst.workers_online) or 0,
                qst.captcha and " · ⚠ 遇验证码待处理" or ""),
            face = Font:getFace("x_smallinfofont", 13),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = inner_w,
        },
    }

    local bw = math.floor((inner_w - s(18)) / 4)
    local controls = FrameContainer:new{
        width = sw, padding_left = pad_x, padding_right = pad_x,
        padding_top = s(6), padding_bottom = s(8),
        margin = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE,
        HorizontalGroup:new{
            align = "center",
            UIKit.flatButton{
                text = "同步本机",
                width = bw, compact = true, filled = true, show_parent = home,
                callback = function()
                    CacheQueue.pullAllReady(function(ch_n, cmt_n, err)
                        local msg = err and ("同步提示: " .. tostring(err))
                            or string.format("已同步 %d 章 · %d 段评论到本机", ch_n, cmt_n)
                        UIManager:show(InfoMessage:new{ text = msg, timeout = 3 })
                        if home.alive then home:refresh() end
                    end)
                end,
            },
            HorizontalSpan:new{ width = s(6) },
            UIKit.flatButton{
                text = paused and "全部继续" or "全部暂停",
                width = bw, compact = true, show_parent = home,
                callback = function()
                    if paused then CacheQueue.resumeAll() else CacheQueue.pauseAll() end
                end,
            },
            HorizontalSpan:new{ width = s(6) },
            UIKit.flatButton{
                text = "重试失败",
                width = bw, compact = true, show_parent = home,
                callback = function()
                    CacheQueue.retryAllFailed(function()
                        UIManager:show(InfoMessage:new{ text = "已提交失败重试", timeout = 2 })
                    end)
                end,
            },
            HorizontalSpan:new{ width = s(6) },
            UIKit.flatButton{
                text = "清已完成",
                width = bw, compact = true, show_parent = home,
                callback = function() CacheQueue.clearFinished() end,
            },
        },
    }

    local top_h = seg_h + info_line:getSize().h + controls:getSize().h + s(2)
    local row_h = s(78)
    local per = math.max(1, math.floor((bh - top_h - s(4)) / row_h))
    local total_p = math.max(1, math.ceil(math.max(1, #tasks) / per))
    home.cache_page = math.max(1, math.min(home.cache_page or 1, total_p))

    local col = VerticalGroup:new{
        align = "left", seg_bar, UIKit.hairline(sw, Blitbuffer.COLOR_LIGHT_GRAY),
        info_line, controls, UIKit.hairline(sw, Blitbuffer.COLOR_GRAY),
    }

    if #tasks == 0 then
        col[#col + 1] = FrameContainer:new{
            width = sw, padding = s(20), bordersize = 0, background = Blitbuffer.COLOR_WHITE,
            TextWidget:new{
                text = "暂无缓存任务。可在书籍目录左上角菜单或「按小说管理」中批量添加缓存任务。",
                face = Font:getFace("smallinfofont", 16),
                max_width = inner_w,
            },
        }
    else
        for i = (home.cache_page - 1) * per + 1, math.min(#tasks, home.cache_page * per) do
            local t = tasks[i]
            col[#col + 1] = UIKit.SettingRow:new{
                width = sw, row_height = 77, inset = 16,
                label = string.format("《%s》· %s", t.book_title, t.label or ""),
                value = taskProgressText(t),
                detail_line = taskDetailText(t),
                trailing = UIKit.progressBar(t.ch_done or 0, t.ch_total or 0, true),
                hide_chevron = true,
                callback = function() openTaskMenu(home, t) end,
            }
            col[#col + 1] = UIKit.hairline(sw, Blitbuffer.COLOR_LIGHT_GRAY)
        end
    end

    home.pagination = {
        page = home.cache_page, total = total_p, page_size = per, item_count = #tasks,
        go = function(n) home.cache_page = n; home:refresh() end,
    }
    return FrameContainer:new{
        width = sw, height = bh, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE, col,
    }
end

-- Build Sub-view 2 (Level 2): Single Novel Cache Detail
local function buildBookDetailView(home, sw, bh, book)
    local s = UIKit.scale
    local pad_x = s(16)
    local inner_w = sw - pad_x * 2
    local chapters = Cache.bookChapters(book.book_id)
    local cmt_total, bytes_total = 0, 0
    for _i, ch in ipairs(chapters) do
        cmt_total = cmt_total + (ch.comments or 0)
        bytes_total = bytes_total + (ch.bytes or 0)
    end
    local btasks = CacheQueue.tasksForBook(book.book_id)
    local latest_task = btasks[1]

    local top_col = VerticalGroup:new{
        align = "left",
        TextWidget:new{
            text = string.format("已缓存 %d 章 · 评论 %d 段 · 约 %s",
                #chapters, cmt_total, Cache.formatBytes(bytes_total)),
            face = Font:getFace("smallinfofontbold", 15),
            max_width = inner_w,
        },
    }

    if latest_task then
        top_col[#top_col + 1] = VerticalSpan:new{ width = s(4) }
        top_col[#top_col + 1] = TextWidget:new{
            text = "任务: " .. taskProgressText(latest_task) .. " (" .. (STATE_LABEL[latest_task.state] or "") .. ")",
            face = Font:getFace("x_smallinfofont", 14),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = inner_w,
        }
    end

    local bw = math.floor((inner_w - s(12)) / 3)
    top_col[#top_col + 1] = VerticalSpan:new{ width = s(8) }
    top_col[#top_col + 1] = HorizontalGroup:new{
        align = "center",
        UIKit.flatButton{
            text = "批量缓存", width = bw, compact = true, filled = true, show_parent = home,
            callback = function() CachePanel.openBatchDialog(home, book, nil, nil) end,
        },
        HorizontalSpan:new{ width = s(6) },
        UIKit.flatButton{
            text = "清本书评论", width = bw, compact = true, show_parent = home,
            callback = function()
                confirm("清理《" .. book.title .. "》所有已缓存评论？", function()
                    Cache.clearBookComments(book.book_id)
                    home:refresh()
                end)
            end,
        },
        HorizontalSpan:new{ width = s(6) },
        UIKit.flatButton{
            text = "清本书全部", width = bw, compact = true, show_parent = home,
            callback = function()
                confirm("清空《" .. book.title .. "》全部本地缓存？", function()
                    Cache.clearBook(book.book_id)
                    home.cache_book = nil
                    home.cache_page = 1
                    home:refresh()
                end)
            end,
        },
    }

    -- If this book has an active/paused/failed task, show quick task control row right here.
    if latest_task and latest_task.state ~= "done" then
        local tw = math.floor((inner_w - s(6)) / 2)
        local is_p = latest_task.state == "paused"
        top_col[#top_col + 1] = VerticalSpan:new{ width = s(6) }
        top_col[#top_col + 1] = HorizontalGroup:new{
            align = "center",
            UIKit.flatButton{
                text = is_p and "继续任务" or "暂停任务", width = tw, compact = true, show_parent = home,
                callback = function()
                    if is_p then CacheQueue.resumeTask(latest_task.id) else CacheQueue.pauseTask(latest_task.id) end
                    home:refresh()
                end,
            },
            HorizontalSpan:new{ width = s(6) },
            UIKit.flatButton{
                text = "重试失败项", width = tw, compact = true,
                enabled = (latest_task.ch_failed or 0) > 0 or latest_task.state == "failed",
                show_parent = home,
                callback = function()
                    CacheQueue.retryTask(latest_task.id)
                    home:refresh()
                end,
            },
        }
    end

    local top_box = FrameContainer:new{
        width = sw, padding_left = pad_x, padding_right = pad_x,
        padding_top = s(10), padding_bottom = s(10),
        margin = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE, top_col,
    }
    local top_h = top_box:getSize().h + s(1)
    local row_h = s(50)
    local per = math.max(1, math.floor((bh - top_h - s(4)) / row_h))
    local total_p = math.max(1, math.ceil(math.max(1, #chapters) / per))
    home.cache_page = math.max(1, math.min(home.cache_page or 1, total_p))

    local col = VerticalGroup:new{ align = "left", top_box, UIKit.hairline(sw, Blitbuffer.COLOR_GRAY) }
    if #chapters == 0 then
        col[#col + 1] = FrameContainer:new{
            width = sw, padding = s(20), bordersize = 0, background = Blitbuffer.COLOR_WHITE,
            TextWidget:new{
                text = "本书暂无已缓存章节，点击上方「批量缓存」即可开始下载。",
                face = Font:getFace("smallinfofont", 16),
                max_width = inner_w,
            },
        }
    else
        for i = (home.cache_page - 1) * per + 1, math.min(#chapters, home.cache_page * per) do
            local ch = chapters[i]
            local tag = ch.comments > 0
                and string.format("%d段评 · %s", ch.comments, Cache.formatBytes(ch.bytes))
                or Cache.formatBytes(ch.bytes)
            col[#col + 1] = UIKit.SettingRow:new{
                width = sw, single_line = true, row_height = 49, inset = 16,
                label = ch.title,
                trailing = TextWidget:new{
                    text = tag,
                    face = Font:getFace("x_smallinfofont", 13),
                    fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                },
                callback = function()
                    home:closeSelf()
                    require("qidian.reader"):open(book.book_id, ch.chapter_id, book.title, false)
                end,
                hold_callback = function()
                    local dlg
                    dlg = ButtonDialog:new{
                        title = ch.title or "",
                        buttons = {
                            {{ text = "按设置重新缓存本章（含评论）", callback = function()
                                UIManager:close(dlg)
                                CachePanel.cacheSingleChapter(home, book, ch)
                            end }},
                            {{ text = "删除已缓存章节", callback = function()
                                UIManager:close(dlg)
                                confirm("删除已缓存章节「" .. ch.title .. "」？", function()
                                    Cache.clearChapter(book.book_id, ch.chapter_id)
                                    home:refresh()
                                end)
                            end }},
                        },
                    }
                    UIManager:show(dlg)
                end,
            }
            col[#col + 1] = UIKit.hairline(sw, Blitbuffer.COLOR_LIGHT_GRAY)
        end
    end

    home.pagination = {
        page = home.cache_page, total = total_p, page_size = per, item_count = #chapters,
        go = function(n) home.cache_page = n; home:refresh() end,
    }
    return FrameContainer:new{
        width = sw, height = bh, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE, col,
    }
end

-- Build Sub-view 2 (Level 1): Hierarchical Novel List
local function buildBooksView(home, sw, bh, seg_bar, seg_h)
    local s = UIKit.scale
    local pad_x = s(16)
    local inner_w = sw - pad_x * 2
    local st = Cache.stats()

    -- Merge shelf books that have active queue tasks even if not yet on disk.
    local by_id = {}
    local list = {}
    for _i, b in ipairs(st.books) do
        by_id[tostring(b.book_id)] = b
        list[#list + 1] = b
    end
    for _i, t in ipairs(CacheQueue.list()) do
        if not by_id[tostring(t.book_id)] then
            local rec = {
                book_id = tostring(t.book_id), title = t.book_title,
                chapters = 0, comments = 0, bytes = 0, has_toc = false,
            }
            by_id[rec.book_id] = rec
            list[#list + 1] = rec
        end
    end

    local summary_box = FrameContainer:new{
        width = sw, padding_left = pad_x, padding_right = pad_x,
        padding_top = s(8), padding_bottom = s(8),
        margin = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE,
        TextWidget:new{
            text = string.format("总占用 %s · %d 本书 · 章节 %d · 评论 %d 段",
                Cache.formatBytes(st.total_bytes), #list, st.chapter_count, st.comment_count),
            face = Font:getFace("x_smallinfofont", 14),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = inner_w,
        },
    }

    local top_h = seg_h + summary_box:getSize().h + s(2)
    local row_h = s(74)
    local per = math.max(1, math.floor((bh - top_h - s(4)) / row_h))
    local total_p = math.max(1, math.ceil(math.max(1, #list) / per))
    home.cache_page = math.max(1, math.min(home.cache_page or 1, total_p))

    local col = VerticalGroup:new{
        align = "left", seg_bar, UIKit.hairline(sw, Blitbuffer.COLOR_LIGHT_GRAY),
        summary_box, UIKit.hairline(sw, Blitbuffer.COLOR_GRAY),
    }

    if #list == 0 then
        col[#col + 1] = FrameContainer:new{
            width = sw, padding = s(20), bordersize = 0, background = Blitbuffer.COLOR_WHITE,
            TextWidget:new{
                text = "暂无按小说分类的本地缓存。",
                face = Font:getFace("smallinfofont", 16),
                max_width = inner_w,
            },
        }
    else
        for i = (home.cache_page - 1) * per + 1, math.min(#list, home.cache_page * per) do
            local b = list[i]
            local thumb = Cache.hasCover(b.book_id)
                and ImageWidget:new{
                    original_in_nightmode = true, file = Cache.coverPath(b.book_id),
                    width = s(44), height = s(60), scale_factor = 0,
                }
                or UIKit.icon("book.opened", 26)
            local btasks = CacheQueue.tasksForBook(b.book_id)
            local t_line = nil
            if btasks[1] then
                t_line = string.format("任务[%s]: %s",
                    STATE_LABEL[btasks[1].state] or "", taskProgressText(btasks[1]))
            end
            col[#col + 1] = UIKit.SettingRow:new{
                width = sw, row_height = 73, inset = 12, leading_width = 54,
                leading = thumb,
                label = b.title,
                value = string.format("已缓存 %d 章 · 评论 %d 段 · %s",
                    b.chapters, b.comments or 0, Cache.formatBytes(b.bytes)),
                detail_line = t_line,
                callback = function()
                    home.cache_book = b
                    home.cache_page = 1
                    home:refresh()
                end,
            }
            col[#col + 1] = UIKit.hairline(sw, Blitbuffer.COLOR_LIGHT_GRAY)
        end
    end

    home.pagination = {
        page = home.cache_page, total = total_p, page_size = per, item_count = #list,
        go = function(n) home.cache_page = n; home:refresh() end,
    }
    return FrameContainer:new{
        width = sw, height = bh, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE, col,
    }
end

-- Main entry for Home's "cache" tab.
function CachePanel.build(home, sw, bh)
    if home.cache_book then
        return buildBookDetailView(home, sw, bh, home.cache_book)
    end
    local s = UIKit.scale
    local pad_x = s(16)
    local inner_w = sw - pad_x * 2
    local sub = home.cache_sub or "queue"
    local bw = math.floor((inner_w - s(8)) / 2)
    local tasks = CacheQueue.list()
    local st = Cache.stats()

    local seg_bar = FrameContainer:new{
        width = sw, padding_left = pad_x, padding_right = pad_x,
        padding_top = s(8), padding_bottom = s(8),
        margin = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE,
        HorizontalGroup:new{
            align = "center",
            UIKit.flatButton{
                text = string.format("缓存任务 (%d)", #tasks),
                width = bw, compact = true, filled = (sub == "queue"), show_parent = home,
                callback = function()
                    home.cache_sub = "queue"
                    home.cache_page = 1
                    home:refresh()
                end,
            },
            HorizontalSpan:new{ width = s(8) },
            UIKit.flatButton{
                text = string.format("按小说管理 (%d)", #st.books),
                width = bw, compact = true, filled = (sub == "books"), show_parent = home,
                callback = function()
                    home.cache_sub = "books"
                    home.cache_page = 1
                    home:refresh()
                end,
            },
        },
    }
    local seg_h = seg_bar:getSize().h
    if sub == "books" then
        return buildBooksView(home, sw, bh, seg_bar, seg_h)
    end
    return buildQueueView(home, sw, bh, seg_bar, seg_h)
end

return CachePanel
