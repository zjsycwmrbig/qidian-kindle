-- Unified Suwayomi-aligned application shell:
-- Flat Header + Left Drawer + Top-aligned Body + Bottom Pager (with JumpDialog) + Bottom TabBar.
local Blitbuffer = require("ffi/blitbuffer")
local BottomContainer = require("ui/widget/container/bottomcontainer")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local OverlapGroup = require("ui/widget/overlapgroup")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local Api = require("qidian.api")
local Async = require("qidian.async")
local Cache = require("qidian.cache")
local CachePanel = require("qidian.cache_panel")
local CacheQueue = require("qidian.cache_queue")
local Config = require("qidian.config")
local Drawer = require("qidian.drawer")
local Heartbeat = require("qidian.heartbeat")
local StorePanel = require("qidian.store_panel")
local UIKit = require("qidian.ui_kit")
local _ = require("gettext")

local Screen = Device.screen

local TABS = {
    { id = "shelf", label = "书架", icon = "book.opened" },
    { id = "store", label = "书城", icon = "appbar.search" },
    { id = "cache", label = "缓存", icon = "appbar.filebrowser" },
    { id = "settings", label = "设置", icon = "appbar.settings" },
}

-- Helper: compute reading progress (done, total) from cached TOC if available.
local function bookProgress(book_id)
    local toc = Cache.getToc(book_id)
    if not toc or not toc.volumes then return nil, nil end
    local prog = Config:getProgress(book_id)
    local target = prog and tostring(prog.chapter_id) or nil
    local total, pos = 0, nil
    for _i, v in ipairs(toc.volumes) do
        for _j, ch in ipairs(v.chapters or {}) do
            total = total + 1
            if target and tostring(ch.chapter_id) == target then pos = total end
        end
    end
    return pos, total > 0 and total or nil
end

local function promptInput(title, value, hint, on_ok)
    local dlg
    dlg = InputDialog:new{
        title = title, input = value, input_hint = hint,
        buttons = {{
            { text = _("取消"), callback = function() UIManager:close(dlg) end },
            { text = _("保存"), is_enter_default = true, callback = function()
                local v = dlg:getInputText()
                UIManager:close(dlg)
                on_ok(v)
            end },
        }},
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

-- Compact Suwayomi-style BookTile (tight margins, 0.71 poster ratio, corner badges, tap + long-press).
local BookTile = InputContainer:extend{
    book = nil, width = 200, poster_h = 200, on_select = nil, on_hold = nil,
}
function BookTile:init()
    local s = UIKit.scale
    local b = self.book
    local pw = math.min(self.width - s(6), math.floor(self.poster_h * 0.71))
    local cover
    if b and Cache.hasCover(b.book_id) then
        cover = ImageWidget:new{
            original_in_nightmode = true,
            file = Cache.coverPath(b.book_id),
            width = pw, height = self.poster_h, scale_factor = 0,
        }
    else
        cover = UIKit.icon("book.opened", 34)
    end
    local poster = CenterContainer:new{ dimen = Geom:new{ w = pw, h = self.poster_h }, cover }

    local done, total = b and bookProgress(b.book_id)
    local prog_badge = (done and total) and string.format("%d/%d", done, total) or nil
    local vip_badge = (b and b.is_vip) and "VIP" or nil
    if prog_badge or vip_badge then
        local pad = s(3)
        local function mkBadge(txt)
            return FrameContainer:new{
                bordersize = 1, padding = pad, padding_top = 0, padding_bottom = 0,
                background = Blitbuffer.COLOR_WHITE,
                TextWidget:new{ text = txt, face = Font:getFace("smallinfofontbold", 12), max_width = pw - s(8) },
            }
        end
        local layers = { dimen = poster.dimen, allow_mirroring = false, poster }
        if prog_badge then
            local pb = mkBadge(prog_badge)
            pb.overlap_align = "right"
            layers[#layers + 1] = pb
        end
        if vip_badge then
            local vb = mkBadge(vip_badge)
            vb.overlap_offset = { 0, self.poster_h - vb:getSize().h }
            layers[#layers + 1] = vb
        end
        poster = OverlapGroup:new(layers)
    end

    local prog = b and Config:getProgress(b.book_id)
    local sub = (prog and prog.title) or (b and Api.nz(b.author)) or ""
    local body = VerticalGroup:new{
        align = "center",
        FrameContainer:new{ padding = 0, margin = 0, bordersize = 1, poster },
        VerticalSpan:new{ width = s(3) },
        TextWidget:new{
            text = b and b.title or "",
            face = Font:getFace("smallinfofont", 15),
            max_width = self.width - s(6),
        },
        TextWidget:new{
            text = sub,
            face = Font:getFace("x_smallinfofont", 12),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = self.width - s(6),
        },
    }
    self.dimen = Geom:new{ w = self.width, h = body:getSize().h + s(6) }
    self[1] = CenterContainer:new{ dimen = self.dimen, body }
    self.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    if self.on_hold then
        self.ges_events.Hold = { GestureRange:new{ ges = "hold", range = self.dimen } }
    end
end
function BookTile:onTap() if self.book and self.on_select then self.on_select(self.book) end; return true end
function BookTile:onHold() if self.book and self.on_hold then self.on_hold(self.book) end; return true end

-- =========================================================================
-- Unified Home Shell
-- =========================================================================
local Home = InputContainer:extend{
    selected_tab = "shelf",
    settings_route = "index",
    shelf_page = 1,
    store_channel = nil,
    store_query = nil,
    store_remote_page = 1,
    store_local_page = 1,
    store_data = nil,
    store_cache_key = nil,
    store_error = nil,
    store_book = nil,
    store_detail = nil,
    store_detail_page = 1,
    toc_from_store = false,
    toc_book = nil,
    toc_data = nil,
    toc_vol = nil,       -- nil = volume list (if >1 vol), table = chapter list
    toc_page = 1,
    cache_sub = "queue", -- "queue" | "books"
    cache_book = nil,    -- drill-down novel in "books" view
    cache_page = 1,
    reader_book = nil,   -- set when opened from Reader's native TOC button
    alive = true,
}

function Home:init()
    self.dimen = Screen:getSize()
    self.covers_fullscreen = true
    self.alive = true
    self.drawer = nil
    self._cover_handle = nil
    self._cover_key = nil
    self.ges_events = {
        Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
    }
    if Device:hasKeys() then
        self.key_events = { BackKey = { { Device.input.group.Back } } }
    end

    -- Precompute TOC rows per page so initial auto-locate jumps to the exact page.
    local main_h = Screen:getHeight() - UIKit.tabBarHeight()
    local toc_bh = main_h - UIKit.headerHeight() - UIKit.pagerHeight()
    self._toc_per_page = math.max(1, math.floor((toc_bh - UIKit.scale(4)) / UIKit.scale(50)))

    self.store_channel = Config:getStoreChannel()

    -- Load local shelf cache immediately (zero wait).
    local cached = Cache.getShelf()
    self.shelf_books = cached and cached.books or nil
    self.shelf_updated = cached and cached.updated_at or nil

    -- Background keepalive probe (default 10s, configurable).
    self._hb_listener = function(_st)
        if not self.alive then return end
        -- Refresh UI smoothly on shelf or connection settings so live status updates.
        if self.selected_tab == "shelf" and not self.toc_book
                or (self.selected_tab == "settings" and (self.settings_route == "index" or self.settings_route == "connection")) then
            self:refresh()
        end
    end
    Heartbeat.attach(self._hb_listener)

    -- Live queue progress updates on Cache tab.
    self._q_listener = function()
        if not self.alive then return end
        if self.selected_tab == "cache" then
            self:refresh()
        end
    end
    CacheQueue.attach(self._q_listener)

    if self.reader_book then
        self.selected_tab = "shelf"
        self:openBookToc(self.reader_book, false)
        return
    end

    self:refresh()
    if not self.shelf_books then
        UIManager:nextTick(function()
            if self.alive then self:fetchShelf(false) end
        end)
    end
end

function Home:onCloseWidget()
    self.alive = false
    self:closeDrawer()
    if self._cover_handle then self._cover_handle.cancel(); self._cover_handle = nil end
    if self._hb_listener then Heartbeat.detach(self._hb_listener); self._hb_listener = nil end
    if self._q_listener then CacheQueue.detach(self._q_listener); self._q_listener = nil end
end

function Home:closeDrawer()
    if self.drawer then self.drawer:dismiss() end
end

function Home:openDrawer()
    local actions = self:drawerActions()
    if self.drawer or not actions or #actions == 0 then return end
    self.drawer = Drawer:new{ owner = self, actions = actions }
    UIManager:show(self.drawer, "ui", self.drawer.dimen, 0, self.drawer.dimen.y)
end

function Home:closeSelf()
    self:closeDrawer()
    UIManager:close(self)
end

function Home:onBackKey()
    if self.drawer then self:closeDrawer(); return true end
    local back = self:backAction()
    if back then back(); return true end
    self:closeSelf()
    return true
end

function Home:isOnShelf(book_id)
    if not book_id or type(self.shelf_books) ~= "table" then return false end
    local target = tostring(book_id)
    for _i, b in ipairs(self.shelf_books) do
        if tostring(b.book_id) == target then return true end
    end
    return false
end

function Home:markBookInShelf(book)
    if not book or not book.book_id then return end
    if self:isOnShelf(book.book_id) then return end
    local entry = {
        book_id = tostring(book.book_id),
        title = book.title or "",
        author = book.author or "",
        category = book.category or "",
        status = book.status or "",
        latest_chapter = book.latest_chapter or "",
        latest_chapter_id = book.latest_chapter_id or "",
        is_vip = book.is_vip == true,
        cover_url = book.cover_url or "",
    }
    local list = { entry }
    if type(self.shelf_books) == "table" then
        for _i, b in ipairs(self.shelf_books) do
            list[#list + 1] = b
        end
    end
    self.shelf_books = list
    self.shelf_updated = os.time()
    Cache.saveShelf(list)
end

function Home:setTab(tab_id)
    self:closeDrawer()
    if self.selected_tab == tab_id then
        if tab_id == "settings" and self.settings_route ~= "index" then
            self.settings_route = "index"
            self:refresh()
        elseif tab_id == "shelf" and self.toc_book then
            self.toc_book, self.toc_data, self.toc_vol, self.toc_from_store = nil, nil, nil, false
            self:refresh()
        elseif tab_id == "store" and (self.toc_book or self.store_book) then
            if self.toc_book then
                self.toc_book, self.toc_data, self.toc_vol, self.toc_from_store = nil, nil, nil, false
            else
                self.store_book, self.store_detail = nil, nil
                self.store_detail_page = 1
                self._cover_key = nil
            end
            self:refresh()
        elseif tab_id == "cache" and self.cache_book then
            self.cache_book = nil
            self.cache_page = 1
            self:refresh()
        end
        return
    end
    if self.toc_book and ((self.selected_tab == "store") ~= (tab_id == "store")) then
        self.toc_book, self.toc_data, self.toc_vol, self.toc_from_store = nil, nil, nil, false
    end
    self.selected_tab = tab_id
    self._cover_key = nil
    if tab_id == "settings" then self.settings_route = "index" end
    if tab_id == "cache" then self.cache_book = nil; self.cache_page = 1 end
    self:refresh()
end

-- ---- Network actions (non-blocking)
function Home:fetchShelf(force)
    local label = force and _("正在强制刷新书架…") or _("正在加载书架…")
    Api.async(function() return Api.shelf(force) end, label, function(r, err)
        if not self.alive then return end
        if not r then
            UIManager:show(InfoMessage:new{ text = _("书架加载失败: ") .. tostring(err) })
            return
        end
        Cache.saveShelf(r.books)
        self.shelf_books = r.books or {}
        self.shelf_updated = os.time()
        self.shelf_page = 1
        self._cover_key = nil
        self:refresh()
    end)
end

-- Long-press on a shelf book: directly continue reading from saved/remote progress.
function Home:continueReading(book)
    local prog = Config:getProgress(book.book_id)
    local cid = (prog and prog.chapter_id) or Api.nz(book.read_chapter_id)
    if cid and tostring(cid) ~= "" then
        self:closeSelf()
        require("qidian.reader"):open(book.book_id, cid, book.title, false)
    else
        self:openBookToc(book, false)
    end
end

-- Find the volume containing the book's current chapter (or single volume).
local function locateVolume(book, toc)
    local vols = toc and toc.volumes or {}
    if #vols == 1 then return vols[1] end
    local prog = book and Config:getProgress(book.book_id)
    local target = (prog and prog.chapter_id) or (book and Api.nz(book.read_chapter_id))
    if not target then return nil end
    target = tostring(target)
    for _i, v in ipairs(vols) do
        for _j, ch in ipairs(v.chapters or {}) do
            if tostring(ch.chapter_id) == target then return v end
        end
    end
    return nil
end

function Home:openBookToc(book, force)
    self.toc_book = book
    self.toc_vol = nil
    self.toc_page = 1
    local function finish(toc)
        self.toc_data = toc
        local vol = locateVolume(book, toc)
        if vol then
            self:enterVolume(vol)
        else
            self:refresh()
        end
    end
    if not force then
        local cached = Cache.getToc(book.book_id)
        if cached and cached.volumes and #cached.volumes > 0 then
            finish(cached)
            return
        end
    end
    self:refresh()
    local label = force and _("正在强制刷新目录…") or _("正在加载目录…")
    Api.async(function() return Api.toc(book.book_id, force) end, label, function(toc, err)
        if not self.alive then return end
        if not toc then
            UIManager:show(InfoMessage:new{ text = _("目录加载失败: ") .. tostring(err) })
            if not self.toc_data then self.toc_book = nil end
            self:refresh()
            return
        end
        toc.updated_at = os.time()
        Cache.saveToc(book.book_id, toc)
        finish(toc)
    end)
end

function Home:enterVolume(vol)
    self.toc_vol = vol
    self.toc_page = 1
    -- Focus page on current reading chapter if present (local progress or shelf read_chapter_id).
    local prog = self.toc_book and Config:getProgress(self.toc_book.book_id)
    local target = (prog and prog.chapter_id) or (self.toc_book and Api.nz(self.toc_book.read_chapter_id))
    local chapters = self:orderedChapters(vol)
    if target then
        local per = self._toc_per_page or 10
        target = tostring(target)
        for i, ch in ipairs(chapters) do
            if tostring(ch.chapter_id) == target then
                self.toc_page = math.ceil(i / per)
                break
            end
        end
    end
    self:refresh()
end

function Home:orderedChapters(vol)
    local src = vol and vol.chapters or {}
    if not Config:getTocDesc() then return src end
    local out = {}
    for i = #src, 1, -1 do out[#out + 1] = src[i] end
    return out
end

-- ---- Header / Back / Drawer routing
function Home:pageTitle()
    if self.selected_tab == "settings" then
        return self.settings_route == "connection" and "连接与保活"
            or self.settings_route == "shelf" and "书架显示"
            or self.settings_route == "comment" and "评论侧栏"
            or self.settings_route == "reading" and "阅读与缓存"
            or "设置"
    elseif self.selected_tab == "cache" then
        return self.cache_book and ((self.cache_book.title or "小说") .. " · 缓存") or "缓存管理"
    elseif self.toc_vol then
        return self.toc_vol.name or (self.toc_book and self.toc_book.title) or "章节目录"
    elseif self.toc_book then
        return (self.toc_data and self.toc_data.title) or self.toc_book.title or "目录"
    elseif self.selected_tab == "store" then
        return StorePanel.pageTitle(self)
    end
    return "书架"
end

function Home:backAction()
    local is_book_tab = (self.selected_tab == "shelf" or self.selected_tab == "store")
    if self.selected_tab == "settings" and self.settings_route ~= "index" then
        return function()
            self.settings_route = "index"
            self:refresh()
        end
    elseif self.selected_tab == "cache" and self.cache_book then
        return function()
            self.cache_book = nil
            self.cache_page = 1
            self:refresh()
        end
    elseif is_book_tab and self.toc_vol then
        return function()
            if self.toc_data and #(self.toc_data.volumes or {}) > 1 then
                self.toc_vol = nil
                self.toc_page = 1
                self:refresh()
            elseif self.reader_book then
                self:closeSelf()
            else
                self.toc_book, self.toc_data, self.toc_vol, self.toc_from_store = nil, nil, nil, false
                self:refresh()
            end
        end
    elseif is_book_tab and self.toc_book then
        return function()
            if self.reader_book then
                self:closeSelf()
            else
                self.toc_book, self.toc_data, self.toc_vol, self.toc_from_store = nil, nil, nil, false
                self:refresh()
            end
        end
    elseif self.selected_tab == "store" and self.store_book then
        return function()
            self.store_book, self.store_detail = nil, nil
            self.store_detail_page = 1
            self._cover_key = nil
            self:refresh()
        end
    end
    return nil
end

function Home:drawerActions()
    if self.selected_tab == "shelf" and not self.toc_book then
        local is_grid = Config:getShelfMode() == "grid"
        return {
            { label = "强制刷新书架", icon = "cre.render.reload", callback = function() self:fetchShelf(true) end },
            { label = is_grid and "切换为列表视图" or "切换为封面网格", icon = "appbar.pageview", callback = function()
                Config:setShelfMode(is_grid and "list" or "grid")
                self.shelf_page = 1
                self:refresh()
            end },
            { label = "立即探测连接", icon = "wifi.open.100", callback = function()
                Heartbeat.probeNow(function(st)
                    UIManager:show(InfoMessage:new{ text = st.text, timeout = 2 })
                end)
            end },
        }
    elseif (self.selected_tab == "shelf" or self.selected_tab == "store") and self.toc_book then
        local acts = {
            { label = "批量缓存章节…", icon = "appbar.filebrowser", callback = function()
                CachePanel.openBatchDialog(self, self.toc_book, self.toc_data, self.toc_vol)
            end },
            { label = "强制刷新目录", icon = "cre.render.reload", callback = function()
                self:openBookToc(self.toc_book, true)
            end },
        }
        if self.toc_vol then
            local desc = Config:getTocDesc()
            acts[#acts + 1] = {
                label = desc and "切换为正序" or "切换为倒序",
                icon = "appbar.pageview",
                callback = function()
                    Config:setTocDesc(not desc)
                    self.toc_page = 1
                    self:refresh()
                end,
            }
            acts[#acts + 1] = {
                label = "定位到当前章",
                icon = "book.opened",
                callback = function() self:enterVolume(self.toc_vol) end,
            }
        end
        return acts
    elseif self.selected_tab == "store" then
        return StorePanel.drawerActions(self)
    elseif self.selected_tab == "cache" then
        local function confirm(txt, fn)
            UIManager:show(ConfirmBox:new{
                text = txt, ok_text = "清理", cancel_text = "取消",
                ok_callback = function() fn(); self:refresh() end,
            })
        end
        local acts = {}
        if self.cache_book then
            acts[#acts + 1] = { label = "批量缓存本书…", icon = "appbar.filebrowser", callback = function()
                CachePanel.openBatchDialog(self, self.cache_book, nil, nil)
            end }
        else
            acts[#acts + 1] = { label = "从书架选书批量缓存…", icon = "book.opened", callback = function()
                local books = self.shelf_books or (Cache.getShelf() and Cache.getShelf().books) or {}
                if #books == 0 then
                    UIManager:show(InfoMessage:new{ text = "请先在书架加载书籍列表", timeout = 2 })
                    return
                end
                local ButtonDialog = require("ui/widget/buttondialog")
                local dlg
                local btns = {}
                for i = 1, math.min(#books, 12) do
                    local b = books[i]
                    btns[#btns + 1] = {{ text = b.title, callback = function()
                        UIManager:close(dlg)
                        CachePanel.openBatchDialog(self, b, nil, nil)
                    end }}
                end
                dlg = ButtonDialog:new{ title = "选择要批量缓存的小说", buttons = btns }
                UIManager:show(dlg)
            end }
        end
        acts[#acts + 1] = { label = "清理全部评论缓存", icon = "appbar.tools", callback = function()
            confirm("清理所有本地评论缓存？", Cache.clearComments)
        end }
        acts[#acts + 1] = { label = "清理书架与目录", icon = "appbar.filebrowser", callback = function()
            confirm("清理书架与目录缓存？（保留已下载章节）", function()
                Cache.clearLists()
                self.shelf_books = nil
            end)
        end }
        acts[#acts + 1] = { label = "清空全部缓存", icon = "close", callback = function()
            confirm("清空全部本地缓存（含所有已下载章节）？", function()
                Cache.clearAll()
                self.shelf_books = nil
                self.cache_book = nil
            end)
        end }
        return acts
    end
    return nil
end

-- ---- Cover batch loader (background, non-blocking)
function Home:loadCovers(items)
    local ids, missing = {}, {}
    for _i, b in ipairs(items) do
        ids[#ids + 1] = tostring(b.book_id)
        if not Cache.hasCover(b.book_id) then
            missing[#missing + 1] = { id = b.book_id, path = Cache.coverPath(b.book_id) }
        end
    end
    local key = table.concat(ids, ",")
    if self._cover_key == key then return end
    if self._cover_handle then self._cover_handle.cancel(); self._cover_handle = nil end
    self._cover_key = key
    if #missing == 0 then return end
    self._cover_handle = Async.run(function()
        local got = 0
        for _i, m in ipairs(missing) do
            if Api.downloadCover(m.id, m.path) then got = got + 1 end
        end
        return got
    end, function(ok, got)
        if not self.alive or self._cover_key ~= key then return end
        self._cover_handle = nil
        if ok and tonumber(got) and tonumber(got) > 0 then
            self:refresh()
        end
    end)
end

-- =========================================================================
-- Tab Body Builders
-- =========================================================================
function Home:buildShelf(sw, bh)
    local s = UIKit.scale
    local inset = s(14)
    local width = sw - inset * 2
    local col = VerticalGroup:new{ align = "left", VerticalSpan:new{ width = s(6) } }

    local hb = Heartbeat.state()
    local books = self.shelf_books or {}
    local note_txt = string.format("%s · 共 %d 本%s",
        hb.short, #books, self.shelf_updated and (" · 更新于 " .. Cache.formatTime(self.shelf_updated)) or "")
    local note_w = TextWidget:new{
        text = note_txt,
        face = Font:getFace("x_smallinfofont", 14),
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        max_width = width,
    }
    col[#col + 1] = note_w
    col[#col + 1] = VerticalSpan:new{ width = s(6) }

    if #books == 0 then
        col[#col + 1] = VerticalSpan:new{ width = s(24) }
        col[#col + 1] = TextWidget:new{
            text = "书架为空，请点左上角菜单「强制刷新书架」。",
            face = Font:getFace("smallinfofont", 16),
            max_width = width,
        }
        self.pagination = nil
        return FrameContainer:new{
            width = sw, height = bh, padding_left = inset, padding_right = inset,
            padding_top = 0, padding_bottom = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE, col,
        }
    end

    local avail = bh - note_w:getSize().h - s(16)
    local is_grid = Config:getShelfMode() == "grid"
    local per_page, poster_h, cols
    if is_grid then
        cols = Config:getShelfCols()
        local cfg_rows = Config:getShelfRows()
        local captions = s(42)
        local ideal = math.floor((width / cols - s(8)) / 0.71)
        local rows = cfg_rows > 0 and cfg_rows or math.max(1, math.floor(avail / (ideal + captions) + 0.5))
        poster_h = math.max(s(80), math.min(ideal, math.floor(avail / rows) - captions))
        per_page = rows * cols
    else
        per_page = math.max(1, math.floor(avail / s(72)))
    end

    local total_p = math.max(1, math.ceil(#books / per_page))
    self.shelf_page = math.max(1, math.min(self.shelf_page, total_p))
    local slice = {}
    for i = (self.shelf_page - 1) * per_page + 1, math.min(#books, self.shelf_page * per_page) do
        slice[#slice + 1] = books[i]
    end

    if is_grid then
        local tile_w = math.floor(width / cols)
        local row_grp
        for i, b in ipairs(slice) do
            if (i - 1) % cols == 0 then
                row_grp = HorizontalGroup:new{ align = "top" }
                col[#col + 1] = row_grp
            end
            row_grp[#row_grp + 1] = BookTile:new{
                book = b, width = tile_w, poster_h = poster_h,
                on_select = function(book) self:openBookToc(book, false) end,
                on_hold = function(book) self:continueReading(book) end,
            }
        end
    else
        for _i, b in ipairs(slice) do
            local thumb = Cache.hasCover(b.book_id)
                and ImageWidget:new{
                    original_in_nightmode = true, file = Cache.coverPath(b.book_id),
                    width = s(46), height = s(64), scale_factor = 0,
                }
                or UIKit.icon("book.opened", 28)
            local done, total = bookProgress(b.book_id)
            local prog = Config:getProgress(b.book_id)
            local latest = Api.nz(b.latest_chapter) or ""
            local sub = (Api.nz(b.author) or "未知作者") .. (b.is_vip and " · VIP" or "")
            local detail = (prog and prog.title) and ("读至: " .. prog.title) or (latest ~= "" and ("最新: " .. latest) or nil)
            col[#col + 1] = UIKit.SettingRow:new{
                width = width, inset = 4, row_height = 70, leading_width = 56,
                leading = thumb,
                label = b.title,
                value = sub,
                detail_line = detail,
                trailing = UIKit.progressBar(done, total, true),
                hide_chevron = true,
                callback = function() self:openBookToc(b, false) end,
                hold_callback = function() self:continueReading(b) end,
            }
            col[#col + 1] = UIKit.hairline(width, Blitbuffer.COLOR_LIGHT_GRAY)
        end
    end

    self:loadCovers(slice)
    self.pagination = {
        page = self.shelf_page, total = total_p, page_size = per_page, item_count = #books,
        go = function(n) self.shelf_page = n; self:refresh() end,
    }
    return FrameContainer:new{
        width = sw, height = bh, padding_left = inset, padding_right = inset,
        padding_top = 0, padding_bottom = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE, col,
    }
end

function Home:onChapterUnlocked(book, ch)
    if ch then ch.subscribed = true end
    if book and self.toc_book and tostring(self.toc_book.book_id) == tostring(book.book_id) then
        local fresh = Cache.getToc(book.book_id)
        if fresh and type(fresh.volumes) == "table" then
            local cur_vname = self.toc_vol and self.toc_vol.name
            self.toc_data = fresh
            if cur_vname then
                for _i, v in ipairs(fresh.volumes) do
                    if v.name == cur_vname then self.toc_vol = v; break end
                end
            end
        end
        self:refresh()
    end
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = "章节已订阅解锁，是否立即打开阅读？",
        ok_text = "立即阅读",
        cancel_text = "留在目录",
        ok_callback = function()
            local book_id, cid, btitle = book.book_id, ch.chapter_id, book.title
            self:closeSelf()
            require("qidian.reader"):open(book_id, cid, btitle, true)
        end,
    })
end

function Home:buildToc(sw, bh)
    local s = UIKit.scale
    local row_h = s(50)
    local per = math.max(1, math.floor((bh - s(4)) / row_h))
    self._toc_per_page = per

    local col = VerticalGroup:new{ align = "left" }
    local items, on_pick
    if self.toc_vol then
        local chapters = self:orderedChapters(self.toc_vol)
        local prog = Config:getProgress(self.toc_book.book_id)
        local cached_set = Cache.chapterSet(self.toc_book.book_id)
        items = chapters
        local total_p = math.max(1, math.ceil(#items / per))
        self.toc_page = math.max(1, math.min(self.toc_page, total_p))
        for i = (self.toc_page - 1) * per + 1, math.min(#items, self.toc_page * per) do
            local ch = items[i]
            local locked = ch.is_vip and not ch.subscribed
            local is_cur = prog and tostring(prog.chapter_id) == tostring(ch.chapter_id)
            local cached = cached_set[tostring(ch.chapter_id)]
            local tag = is_cur and "当前" or (locked and "未订阅" or (cached and "已缓存" or (ch.is_vip and "VIP" or "")))
            col[#col + 1] = UIKit.SettingRow:new{
                width = sw, single_line = true, row_height = 49, inset = 18,
                label = ch.title,
                muted = locked,
                trailing = tag ~= "" and TextWidget:new{
                    text = tag, face = Font:getFace(is_cur and "smallinfofontbold" or "x_smallinfofont", 14),
                    fgcolor = is_cur and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_DARK_GRAY,
                } or nil,
                callback = function()
                    if locked then
                        local book_ref = self.toc_book
                        require("qidian.subscribe").start({
                            book_id = book_ref.book_id,
                            chapter_id = ch.chapter_id,
                            book_title = book_ref.title,
                            chapter_title = ch.title,
                            on_unlocked = function() self:onChapterUnlocked(book_ref, ch) end,
                        })
                        return
                    end
                    local book_id, cid, btitle = self.toc_book.book_id, ch.chapter_id, self.toc_book.title
                    self:closeSelf()
                    require("qidian.reader"):open(book_id, cid, btitle, false)
                end,
                hold_callback = function()
                    local ButtonDialog = require("ui/widget/buttondialog")
                    local book_ref = self.toc_book
                    local dlg
                    if locked then
                        dlg = ButtonDialog:new{
                            title = ch.title or "",
                            buttons = {
                                {{ text = "获取订阅报价并解锁…", callback = function()
                                    UIManager:close(dlg)
                                    require("qidian.subscribe").start({
                                        book_id = book_ref.book_id,
                                        chapter_id = ch.chapter_id,
                                        book_title = book_ref.title,
                                        chapter_title = ch.title,
                                        on_unlocked = function() self:onChapterUnlocked(book_ref, ch) end,
                                    })
                                end }},
                                {{ text = "核对本章订阅状态", callback = function()
                                    UIManager:close(dlg)
                                    require("qidian.subscribe").reconcile({
                                        book_id = book_ref.book_id,
                                        chapter_id = ch.chapter_id,
                                        book_title = book_ref.title,
                                        chapter_title = ch.title,
                                        on_unlocked = function() self:onChapterUnlocked(book_ref, ch) end,
                                    })
                                end }},
                            },
                        }
                        UIManager:show(dlg)
                        return
                    end
                    local inc_cmt = Config:getCacheIncludeComments()
                    local mode = inc_cmt and Config:getCommentCacheMode() or "none"
                    local cmt_desc = not inc_cmt and "仅正文"
                        or (mode == "hot" and "仅热评"
                            or mode == "all" and "全部段评"
                            or mode == "count" and ("≥" .. Config:getCommentMinCount() .. "评")
                            or ("热评或≥" .. Config:getCommentMinCount() .. "评"))
                    local btns = {
                        {{ text = "缓存本章（" .. cmt_desc .. "）", callback = function()
                            UIManager:close(dlg)
                            CachePanel.cacheSingleChapter(self, self.toc_book, ch)
                        end }},
                        {{ text = "从此章开始批量缓存…", callback = function()
                            UIManager:close(dlg)
                            CachePanel.openBatchDialog(self, self.toc_book, self.toc_data, self.toc_vol, ch.chapter_id)
                        end }},
                        {{ text = "强制刷新并阅读本章", callback = function()
                            UIManager:close(dlg)
                            local book_id, cid, btitle = self.toc_book.book_id, ch.chapter_id, self.toc_book.title
                            self:closeSelf()
                            require("qidian.reader"):open(book_id, cid, btitle, true)
                        end }},
                    }
                    if ch.is_vip then
                        btns[#btns + 1] = {{ text = "查询报价 / 订阅本章…", callback = function()
                            UIManager:close(dlg)
                            require("qidian.subscribe").start({
                                book_id = book_ref.book_id,
                                chapter_id = ch.chapter_id,
                                book_title = book_ref.title,
                                chapter_title = ch.title,
                                on_unlocked = function() self:onChapterUnlocked(book_ref, ch) end,
                            })
                        end }}
                        btns[#btns + 1] = {{ text = "核对本章订阅状态", callback = function()
                            UIManager:close(dlg)
                            require("qidian.subscribe").reconcile({
                                book_id = book_ref.book_id,
                                chapter_id = ch.chapter_id,
                                book_title = book_ref.title,
                                chapter_title = ch.title,
                                on_unlocked = function() self:onChapterUnlocked(book_ref, ch) end,
                            })
                        end }}
                    end
                    dlg = ButtonDialog:new{
                        title = ch.title or "",
                        buttons = btns,
                    }
                    UIManager:show(dlg)
                end,
            }
            col[#col + 1] = UIKit.hairline(sw, Blitbuffer.COLOR_LIGHT_GRAY)
        end
        self.pagination = {
            page = self.toc_page, total = total_p, page_size = per, item_count = #items,
            go = function(n) self.toc_page = n; self:refresh() end,
        }
    else
        local vols = (self.toc_data and self.toc_data.volumes) or {}
        local total_p = math.max(1, math.ceil(#vols / per))
        self.toc_page = math.max(1, math.min(self.toc_page, total_p))
        for i = (self.toc_page - 1) * per + 1, math.min(#vols, self.toc_page * per) do
            local v = vols[i]
            col[#col + 1] = UIKit.SettingRow:new{
                width = sw, row_height = 56, inset = 18,
                label = (v.is_vip and "[VIP] " or "") .. (v.name or "?"),
                value = string.format("共 %d 章", #(v.chapters or {})),
                callback = function() self:enterVolume(v) end,
            }
            col[#col + 1] = UIKit.hairline(sw, Blitbuffer.COLOR_LIGHT_GRAY)
        end
        self.pagination = {
            page = self.toc_page, total = total_p, page_size = per, item_count = #vols,
            go = function(n) self.toc_page = n; self:refresh() end,
        }
    end
    return FrameContainer:new{
        width = sw, height = bh, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE, col,
    }
end

function Home:buildCache(sw, bh)
    return CachePanel.build(self, sw, bh)
end

-- ---- Settings Tab (exact Suwayomi SettingRow index -> sub-pages)
local function optionRow(home, width, title, options, current, on_pick)
    local s = UIKit.scale
    local gap = s(8)
    local bw = math.floor((width - gap * (#options - 1)) / #options)
    local row = HorizontalGroup:new{ align = "center" }
    for i, opt in ipairs(options) do
        if i > 1 then row[#row + 1] = HorizontalSpan:new{ width = gap } end
        row[#row + 1] = UIKit.flatButton{
            text = opt[2], width = bw, compact = true,
            filled = (opt[1] == current), show_parent = home,
            callback = function() on_pick(opt[1]); home:refresh() end,
        }
    end
    return VerticalGroup:new{
        align = "left",
        TextWidget:new{ text = title, face = Font:getFace("smallinfofontbold", 16) },
        VerticalSpan:new{ width = s(8) },
        row,
        VerticalSpan:new{ width = s(16) },
    }
end

function Home:buildSettings(sw, bh)
    local s = UIKit.scale
    local pad_x = s(20)
    local w = sw - pad_x * 2
    self.pagination = nil
    local col = VerticalGroup:new{ align = "left", VerticalSpan:new{ width = s(10) } }

    if self.settings_route == "index" then
        local hb = Heartbeat.state()
        local p_int = Config:getProbeInterval()
        local probe_txt = p_int > 0 and (p_int .. "秒保活") or "保活已关"
        local sm = Config:getShelfMode()
        local shelf_val = (sm == "grid")
            and string.format("封面网格 · %d列 · %s", Config:getShelfCols(),
                Config:getShelfRows() > 0 and (Config:getShelfRows() .. "行") or "自动行")
            or "列表视图"
        local cmt_val = (Config:getCommentEnabled()
            and ("标签开 · 长按" .. Config:getCommentHoldMs() .. "ms · ")
            or "标签已关 · ")
            .. (Config:getCommentSide() == "left" and "左侧栏 " or "右侧栏 ")
            .. Config:getCommentWidth() .. "% · 字号" .. Config:getCommentFontSize()

        local c_mode = Config:getCommentCacheMode()
        local cmt_cache_txt = not Config:getCacheIncludeComments() and "不含评论"
            or (c_mode == "hot" and "仅热评"
                or c_mode == "all" and "全部评论"
                or c_mode == "count" and ("≥" .. Config:getCommentMinCount() .. "评")
                or ("热评或≥" .. Config:getCommentMinCount() .. "评"))
        local d_mode = Config:getDecodeMode()
        local decode_txt = d_mode == "ocr" and "纯OCR"
            or (d_mode == "composite" and "合成字体" or "智能OCR")
        local pf_val = decode_txt .. " · " .. (Config:getPrefetch()
            and string.format("预加载 %d 章 · ", Config:getPrefetchCount())
            or "预加载关 · ") .. cmt_cache_txt
        local entries = {
            { "连接与保活", hb.short .. " · " .. probe_txt, "connection" },
            { "书架显示", shelf_val, "shelf" },
            { "评论侧栏", cmt_val, "comment" },
            { "阅读与缓存", pf_val, "reading" },
        }
        for _i, e in ipairs(entries) do
            col[#col + 1] = UIKit.SettingRow:new{
                width = w, inset = 4, label = e[1], value = e[2],
                callback = function() self.settings_route = e[3]; self:refresh() end,
            }
            col[#col + 1] = UIKit.hairline(w, Blitbuffer.COLOR_LIGHT_GRAY)
        end

    elseif self.settings_route == "connection" then
        local hb = Heartbeat.state()
        local ts = hb.checked_at and ("（" .. Cache.formatTime(hb.checked_at) .. "）") or ""
        col[#col + 1] = TextWidget:new{
            text = "状态: " .. hb.text .. ts,
            face = Font:getFace("smallinfofontbold", 16),
            max_width = w,
        }
        col[#col + 1] = VerticalSpan:new{ width = s(10) }
        col[#col + 1] = UIKit.flatButton{
            text = "立即探测连接", width = w, filled = true, show_parent = self,
            callback = function()
                Heartbeat.probeNow(function(st)
                    UIManager:show(InfoMessage:new{ text = st.text, timeout = 2 })
                    if self.alive then self:refresh() end
                end)
            end,
        }
        col[#col + 1] = VerticalSpan:new{ width = s(14) }
        col[#col + 1] = UIKit.SettingRow:new{
            width = w, inset = 4, label = "服务器地址", value = Config:getServer(),
            callback = function()
                promptInput("服务器地址", Config:getServer(), "http://192.168.1.100:8765", function(v)
                    v = (v or ""):gsub("%s+", "")
                    if not v:match("^https?://") then v = "http://" .. v end
                    Config:setServer(v)
                    Heartbeat.probeNow()
                    self:refresh()
                end)
            end,
        }
        col[#col + 1] = UIKit.hairline(w, Blitbuffer.COLOR_LIGHT_GRAY)
        col[#col + 1] = UIKit.SettingRow:new{
            width = w, inset = 4, label = "Token",
            value = Config:getToken() ~= "" and "******" or "(未设置)",
            callback = function()
                promptInput("Token (可留空)", Config:getToken(), "", function(v)
                    Config:setToken(v or "")
                    Heartbeat.probeNow()
                    self:refresh()
                end)
            end,
        }
        col[#col + 1] = UIKit.hairline(w, Blitbuffer.COLOR_LIGHT_GRAY)
        col[#col + 1] = VerticalSpan:new{ width = s(14) }
        col[#col + 1] = optionRow(self, w, "定时探测与油猴保活节奏", {
            { 5, "5秒" }, { 10, "10秒" }, { 20, "20秒" }, { 30, "30秒" }, { 60, "60秒" }, { 0, "关闭" },
        }, Config:getProbeInterval(), function(val)
            Config:setProbeInterval(val)
            Heartbeat.reschedule()
        end)

    elseif self.settings_route == "shelf" then
        col[#col + 1] = optionRow(self, w, "书架展示模式", {
            { "grid", "封面网格" }, { "list", "列表视图" },
        }, Config:getShelfMode(), function(v)
            Config:setShelfMode(v)
            self.shelf_page = 1
        end)
        col[#col + 1] = optionRow(self, w, "封面网格列数", {
            { 3, "3 列" }, { 4, "4 列" },
        }, Config:getShelfCols(), function(v)
            Config:setShelfCols(v)
            self.shelf_page = 1
        end)
        col[#col + 1] = optionRow(self, w, "封面网格行数", {
            { 0, "自动" }, { 3, "3 行" }, { 4, "4 行" },
        }, Config:getShelfRows(), function(v)
            Config:setShelfRows(v)
            self.shelf_page = 1
        end)

    elseif self.settings_route == "comment" then
        col[#col + 1] = optionRow(self, w, "段尾显示章评 / 段评小标签", {
            { true, "开启显示" }, { false, "关闭隐藏" },
        }, Config:getCommentEnabled(), function(v)
            Config:setCommentEnabled(v)
            require("qidian.reader").syncCommentTagStyle()
        end)
        col[#col + 1] = optionRow(self, w, "长按触发阈值（标签至右侧边缘区域）", {
            { 100, "100ms" }, { 200, "200ms" }, { 300, "300ms" }, { 400, "400ms" }, { 500, "500ms" },
        }, Config:getCommentHoldMs(), function(v)
            Config:setCommentHoldMs(v)
            require("qidian.patches").applyHoldThreshold()
        end)
        col[#col + 1] = optionRow(self, w, "评论侧栏展开位置", {
            { "left", "左侧展开" }, { "right", "右侧展开" },
        }, Config:getCommentSide(), function(v) Config:setCommentSide(v) end)
        col[#col + 1] = optionRow(self, w, "评论侧栏宽度占比", {
            { 55, "55%" }, { 65, "65%" }, { 70, "70%" }, { 80, "80%" }, { 85, "85%" },
        }, Config:getCommentWidth(), function(v) Config:setCommentWidth(v) end)
        col[#col + 1] = optionRow(self, w, "评论正文字体大小", {
            { 14, "14" }, { 16, "16" }, { 18, "18" }, { 20, "20" }, { 22, "22" },
        }, Config:getCommentFontSize(), function(v) Config:setCommentFontSize(v) end)

    elseif self.settings_route == "reading" then
        col[#col + 1] = optionRow(self, w, "加密章节解码方式（中转端）", {
            { "auto", "智能 OCR" }, { "ocr", "纯 OCR 明文" }, { "composite", "兼容合成字体" },
        }, Config:getDecodeMode(), function(v)
            Config:setDecodeMode(v)
            Async.run(function() return Api.setDecodeMode(v) end, function(res, err)
                local label = v == "ocr" and "纯 OCR 明文"
                    or (v == "composite" and "兼容合成字体" or "智能 OCR（失败回退合成）")
                if res then
                    local extra = (v ~= "composite" and res.ocr_available == false)
                        and "（中转端未装 OCR 引擎，将自动回退）" or ""
                    UIManager:show(InfoMessage:new{
                        text = "已切换为：" .. label .. extra .. "\n重开或刷新加密章节生效",
                        timeout = 2.5,
                    })
                else
                    UIManager:show(InfoMessage:new{
                        text = "本地已保存：" .. label .. "\n（同步中转失败：" .. tostring(err or "未连接") .. "）",
                        timeout = 2.5,
                    })
                end
            end)
        end)
        col[#col + 1] = optionRow(self, w, "缓存包含评论（默认开启）", {
            { true, "包含评论" }, { false, "仅正文" },
        }, Config:getCacheIncludeComments(), function(v) Config:setCacheIncludeComments(v) end)
        col[#col + 1] = optionRow(self, w, "选择性缓存评论策略（网页红色为热评）", {
            { "hot_or_count", "热评或阈值" }, { "hot", "仅热评" }, { "count", "仅阈值" }, { "all", "全部段" },
        }, Config:getCommentCacheMode(), function(v) Config:setCommentCacheMode(v) end)
        col[#col + 1] = optionRow(self, w, "评论数量阈值（按阈值生效）", {
            { 5, "≥ 5条" }, { 10, "≥ 10条" }, { 20, "≥ 20条" }, { 50, "≥ 50条" },
        }, Config:getCommentMinCount(), function(v) Config:setCommentMinCount(v) end)
        col[#col + 1] = optionRow(self, w, "后台预加载后续章节", {
            { false, "关闭" }, { true, "开启" },
        }, Config:getPrefetch(), function(v) Config:setPrefetch(v) end)
        col[#col + 1] = optionRow(self, w, "预加载章节数（开启后生效）", {
            { 1, "1 章" }, { 2, "2 章" }, { 3, "3 章" }, { 5, "5 章" },
        }, Config:getPrefetchCount(), function(v) Config:setPrefetchCount(v) end)
        col[#col + 1] = VerticalSpan:new{ width = s(8) }
        col[#col + 1] = UIKit.hairline(w, Blitbuffer.COLOR_LIGHT_GRAY)
        col[#col + 1] = UIKit.SettingRow:new{
            width = w, inset = 4, label = "VIP 单章订阅状态（中转端）", value = "查看 ›",
            callback = function()
                require("qidian.subscribe").showStatus()
            end,
        }
    end

    return FrameContainer:new{
        width = sw, height = bh, padding_left = pad_x, padding_right = pad_x,
        padding_top = 0, padding_bottom = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE, col,
    }
end

-- =========================================================================
-- Root Compose (exact Suwayomi Home:refresh layout)
-- =========================================================================
function Home:refresh()
    if not self.alive then return end
    local screen = Screen:getSize()
    local tab_bar = UIKit.tabBar{
        width = screen.w,
        items = TABS,
        active = self.selected_tab,
        on_select = function(id) self:setTab(id) end,
    }
    local tab_h = tab_bar:getSize().h
    local main_h = screen.h - tab_h

    local actions = self:drawerActions()
    local header = UIKit.header{
        width = screen.w,
        title = self:pageTitle(),
        on_back = self:backAction(),
        on_menu = actions and function() self:openDrawer() end or nil,
        on_close = function() self:closeSelf() end,
    }
    local hdr_h = header:getSize().h
    self.drawer_top = hdr_h
    self.drawer_height = main_h - hdr_h

    local has_pager = self.selected_tab ~= "settings"
    local pager_h = has_pager and UIKit.pagerHeight() or 0
    local body_h = main_h - hdr_h - pager_h
    self.pagination = nil

    local body
    if self.selected_tab == "settings" then
        body = self:buildSettings(screen.w, body_h)
    elseif self.selected_tab == "cache" then
        body = self:buildCache(screen.w, body_h)
    elseif self.toc_book then
        body = self:buildToc(screen.w, body_h)
    elseif self.selected_tab == "store" then
        body = StorePanel.build(self, screen.w, body_h)
    else
        body = self:buildShelf(screen.w, body_h)
    end

    local nav = VerticalGroup:new{ align = "center" }
    if has_pager then
        nav[#nav + 1] = UIKit.pager(self, screen.w, self.pagination or { page = 1, total = 1, go = function() end })
    end
    nav[#nav + 1] = tab_bar

    local main_frame = FrameContainer:new{
        width = screen.w, height = main_h, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{ align = "left", header, body },
    }
    local root = FrameContainer:new{
        width = screen.w, height = screen.h, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        OverlapGroup:new{
            dimen = screen,
            main_frame,
            BottomContainer:new{ dimen = screen, nav },
        },
    }

    local old = self[1]
    self[1] = root
    if old then old:free(true) end
    UIManager:setDirty(self, "ui")
end

function Home:onSwipe(_, ges)
    local p = self.pagination
    if not p or (p.total or 1) <= 1 then return false end
    if ges.direction == "west" and p.page < p.total then
        p.go(p.page + 1)
        return true
    elseif ges.direction == "east" and p.page > 1 then
        p.go(p.page - 1)
        return true
    end
    return false
end

return Home
