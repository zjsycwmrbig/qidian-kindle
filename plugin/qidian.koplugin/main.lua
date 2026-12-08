-- 起点(Bridge) KOReader plugin entry (aligned with Suwayomi Kindle Client & WeRead).
local Device = require("device")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local time = require("ui/time")
local _ = require("gettext")

local CacheQueue = require("qidian.cache_queue")
local Config = require("qidian.config")
local Heartbeat = require("qidian.heartbeat")
local Patches = require("qidian.patches")

local Qidian = WidgetContainer:extend{
    name = "qidian",
    is_doc_only = false,
}

local saved_end_action = nil

function Qidian.applyHoldThreshold()
    Patches.applyHoldThreshold()
end

local function restoreHoldThreshold()
    Patches.restoreHoldThreshold()
end

local function suppressEndPopup()
    if not G_reader_settings or saved_end_action ~= nil then return end
    saved_end_action = G_reader_settings:readSetting("end_document_action") or "__nil__"
    G_reader_settings:saveSetting("end_document_action", "nothing")
end

local function restoreEndPopup()
    if not G_reader_settings or saved_end_action == nil then return end
    if saved_end_action == "__nil__" then
        G_reader_settings:delSetting("end_document_action")
    else
        G_reader_settings:saveSetting("end_document_action", saved_end_action)
    end
    saved_end_action = nil
end

function Qidian:init()
    Patches.install()
    self._reader_hb = nil
    self.ui.menu:registerToMainMenu(self)
end

function Qidian:openHome(tab)
    if self.home and self.home.alive then
        UIManager:close(self.home)
    end
    self.home = require("qidian.home"):new{
        selected_tab = tab or "shelf",
    }
    UIManager:show(self.home)
end

-- Entry point for provider-library-bridge placeholder books.
function Qidian:openLibraryBook(book)
    if type(book) ~= "table" or not book.book_id then
        self:openHome("shelf")
        return
    end
    local bid = tostring(book.book_id)
    local prog = Config:getProgress(bid)
    local cid = (prog and prog.chapter_id) or book.chapter_id
    if cid and tostring(cid) ~= "" then
        require("qidian.reader"):open(bid, tostring(cid), book.title or "", false)
    else
        self:openHome("shelf")
        self.home:openBookToc({
            book_id = bid,
            title = book.title or ("起点小说 " .. bid),
            author = book.author or "",
            is_vip = book.is_vip == true,
            latest_chapter = book.latest_chapter,
            latest_chapter_id = book.latest_chapter_id,
        }, false)
    end
end

function Qidian:onReaderReady()
    if Patches.isQidianDoc(self.ui) then
        Patches.registerCommentHold(self.ui)
        -- Always sync current/progress to the actual opened chapter file (e.g. if opened via History).
        local file = self.ui.document and self.ui.document.file or ""
        local bid, cid = file:match("/chapters/([^/]+)/([^/]+)%.html$")
        if bid and cid then
            local _hp, meta = require("qidian.cache").getChapter(bid, cid)
            if meta then
                Config:setCurrent(meta)
                Config:setProgress(bid, { chapter_id = tostring(cid), title = meta.title })
            end
            -- Notify bridge of active reading chapter so idle browser tab pre-warms it & prefetches comments.
            if self._sync_handle then self._sync_handle.cancel(); self._sync_handle = nil end
            local Async = require("qidian.async")
            local Api = require("qidian.api")
            self._sync_handle = Async.run(function() return Api.syncReading(bid, cid) end, function()
                self._sync_handle = nil
            end, { background = true, timeout_s = 10 })
        end
        suppressEndPopup()
        Qidian.applyHoldThreshold()
        -- Keep periodic probe alive while reading Qidian chapters so userscript stays warm.
        if not self._reader_hb then
            self._reader_hb = function() end
            Heartbeat.attach(self._reader_hb)
        end
        if not self._reader_q then
            self._reader_q = function() end
            CacheQueue.attach(self._reader_q)
        end
    else
        restoreEndPopup()
        restoreHoldThreshold()
    end
end

function Qidian:onCloseDocument()
    if Patches.isQidianDoc(self.ui) then
        restoreEndPopup()
        restoreHoldThreshold()
        if self._reader_hb then
            Heartbeat.detach(self._reader_hb)
            self._reader_hb = nil
        end
        if self._reader_q then
            CacheQueue.detach(self._reader_q)
            self._reader_q = nil
        end
    end
end

function Qidian:onEndOfBook()
    if not Patches.isQidianDoc(self.ui) then return false end
    require("qidian.reader"):step("next")
    return true
end

function Qidian:onQidianPrevChapter()
    if not Patches.isQidianDoc(self.ui) then return false end
    require("qidian.reader"):step("prev")
    return true
end

function Qidian:onQidianParaReview(seg, box)
    if not Patches.isQidianDoc(self.ui) then return false end
    require("qidian.reader"):showSegmentComments(seg, box)
    return true
end

function Qidian:onShowQidianToc()
    if not Patches.isQidianDoc(self.ui) then return false end
    local cur = require("qidian.config"):getCurrent()
    if not cur or not cur.book_id then return false end
    if self.home and self.home.alive then
        UIManager:close(self.home)
    end
    self.home = require("qidian.home"):new{
        selected_tab = "shelf",
        reader_book = {
            book_id = cur.book_id,
            title = cur.book_title or cur.title or ("书号 " .. tostring(cur.book_id)),
            read_chapter_id = cur.chapter_id,
        },
    }
    UIManager:show(self.home)
    return true
end

function Qidian:addToMainMenu(menu_items)
    local in_book = self.ui.document ~= nil
    if not in_book then
        -- Same top-level tools entry & 1-tap open pattern as Suwayomi Kindle & 微信读书.
        menu_items.qidian = {
            text = _("起点"),
            sorting_hint = "tools",
            callback = function() self:openHome("shelf") end,
        }
        return
    end

    local Reader = require("qidian.reader")
    menu_items.qidian = {
        text = _("起点"),
        sorting_hint = "tools",
        sub_item_table = {
            { text = _("本章评论"), callback = function() Reader:showCommentMenu() end },
            { text = _("下一章"), callback = function() Reader:step("next") end },
            { text = _("上一章"), callback = function() Reader:step("prev") end },
            { text = _("强制刷新本章"), callback = function() Reader:refreshCurrent() end },
            { text = _("打开起点主页"), callback = function() self:openHome("shelf") end },
            { text = _("连接探测"), callback = function()
                Heartbeat.probeNow(function(st)
                    UIManager:show(InfoMessage:new{ text = st.text, timeout = 3 })
                end)
            end },
            { text = _("起点设置"), callback = function() self:openHome("settings") end },
        },
    }
end

return Qidian
