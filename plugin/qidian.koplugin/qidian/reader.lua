-- Chapter fetching, local cache, optional comment pre-caching, inline tags with in-tag loading state.
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")

local Api = require("qidian.api")
local Async = require("qidian.async")
local Cache = require("qidian.cache")
local CommentView = require("qidian.comment_view")
local Config = require("qidian.config")
local UIKit = require("qidian.ui_kit")
local _ = require("gettext")

local Screen = Device.screen
local Reader = {}

-- ---- Lightweight non-blocking toast (used for brief error notifications)
local active_toast = nil
local toast_timer = nil

local function hideToast()
    if toast_timer then UIManager:unschedule(toast_timer); toast_timer = nil end
    if active_toast then
        local d = active_toast.dimen
        UIManager:close(active_toast, "ui", d)
        active_toast = nil
    end
end

local function showToast(text, auto_hide_s)
    hideToast()
    local s = UIKit.scale
    local lbl = TextWidget:new{
        text = tostring(text or ""),
        face = Font:getFace("smallinfofont", 15),
        max_width = math.floor(Screen:getWidth() * 0.65),
    }
    local frame = FrameContainer:new{
        padding_left = s(12), padding_right = s(12),
        padding_top = s(7), padding_bottom = s(7),
        margin = 0, bordersize = s(1),
        color = Blitbuffer.COLOR_BLACK, background = Blitbuffer.COLOR_WHITE,
        lbl,
    }
    local sz = frame:getSize()
    local x = s(14)
    local y = Screen:getHeight() - sz.h - s(14)
    local box = WidgetContainer:new{ dimen = Geom:new{ x = x, y = y, w = sz.w, h = sz.h }, frame }
    active_toast = box
    UIManager:show(box, "ui", box.dimen, x, y)
    if auto_hide_s and auto_hide_s > 0 then
        toast_timer = function() toast_timer = nil; hideToast() end
        UIManager:scheduleIn(auto_hide_s, toast_timer)
    end
end

local function esc(s)
    return (tostring(s):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
end

-- Dynamic CSS snippet for inline comment tag visibility & border-only state styles.
-- `text-indent:0` is essential because `inline-block` inherits `p { text-indent: 2em }` in CREngine!
local function commentTagCssRule()
    if not Config:getCommentEnabled() then
        return "/*QD_CMT_STYLE*/a.qd-cmt{display:none;}/*QD_CMT_END*/"
    end
    return "/*QD_CMT_STYLE*/"
        .. "a.qd-cmt{display:inline-block;text-indent:0;min-width:1.9em;text-align:center;font-family:sans-serif;font-size:0.82em;line-height:1.15;vertical-align:0.06em;text-decoration:none;border:1px dashed #777;border-radius:3px;padding:0 3px;margin-left:4px;background:#fff;color:#333;}"
        .. "a.qd-cmt.loading{border:1px dashed #000;background:#fff;color:#000;}"
        .. "a.qd-cmt.cached{border:1px solid #222;background:#fff;color:#000;}"
        .. "/*QD_CMT_END*/"
end

-- Build compact inline comment tag markup for state: "idle" | "loading" | "cached".
-- Numbers > 99 display as "99+"; loading displays as "---" (same 3-char width).
local function formatCommentCount(n)
    n = tonumber(n) or 0
    if n > 99 then return "99+" end
    return tostring(n)
end

local function commentLinkHtml(seg, count, state)
    local cls, label
    if state == "loading" then
        cls = "qd-cmt loading"
        label = "---"
    elseif state == "cached" then
        cls = "qd-cmt cached"
        label = formatCommentCount(count)
    else
        cls = "qd-cmt"
        label = formatCommentCount(count)
    end
    return string.format(
        '<a class="%s" role="doc-noteref" href="qidian-para:#%d">%s</a>',
        cls, tonumber(seg) or -1, label)
end

local FONT_CSS_FORMAT = {
    woff2 = "woff2",
    woff = "woff",
    ttf = "truetype",
    otf = "opentype",
}

-- Build chapter HTML (or XHTML for font-encrypted EPUB chapters) with inline comment tags.
-- Uncached tags have a dashed border; cached tags have a solid border (no dark background fill).
local function buildHtml(ch, book_id)
    local fonts = type(ch.fonts) == "table" and ch.fonts or {}
    local is_epub = #fonts > 0
    local font_css_parts = {}
    for i, f in ipairs(fonts) do
        if type(f) == "table" and f.family and f.file then
            local fam = tostring(f.family):gsub('"', "")
            local fmt = FONT_CSS_FORMAT[f.format] or "truetype"
            font_css_parts[#font_css_parts + 1] = string.format(
                '@font-face{font-family:"%s";src:url("%s") format("%s");}',
                fam, tostring(f.file), fmt)
            font_css_parts[#font_css_parts + 1] = string.format(
                '.qd-f%d{font-family:"%s";}',
                i - 1, fam)
        end
    end
    local css = '<style>'
        .. table.concat(font_css_parts)
        .. 'h2{font-size:1.25em;margin:0 0 0.6em 0;}'
        .. 'p{text-indent:2em;margin:0.45em 0;}'
        .. commentTagCssRule()
        .. '</style>'
    local bid = book_id or ch.book_id
    local cid = ch.chapter_id
    local function st(seg)
        return (Config:getCacheIncludeComments() and bid and cid and Cache.getComments(bid, cid, seg, 1))
            and "cached" or "idle"
    end
    local total = tonumber(Api.nz(ch.total_reviews)) or 0
    local chap_tag = total > 0 and commentLinkHtml(-1, total, st(-1)) or ""
    local out
    if is_epub then
        out = {
            '<?xml version="1.0" encoding="utf-8"?>\n',
            '<html xmlns="http://www.w3.org/1999/xhtml"><head><meta charset="utf-8"/><title>',
            esc(ch.title), '</title>', css, '</head><body><h2>', esc(ch.title), chap_tag, '</h2>',
        }
    else
        out = { '<html><head><meta charset="utf-8"><title>', esc(ch.title),
            '</title>', css, '</head><body><h2>', esc(ch.title), chap_tag, '</h2>' }
    end
    for _i, p in ipairs(ch.paragraphs or {}) do
        local n = tonumber(Api.nz(p.review_count)) or 0
        local tag = n > 0 and commentLinkHtml(p.index, n, st(p.index)) or ""
        local body = (is_epub and type(p.html) == "string" and p.html ~= "") and p.html or esc(p.text)
        out[#out + 1] = "<p>" .. body .. tag .. "</p>"
    end
    out[#out + 1] = "</body></html>"
    return table.concat(out)
end

-- Update a specific inline tag in the local chapter file ("idle" | "loading" | "cached").
local function updateTagState(book_id, cid, seg, count, state)
    local _p, meta = Cache.getChapter(book_id, cid)
    local is_epub = meta and meta.is_epub == true
    local src_path = is_epub and Cache.chapterXhtmlPath(book_id, cid) or Cache.chapterHtmlPath(book_id, cid)
    local f = io.open(src_path, "r")
    if not f then return false end
    local html = f:read("*a")
    f:close()
    local seg_s = tostring(tonumber(seg) or -1):gsub("%-", "%%-")
    local pat = '<a class="[^"]*" role="doc%-noteref" href="qidian%-para:#' .. seg_s .. '">.-</a>'
    local repl = commentLinkHtml(seg, count, state)
    local updated, n = html:gsub(pat, function() return repl end, 1)
    if n == 0 or updated == html then return false end
    local wf = io.open(src_path, "w")
    if not wf then return false end
    wf:write(updated)
    wf:close()
    if is_epub then
        Cache.repackChapterEpub(book_id, cid, updated, meta)
    end
    return true
end

-- Apply current comment_enabled CSS to all locally cached chapter HTML/EPUBs immediately.
function Reader.syncCommentTagStyle()
    local rule = commentTagCssRule()
    local ch_root = Cache.root() .. "/chapters"
    if lfs.attributes(ch_root, "mode") == "directory" then
        for bid in lfs.dir(ch_root) do
            if bid ~= "." and bid ~= ".." then
                local bdir = ch_root .. "/" .. bid
                if lfs.attributes(bdir, "mode") == "directory" then
                    for fname in lfs.dir(bdir) do
                        local cid_x = fname:match("^(.+)%.xhtml$")
                        if fname:match("%.html$") or cid_x then
                            local p = bdir .. "/" .. fname
                            local f = io.open(p, "r")
                            if f then
                                local html = f:read("*a"); f:close()
                                local updated, n = html:gsub("/%*QD_CMT_STYLE%*/.-/%*QD_CMT_END%*/",
                                    function() return rule end, 1)
                                if n > 0 and updated ~= html then
                                    local wf = io.open(p, "w")
                                    if wf then wf:write(updated); wf:close() end
                                    if cid_x then
                                        local _ep, meta = Cache.getChapter(bid, cid_x)
                                        if meta and meta.is_epub then
                                            Cache.repackChapterEpub(bid, cid_x, updated, meta)
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    local ReaderUI = require("apps/reader/readerui")
    local Patches = require("qidian.patches")
    if ReaderUI.instance and Patches.isQidianDoc(ReaderUI.instance) and ReaderUI.instance.reloadDocument then
        ReaderUI.instance:reloadDocument(nil, true)
    end
end

local function makeMeta(book_id, ch, book_title)
    local paras = {}
    for _i, p in ipairs(ch.paragraphs or {}) do
        local n = tonumber(Api.nz(p.review_count)) or 0
        if n > 0 then
            paras[#paras + 1] = {
                index = p.index,
                count = n,
                is_hot = p.is_hot == true,
                text = p.text:sub(1, 60),
            }
        end
    end
    return {
        book_id = tostring(book_id),
        chapter_id = tostring(ch.chapter_id),
        title = ch.title,
        book_title = book_title,
        prev = Api.nz(ch.prev_chapter_id),
        next = Api.nz(ch.next_chapter_id),
        paragraphs = paras,
        total_reviews = tonumber(Api.nz(ch.total_reviews)) or 0,
        chap_is_hot = ch.chap_is_hot == true,
        encrypted = ch.encrypted == true,
        decoded_from_encrypted = ch.decoded_from_encrypted == true,
        fonts = type(ch.fonts) == "table" and #ch.fonts > 0 and ch.fonts or nil,
        font_mode = ch.font_mode,
    }
end

local function countForSegment(cur, seg)
    if tonumber(seg) == -1 then return tonumber(cur and cur.total_reviews) or 0 end
    for _i, p in ipairs(cur and cur.paragraphs or {}) do
        if tonumber(p.index) == tonumber(seg) then return tonumber(p.count) or 0 end
    end
    return 0
end

local function nextChapterIds(book_id, chapter_id, fallback_next, count)
    local ids = {}
    local toc = Cache.getToc(book_id)
    if toc and toc.volumes then
        local flat = {}
        for _i, v in ipairs(toc.volumes) do
            for _j, ch in ipairs(v.chapters or {}) do
                flat[#flat + 1] = tostring(ch.chapter_id)
            end
        end
        local target = tostring(chapter_id)
        for i, cid in ipairs(flat) do
            if cid == target then
                for k = 1, count do
                    if flat[i + k] then ids[#ids + 1] = flat[i + k] end
                end
                break
            end
        end
    end
    if #ids == 0 and fallback_next then ids[1] = tostring(fallback_next) end
    return ids
end

-- Build list of uncached comment segments matching hot / min_count filter.
local function pickSegmentsToCache(book_id, cid, meta)
    if not Config:getCacheIncludeComments() then return {} end
    local mode = Config:getCommentCacheMode()
    local min_cnt = Config:getCommentMinCount()
    local function match(cnt, hot)
        if (cnt or 0) <= 0 then return false end
        if mode == "all" then return true end
        if mode == "hot" then return hot == true end
        if mode == "count" then return cnt >= min_cnt end
        return (hot == true) or (cnt >= min_cnt)
    end
    local list = {}
    local total = tonumber(meta.total_reviews) or 0
    if match(total, meta.chap_is_hot) and not Cache.getComments(book_id, cid, -1, 1) then
        list[#list + 1] = { seg = -1, count = total }
    end
    local sorted = {}
    for _i, p in ipairs(meta.paragraphs or {}) do
        if match(tonumber(p.count) or 0, p.is_hot == true) then
            sorted[#sorted + 1] = p
        end
    end
    table.sort(sorted, function(a, b) return (a.count or 0) > (b.count or 0) end)
    for _i, p in ipairs(sorted) do
        if not Cache.getComments(book_id, cid, p.index, 1) then
            list[#list + 1] = { seg = p.index, count = p.count }
        end
    end
    return list
end

local prefetch_gen = 0
local prefetch_handle = nil

-- Silently cache comments for one chapter in background, then call `on_done()`.
local function cacheChapterComments(my_gen, book_id, cid, meta, on_done)
    local segs = pickSegmentsToCache(book_id, cid, meta)
    if #segs == 0 then
        if on_done then on_done() end
        return
    end
    local function nextSeg(idx)
        if my_gen ~= prefetch_gen then return end
        if idx > #segs then
            if on_done then on_done() end
            return
        end
        local item = segs[idx]
        if Cache.getComments(book_id, cid, item.seg, 1) then
            nextSeg(idx + 1)
            return
        end
        prefetch_handle = Async.run(function()
            return Api.comments(book_id, cid, item.seg, 1, false)
        end, function(ok, r)
            prefetch_handle = nil
            if my_gen ~= prefetch_gen then return end
            if ok and r then
                Cache.saveComments(book_id, cid, item.seg, 1, r)
                updateTagState(book_id, cid, item.seg, r.total or item.count, "cached")
            end
            if idx < #segs then
                UIManager:scheduleIn(1.5, function() nextSeg(idx + 1) end)
            elseif on_done then
                on_done()
            end
        end, { background = true, timeout_s = 45 })
    end
    nextSeg(1)
end

-- Background task: cache current chapter's comments (if enabled) + prefetch next N chapters (with comments if enabled).
local function scheduleBackgroundWork(meta)
    prefetch_gen = prefetch_gen + 1
    if prefetch_handle then prefetch_handle.cancel(); prefetch_handle = nil end

    local inc_cmt = Config:getCacheIncludeComments()
    local do_prefetch = Config:getPrefetch()
    if not inc_cmt and not do_prefetch then return end

    local my_gen = prefetch_gen

    local function runNextChapters()
        if my_gen ~= prefetch_gen or not do_prefetch then return end
        local count = Config:getPrefetchCount()
        local targets = nextChapterIds(meta.book_id, meta.chapter_id, meta.next, count)
        local function stepChapter(idx)
            if my_gen ~= prefetch_gen or idx > #targets then return end
            local cur = Config:getCurrent()
            if not cur or tostring(cur.book_id) ~= tostring(meta.book_id) then return end
            local cid = targets[idx]
            local _p, cached_meta = Cache.getChapter(meta.book_id, cid)
            if cached_meta then
                if inc_cmt then
                    cacheChapterComments(my_gen, meta.book_id, cid, cached_meta, function()
                        UIManager:scheduleIn(3, function() stepChapter(idx + 1) end)
                    end)
                else
                    stepChapter(idx + 1)
                end
                return
            end
            prefetch_handle = Async.run(function()
                local ch, err = Api.chapter(meta.book_id, cid, false)
                if not ch then return nil, err end
                local cmeta = makeMeta(meta.book_id, ch, meta.book_title)
                local p, serr = Cache.saveChapter(meta.book_id, cid, buildHtml(ch, meta.book_id), cmeta)
                if not p then return nil, serr end
                return cmeta
            end, function(ok, cmeta)
                prefetch_handle = nil
                if my_gen ~= prefetch_gen then return end
                if ok and cmeta then
                    if inc_cmt then
                        UIManager:scheduleIn(1.5, function()
                            cacheChapterComments(my_gen, meta.book_id, cid, cmeta, function()
                                UIManager:scheduleIn(3, function() stepChapter(idx + 1) end)
                            end)
                        end)
                        return
                    end
                end
                if idx < #targets then
                    UIManager:scheduleIn(4, function() stepChapter(idx + 1) end)
                end
            end, { background = true, timeout_s = 60 })
        end
        stepChapter(1)
    end

    UIManager:scheduleIn(5, function()
        if my_gen ~= prefetch_gen then return end
        if inc_cmt then
            cacheChapterComments(my_gen, meta.book_id, meta.chapter_id, meta, function()
                UIManager:scheduleIn(3, runNextChapters)
            end)
        else
            runNextChapters()
        end
    end)
end

local function openLocal(book_id, chapter_id, path, meta)
    Config:setProgress(book_id, { chapter_id = tostring(chapter_id), title = meta.title })
    Config:setCurrent(meta)

    local ReaderUI = require("apps/reader/readerui")
    if ReaderUI.instance then
        ReaderUI.instance:switchDocument(path)
    else
        local FileManager = require("apps/filemanager/filemanager")
        if FileManager.instance then FileManager.instance:onClose() end
        ReaderUI:showReader(path)
    end
    scheduleBackgroundWork(meta)
end

function Reader:open(book_id, chapter_id, book_title, force_refresh)
    if not force_refresh then
        local path, meta = Cache.getChapter(book_id, chapter_id)
        if path and meta then
            openLocal(book_id, chapter_id, path, meta)
            return
        end
    end
    local label = force_refresh and _("正在强制刷新本章…") or _("正在加载章节…")
    Api.async(function()
        local ch, err, code = Api.chapter(book_id, chapter_id, force_refresh)
        if not ch then return nil, err, code end
        local path, meta = Cache.saveChapter(book_id, chapter_id, buildHtml(ch, book_id),
            makeMeta(book_id, ch, book_title))
        if not path then return nil, tostring(meta) end
        return { path = path, meta = meta }
    end, label, function(res, err, code)
        if not res or not res.path then
            if code == "locked" then
                local ch_title
                local toc = Cache.getToc(book_id)
                if toc and type(toc.volumes) == "table" then
                    local target = tostring(chapter_id)
                    for _i, v in ipairs(toc.volumes) do
                        for _j, citem in ipairs(v.chapters or {}) do
                            if tostring(citem.chapter_id) == target then
                                ch_title = citem.title
                                break
                            end
                        end
                        if ch_title then break end
                    end
                end
                local ConfirmBox = require("ui/widget/confirmbox")
                local self_ref = self
                UIManager:show(ConfirmBox:new{
                    text = _("该章节为 VIP 未订阅章节，是否通过 Mac 浏览器获取单章订阅报价？"),
                    ok_text = _("获取报价"),
                    cancel_text = _("取消"),
                    ok_callback = function()
                        require("qidian.subscribe").start({
                            book_id = book_id,
                            chapter_id = chapter_id,
                            book_title = book_title,
                            chapter_title = ch_title,
                            on_unlocked = function()
                                self_ref:open(book_id, chapter_id, book_title, true)
                            end,
                        })
                    end,
                })
                return
            end
            UIManager:show(InfoMessage:new{ text = _("章节加载失败: ") .. tostring(err) })
            return
        end
        openLocal(book_id, chapter_id, res.path, res.meta)
    end)
end

function Reader:refreshCurrent()
    local cur = Config:getCurrent()
    if not cur then
        UIManager:show(InfoMessage:new{ text = _("当前没有打开的起点章节") })
        return
    end
    self:open(cur.book_id, cur.chapter_id, cur.book_title, true)
end

local function tocNeighbor(book_id, chapter_id, dir)
    local toc = Cache.getToc(book_id)
    if not toc or not toc.volumes then return nil end
    local flat = {}
    for _i, v in ipairs(toc.volumes) do
        for _j, ch in ipairs(v.chapters or {}) do flat[#flat + 1] = tostring(ch.chapter_id) end
    end
    local target = tostring(chapter_id)
    for i, cid in ipairs(flat) do
        if cid == target then return dir == "next" and flat[i + 1] or flat[i - 1] end
    end
    return nil
end

function Reader:step(dir)
    local cur = Config:getCurrent()
    if not cur then
        UIManager:show(InfoMessage:new{ text = _("当前没有打开的起点章节") })
        return
    end
    local cid = cur[dir] or tocNeighbor(cur.book_id, cur.chapter_id, dir)
    if not cid then
        UIManager:show(InfoMessage:new{ text = dir == "next" and _("已是最后一章") or _("已是第一章") })
        return
    end
    self:open(cur.book_id, cid, cur.book_title, false)
end

-- ---- Non-blocking, zero-flash inline loading badge ("---") + auto-popup side-sheet comments
local comment_handle = nil
local comment_gen = 0
local loading_rect = nil
local showComments

local function currentPage()
    local ReaderUI = require("apps/reader/readerui")
    local ui = ReaderUI.instance
    if ui and ui.view and ui.view.state then return ui.view.state.page end
    return nil
end

-- Clear non-modal "---" badge by dirtying only its tiny rect (no modal stack, no full-screen flash).
local function hideLoadingBadge(repaint)
    if not loading_rect then return end
    local r = loading_rect
    loading_rect = nil
    if repaint ~= false then
        local ReaderUI = require("apps/reader/readerui")
        if ReaderUI.instance then
            UIManager:setDirty(ReaderUI.instance, "ui", r)
        end
    end
end

-- Paint "---" directly onto Screen.bb WITHOUT UIManager:show(), so page turning & gestures are NEVER blocked!
local function showLoadingBadge(box)
    hideLoadingBadge(true)
    if not box then return end
    local s = UIKit.scale
    local lbl = TextWidget:new{
        text = "---",
        face = Font:getFace("smallinfofont", 13),
        fgcolor = Blitbuffer.COLOR_BLACK,
    }
    local frame = FrameContainer:new{
        width = math.max(box.w + s(4), lbl:getSize().w + s(8)),
        height = math.max(box.h + s(2), lbl:getSize().h + s(4)),
        padding = 0, margin = 0, bordersize = s(1),
        color = Blitbuffer.COLOR_BLACK, background = Blitbuffer.COLOR_WHITE,
        require("ui/widget/container/centercontainer"):new{
            dimen = Geom:new{
                w = math.max(box.w + s(2), lbl:getSize().w + s(6)),
                h = math.max(box.h, lbl:getSize().h + s(2)),
            },
            lbl,
        },
    }
    local sz = frame:getSize()
    local x = math.max(0, math.min(Screen:getWidth() - sz.w, math.floor(box.x + (box.w - sz.w) / 2)))
    local y = math.max(0, math.min(Screen:getHeight() - sz.h, math.floor(box.y + (box.h - sz.h) / 2)))
    frame:paintTo(Screen.bb, x, y)
    Screen:refreshUI(x, y, sz.w, sz.h)
    loading_rect = Geom:new{ x = x, y = y, w = sz.w, h = sz.h }
end

local reply_handle = nil
local load_more_handle = nil

local function openReplyViewer(cur, segment, parent_c, r)
    local bid, cid = cur.book_id, cur.chapter_id
    local rid = tostring(Api.nz(parent_c.root_id) or Api.nz(parent_c.id) or "")
    local use_cache = Config:getCacheIncludeComments()
    local r_more_handle = nil
    local viewer = CommentView:new{
        title = _("子评论"),
        comments = r.comments or {},
        total = tonumber(r.total) or tonumber(parent_c.reply_count) or #(r.comments or {}),
        api_page = tonumber(r.page) or 1,
        has_more = r.has_more == true,
        is_replies = true,
        parent_comment = parent_c,
        on_refresh = function()
            if reply_handle then reply_handle.cancel(); reply_handle = nil end
            showToast("正在刷新子评论…", 10)
            reply_handle = Async.run(function()
                return Api.replies(bid, cid, rid, segment, 1, true)
            end, function(ok, nr, err)
                reply_handle = nil
                hideToast()
                if not ok or not nr then
                    showToast("刷新子评论失败: " .. tostring(err or "网络错误"), 3)
                    return
                end
                if use_cache then Cache.saveReplies(bid, cid, rid, nr) end
                openReplyViewer(cur, segment, parent_c, nr)
            end, { timeout_s = 35 })
        end,
        on_load_more = function(next_page, view)
            if r_more_handle then r_more_handle.cancel(); r_more_handle = nil end
            r_more_handle = Async.run(function()
                return Api.replies(bid, cid, rid, segment, next_page, false)
            end, function(ok, nr, err)
                r_more_handle = nil
                if not ok or not nr then
                    view:setLoadError("加载子评论失败: " .. tostring(err or "网络错误"))
                    return
                end
                view:appendPage(nr.comments or {}, nr.total, nr.has_more == true, nr.page or next_page)
                if use_cache then
                    Cache.saveReplies(bid, cid, rid, {
                        root_id = rid,
                        page = view.api_page,
                        total = view.total,
                        has_more = view.has_more,
                        comments = view.comments,
                    })
                end
            end, { timeout_s = 35 })
        end,
        on_dismiss = function()
            if r_more_handle then r_more_handle.cancel(); r_more_handle = nil end
        end,
    }
    viewer:show()
end

local function fetchAndOpenReplies(cur, segment, parent_c)
    local bid, cid = cur.book_id, cur.chapter_id
    local rid = tostring(Api.nz(parent_c.root_id) or Api.nz(parent_c.id) or "")
    if rid == "" then return end
    local use_cache = Config:getCacheIncludeComments()
    if use_cache then
        local cached = Cache.getReplies(bid, cid, rid)
        if cached and cached.comments then
            openReplyViewer(cur, segment, parent_c, cached)
            return
        end
    end
    if reply_handle then reply_handle.cancel(); reply_handle = nil end
    showToast("正在加载子评论…", 15)
    reply_handle = Async.run(function()
        return Api.replies(bid, cid, rid, segment, 1, false)
    end, function(ok, r, err)
        reply_handle = nil
        hideToast()
        if not ok or not r then
            showToast("获取子评论失败: " .. tostring(err or "网络错误"), 3)
            return
        end
        if use_cache then Cache.saveReplies(bid, cid, rid, r) end
        openReplyViewer(cur, segment, parent_c, r)
    end, { timeout_s = 35 })
end

local function openCommentViewer(cur, segment, title, r, box)
    local bid, cid = cur.book_id, cur.chapter_id
    local use_cache = Config:getCacheIncludeComments()
    local viewer = CommentView:new{
        title = title,
        comments = r.comments or {},
        total = r.total or #(r.comments or {}),
        api_page = tonumber(r.page) or 1,
        has_more = r.has_more == true,
        on_refresh = function()
            showComments(cur, segment, title, true, box)
        end,
        on_open_replies = function(c)
            fetchAndOpenReplies(cur, segment, c)
        end,
        on_load_more = function(next_page, view)
            if load_more_handle then load_more_handle.cancel(); load_more_handle = nil end
            load_more_handle = Async.run(function()
                return Api.comments(bid, cid, segment, next_page, false)
            end, function(ok, nr, err)
                load_more_handle = nil
                if not ok or not nr then
                    view:setLoadError("加载下一页失败: " .. tostring(err or "网络错误"))
                    return
                end
                view:appendPage(nr.comments or {}, nr.total, nr.has_more == true, nr.page or next_page)
                if use_cache then
                    Cache.saveComments(bid, cid, segment, view.api_page, {
                        segment = segment,
                        page = view.api_page,
                        total = view.total,
                        has_more = view.has_more,
                        comments = view.comments,
                    })
                end
            end, { timeout_s = 35 })
        end,
        on_dismiss = function()
            if load_more_handle then load_more_handle.cancel(); load_more_handle = nil end
            if reply_handle then reply_handle.cancel(); reply_handle = nil end
        end,
    }
    viewer:show()
end

showComments = function(cur, segment, title, force_refresh, box)
    local bid, cid = cur.book_id, cur.chapter_id
    local cnt = countForSegment(cur, segment)
    local use_cache = Config:getCacheIncludeComments()

    if not force_refresh and use_cache then
        local cached = Cache.getComments(bid, cid, segment, 1)
        if cached and cached.comments then
            -- Update disk HTML silently without reloading/flashing the page.
            updateTagState(bid, cid, segment, cached.total or cnt, "cached")
            openCommentViewer(cur, segment, title, cached, box)
            return
        end
    end

    -- Pause background prefetch while foreground user comment request runs so bridge isn't contended.
    if prefetch_handle then prefetch_handle.cancel(); prefetch_handle = nil end

    comment_gen = comment_gen + 1
    local my_gen = comment_gen
    if comment_handle then comment_handle.cancel(); comment_handle = nil end

    -- Non-blocking direct framebuffer "---" indicator over the tag (does NOT block page turning!).
    local start_page = currentPage()
    showLoadingBadge(box)

    comment_handle = Async.run(function()
        return Api.comments(bid, cid, segment, 1, force_refresh)
    end, function(ok, r, err)
        comment_handle = nil
        if my_gen ~= comment_gen then return end
        local now_cur = Config:getCurrent()
        local same_ch = now_cur and tostring(now_cur.chapter_id) == tostring(cid)
        local same_page = same_ch and (start_page == nil or currentPage() == start_page)
        hideLoadingBadge(same_page)
        hideToast()
        if not ok or not r then
            if same_page then
                showToast("获取评论失败: " .. tostring(err or "网络错误"), 3)
            end
            return
        end
        if use_cache then
            Cache.saveComments(bid, cid, segment, 1, r)
        end
        -- Update disk HTML silently so next open shows solid border natively (no full-screen flash now).
        updateTagState(bid, cid, segment, r.total or cnt, "cached")
        if same_page then
            openCommentViewer(now_cur, segment, title, r, box)
        end
    end, { timeout_s = 35 })
end

function Reader:showSegmentComments(segment, box)
    local cur = Config:getCurrent()
    if not cur then
        UIManager:show(InfoMessage:new{ text = _("当前没有打开的起点章节") })
        return
    end
    local seg = tonumber(segment) or -1
    local title = seg == -1 and _("章节评论") or ("段落 #" .. tostring(seg))
    showComments(cur, seg, title, false, box)
end

function Reader:showCommentMenu()
    local cur = Config:getCurrent()
    if not cur then
        UIManager:show(InfoMessage:new{ text = _("当前没有打开的起点章节") })
        return
    end
    local items = {
        {
            text = string.format("章节评论 (-1)  共%d条段评", cur.total_reviews or 0),
            mandatory = Cache.getComments(cur.book_id, cur.chapter_id, -1, 1) and _("已缓存") or nil,
            segment = -1,
        },
    }
    for _i, p in ipairs(cur.paragraphs or {}) do
        local has_c = Cache.getComments(cur.book_id, cur.chapter_id, p.index, 1) ~= nil
        items[#items + 1] = {
            text = string.format("#%d %s", p.index, p.text),
            mandatory = has_c and (tostring(p.count) .. " · 缓存") or tostring(p.count),
            segment = p.index,
        }
    end
    local menu
    menu = Menu:new{
        title = _("本章评论"),
        item_table = items,
        is_borderless = true,
        covers_fullscreen = true,
        onMenuSelect = function(_self, item)
            UIManager:close(menu)
            showComments(cur, item.segment,
                item.segment == -1 and _("章节评论") or ("段落 #" .. item.segment), false)
        end,
        close_callback = function() UIManager:close(menu) end,
    }
    UIManager:show(menu)
end

-- Export pure builders so cache_queue.lua writes identical HTML/meta/tags.
Reader.buildHtml = buildHtml
Reader.makeMeta = makeMeta
Reader.updateTagState = updateTagState
Reader.pickSegmentsToCache = pickSegmentsToCache

return Reader
