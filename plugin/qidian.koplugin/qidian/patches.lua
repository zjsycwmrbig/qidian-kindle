-- KOReader runtime patches for Qidian chapters:
-- 1) ReaderToc.onShowToc: opens full book TOC from Reader.
-- 2) ReaderRolling.onGotoViewRel: flipping back at page 1 opens previous chapter.
-- 3) ReaderLink.onTap / onGotoLink: short tap on `qidian-para:#N` passes through (page turn, no error).
-- 4) Reader touch zones: long-press on the inline tag OR anywhere to its right
--    on the same line (all the way to the right screen edge) opens paragraph comments.
local Device = require("device")
local Event = require("ui/event")
local time = require("ui/time")
local Config = require("qidian.config")

local Screen = Device.screen
local Patches = {}
local MARK_NAV = "_qidian_patch_nav_v3"
local MARK_LINK = "_qidian_patch_link_v2"
local MARK_TOC = "_qidian_patch_toc_v1"

local saved_hold_interval = nil

function Patches.applyHoldThreshold()
    local gd = Device.input and Device.input.gesture_detector
    if not gd then return end
    if saved_hold_interval == nil then
        saved_hold_interval = gd.ges_hold_interval
    end
    gd.ges_hold_interval = time.ms(Config:getCommentHoldMs())
end

function Patches.restoreHoldThreshold()
    local gd = Device.input and Device.input.gesture_detector
    if not gd or saved_hold_interval == nil then return end
    gd.ges_hold_interval = saved_hold_interval
    saved_hold_interval = nil
end

function Patches.isQidianDoc(ui)
    local file = ui and ui.document and ui.document.file
    if type(file) ~= "string" then return false end
    return file:find("cache/qidian/chapters/", 1, true) ~= nil
end

local function atDocStart(rolling)
    local doc = rolling and rolling.ui and rolling.ui.document
    if not doc then return false end
    if rolling.view and rolling.view.view_mode == "scroll" then
        if type(rolling.current_pos) ~= "number" or rolling.current_pos > 0.001 then
            return false
        end
    end
    local page = rolling.current_page
    if type(page) == "number" and type(doc.getPrevPage) == "function" then
        local ok, prev = pcall(doc.getPrevPage, doc, page)
        if ok and type(prev) == "number" then return prev == 0 end
    end
    return page == 1
end

local function segFromXPointer(ui, a_xp)
    if type(a_xp) ~= "string" or a_xp == "" then return nil end
    local doc = ui and ui.document
    if not doc or type(doc.getHTMLFromXPointer) ~= "function" then return nil end
    local ok, html = pcall(doc.getHTMLFromXPointer, doc, a_xp, 0, false)
    if not ok or type(html) ~= "string" then return nil end
    return tonumber(html:match('href%s*=%s*["\']qidian%-para:%s*#?(-?%d+)'))
end

local function segAtPoint(ui, x, y)
    local doc = ui and ui.document
    if not doc or ui.paging or type(doc.getLinkFromPosition) ~= "function" then return nil end
    local ok, link_xp, a_xp = pcall(doc.getLinkFromPosition, doc, { x = x, y = y })
    if not ok then return nil end
    if type(link_xp) == "string" and link_xp ~= "" then
        local seg = tonumber(link_xp:match("qidian%-para:%s*#?(-?%d+)"))
        if seg then return seg end
    end
    if type(a_xp) == "string" and a_xp ~= "" then
        return segFromXPointer(ui, a_xp)
    end
    return nil
end

-- Fast, exact lookup using CREngine's cached getPageLinks(false): returns (seg, box).
-- Matches if finger (x, y) is on the tag OR anywhere to its right on the same line.
local function segFromPageLinks(ui, x, y)
    local doc = ui and ui.document
    if not doc or ui.paging or type(doc.getPageLinks) ~= "function" then return nil, nil end
    local ok, links = pcall(doc.getPageLinks, doc, false)
    if not ok or type(links) ~= "table" then return nil, nil end
    local sc = function(px) return Screen:scaleBySize(px) end
    local pad_y = math.max(14, sc(14))
    local pad_left = math.max(12, sc(10))
    local best_seg, best_box, best_dy = nil, nil, 1e9
    for _i, lk in ipairs(links) do
        local uri = lk.uri or lk.section or ""
        local seg = tonumber(tostring(uri):match("qidian%-para:%s*#?(-?%d+)"))
        if not seg and lk.a_xpointer then
            seg = segFromXPointer(ui, lk.a_xpointer)
        end
        if seg then
            local x0, y0, x1, y1
            if type(lk.segments) == "table" and lk.segments[1] then
                local s = lk.segments[1]
                x0, y0, x1, y1 = s.x0, s.y0, s.x1, s.y1
            elseif lk.start_x and lk.start_y and lk.end_x and lk.end_y then
                x0, y0, x1, y1 = lk.start_x, lk.start_y, lk.end_x, lk.end_y
            end
            if x0 and y0 and x1 and y1 then
                local top = math.min(y0, y1)
                local bot = math.max(y0, y1)
                if bot - top < 8 then
                    local lh = math.max(20, sc(16))
                    top = top - math.floor(lh / 2)
                    bot = bot + math.floor(lh / 2)
                end
                local left = math.min(x0, x1)
                local right = math.max(x0, x1)
                if y >= top - pad_y and y <= bot + pad_y and x >= left - pad_left then
                    local cy = (top + bot) / 2
                    local dy = math.abs(y - cy)
                    if dy < best_dy then
                        best_dy = dy
                        best_seg = seg
                        best_box = { x = left, y = top, w = math.max(20, right - left), h = math.max(16, bot - top) }
                    end
                end
            end
        end
    end
    return best_seg, best_box
end

-- Check if (x, y) is ON a comment tag OR in the trailing zone from the tag to the right edge of the line.
-- Uses CREngine getPageLinks first (exact box + zero scanning), then falls back to point scanning.
local function segInTagToRightZone(ui, x, y)
    local pseg, pbox = segFromPageLinks(ui, x, y)
    if pseg then return pseg, pbox end

    local sc = function(px) return Screen:scaleBySize(px) end
    local dy_near = math.max(10, sc(9))
    local dy_far = math.max(18, sc(17))
    local dx_right = math.max(10, sc(8))
    local step = math.max(10, sc(8))
    local left_min = math.max(16, sc(12))

    for _i, dy in ipairs({ 0, -dy_near, dy_near, -dy_far, dy_far }) do
        for _j, dx in ipairs({ 0, dx_right, -dx_right }) do
            local seg = segAtPoint(ui, x + dx, y + dy)
            if seg then return seg, { x = x + dx - sc(16), y = y + dy - sc(10), w = sc(34), h = sc(20) } end
        end
    end
    for _i, dy in ipairs({ 0, -dy_near, dy_near, -dy_far, dy_far }) do
        local ty = y + dy
        for tx = x - step, left_min, -step do
            local seg = segAtPoint(ui, tx, ty)
            if seg then return seg, { x = tx - sc(16), y = ty - sc(10), w = sc(34), h = sc(20) } end
        end
    end
    return nil, nil
end

function Patches.install()
    local ok_t, ReaderToc = pcall(require, "apps/reader/modules/readertoc")
    if ok_t and ReaderToc and not ReaderToc[MARK_TOC] then
        local orig_toc = ReaderToc.onShowToc
        function ReaderToc:onShowToc()
            if Patches.isQidianDoc(self.ui) then
                self.ui:handleEvent(Event:new("ShowQidianToc"))
                return true
            end
            return orig_toc(self)
        end
        ReaderToc[MARK_TOC] = true
    end

    local ok_r, ReaderRolling = pcall(require, "apps/reader/modules/readerrolling")
    if ok_r and ReaderRolling and not ReaderRolling[MARK_NAV] then
        local orig_rel = ReaderRolling.onGotoViewRel
        function ReaderRolling:onGotoViewRel(diff)
            if diff and diff < 0 and Patches.isQidianDoc(self.ui) and atDocStart(self) then
                self.ui:handleEvent(Event:new("QidianPrevChapter"))
                return true
            end
            return orig_rel(self, diff)
        end
        ReaderRolling[MARK_NAV] = true
    end

    -- Short tap on inline comment tag: ignore link so KOReader does not pop "Invalid link" and page-turn works.
    local ok_l, ReaderLink = pcall(require, "apps/reader/modules/readerlink")
    if ok_l and ReaderLink and not ReaderLink[MARK_LINK] then
        local orig_tap = ReaderLink.onTap
        function ReaderLink:onTap(arg, ges)
            if self.ui and ges and ges.pos and Patches.isQidianDoc(self.ui)
                    and segAtPoint(self.ui, ges.pos.x, ges.pos.y) then
                return false
            end
            return orig_tap(self, arg, ges)
        end

        local orig_goto = ReaderLink.onGotoLink
        if type(orig_goto) == "function" then
            function ReaderLink:onGotoLink(link, ...)
                local target = type(link) == "table" and (link.xpointer or link.uri) or link
                if type(target) == "string" and Patches.isQidianDoc(self.ui)
                        and target:match("qidian%-para:%s*#?-?%d+") then
                    return true
                end
                return orig_goto(self, link, ...)
            end
        end
        ReaderLink[MARK_LINK] = true
    end
end

-- Registered only on ReaderUI instances displaying a Qidian chapter.
function Patches.registerCommentHold(ui)
    if not Device:isTouchDevice() then return end
    local fullscreen = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 }
    local handled_hold = false
    ui:registerTouchZones({
        {
            id = "qidian_comment_hold",
            ges = "hold",
            screen_zone = fullscreen,
            overrides = {
                "hold_top_left_corner", "hold_top_right_corner",
                "hold_bottom_left_corner", "hold_bottom_right_corner",
                "readerhighlight_hold", "readerfooter_hold",
            },
            handler = function(ges)
                handled_hold = false
                if not ges.pos then return end
                local seg, box = segInTagToRightZone(ui, ges.pos.x, ges.pos.y)
                if not seg then return end
                if ui.highlight then ui.highlight:clear() end
                handled_hold = true
                ui:handleEvent(Event:new("QidianParaReview", seg, box))
                return true
            end,
        },
        {
            id = "qidian_comment_hold_release",
            ges = "hold_release",
            screen_zone = fullscreen,
            overrides = { "readerhighlight_hold_release" },
            handler = function()
                if handled_hold then
                    handled_hold = false
                    return true
                end
            end,
        },
    })
end

return Patches
