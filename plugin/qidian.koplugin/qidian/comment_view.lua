-- Non-full-width modal side-sheet comment viewer (minimal, compact, paginated, NO scrollbar).
-- Supports clickable comments with sub-comments (distinct UI) and bottom "Load Next Page" button
-- for both level-1 comments and sub-comments.
local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Api = require("qidian.api")
local Config = require("qidian.config")
local UIKit = require("qidian.ui_kit")
local _ = require("gettext")

local Screen = Device.screen

local CommentView = InputContainer:extend{
    modal = true,
    stop_events_propagation = true,
    title = "",
    comments = nil,
    total = 0,
    page = 1,
    api_page = 1,
    has_more = false,
    loading_more = false,
    is_replies = false,
    parent_comment = nil,
    on_refresh = nil,
    on_open_replies = nil,
    on_load_more = nil,
    on_dismiss = nil,
}

-- Clickable wrapper that updates its live screen rect via InputContainer:paintTo.
local TapItem = InputContainer:extend{ callback = nil }
function TapItem:init()
    local sz = self[1]:getSize()
    self.dimen = Geom:new{ w = sz.w, h = sz.h }
    self.ges_events = {
        TapItemGes = { GestureRange:new{ ges = "tap", range = self.dimen } },
    }
end
function TapItem:getSize() return self.dimen end
function TapItem:onTapItemGes()
    if self.callback then self.callback() end
    return true
end

local function buildParentCard(c, content_w)
    local s = UIKit.scale
    local body_sz = math.max(13, Config:getCommentFontSize() - 1)
    local user_sz = math.max(12, body_sz - 1)
    local pad = s(8)
    local inner_w = math.max(s(80), content_w - pad * 2 - s(2))
    local user = tostring(Api.nz(c.user) or "匿名")
    local head = TextWidget:new{
        text = "原评论 · " .. user,
        face = Font:getFace("smallinfofontbold", user_sz),
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        max_width = inner_w,
    }
    local body = TextBoxWidget:new{
        text = tostring(Api.nz(c.content) or ""):gsub("%s+", " "),
        face = Font:getFace("cfont", body_sz),
        width = inner_w,
        line_height = 0.14,
    }
    local box = FrameContainer:new{
        width = content_w,
        padding = pad,
        margin = 0,
        bordersize = s(1),
        color = Blitbuffer.COLOR_DARK_GRAY,
        background = Blitbuffer.COLOR_GRAY_E,
        VerticalGroup:new{ align = "left", head, VerticalSpan:new{ width = s(3) }, body },
    }
    return VerticalGroup:new{
        align = "left",
        VerticalSpan:new{ width = s(4) },
        box,
        VerticalSpan:new{ width = s(6) },
    }
end

local function buildLoadMoreRow(view, content_w, interactive)
    local s = UIKit.scale
    local shown = #(view.comments or {})
    local total = tonumber(view.total) or shown
    local label
    if view.loading_more then
        label = _("正在加载下一页…")
    elseif total > shown then
        label = string.format("加载下一页（已展示 %d / %d） ▸", shown, total)
    else
        label = _("加载下一页 ▸")
    end
    local btn = UIKit.flatButton{
        text = label,
        width = content_w,
        compact = true,
        border = s(1),
        enabled = not view.loading_more,
        show_parent = view,
        callback = interactive and function()
            if view.loading_more or not view.on_load_more then return end
            view.loading_more = true
            view:redraw()
            view.on_load_more((tonumber(view.api_page) or 1) + 1, view)
        end or nil,
    }
    return VerticalGroup:new{
        align = "left",
        VerticalSpan:new{ width = s(8) },
        btn,
        VerticalSpan:new{ width = s(8) },
    }
end

local function buildCommentRow(view, c, content_w, interactive)
    local s = UIKit.scale
    local body_sz = Config:getCommentFontSize()
    local user_sz = math.max(12, body_sz - 2)
    local likes_sz = math.max(11, body_sz - 3)
    local rc = tonumber(c.reply_count) or 0
    local has_replies = (not view.is_replies) and rc > 0 and (Api.nz(c.root_id) or Api.nz(c.id)) ~= nil
    local bar_w = has_replies and s(3) or 0
    local bar_gap = has_replies and s(7) or 0
    local text_w = content_w - bar_w - bar_gap

    local user = tostring(Api.nz(c.user) or "匿名")
    local reply_to = Api.nz(c.reply_to)
    if view.is_replies and type(reply_to) == "string" and reply_to ~= "" then
        user = user .. " ▸ " .. reply_to
    end
    local likes = tonumber(c.likes) or 0
    local likes_w = TextWidget:new{
        text = "赞 " .. tostring(likes),
        face = Font:getFace("x_smallinfofont", likes_sz),
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
    }
    local lw = likes_w:getSize().w
    local user_w = TextWidget:new{
        text = user,
        face = Font:getFace("smallinfofontbold", user_sz),
        max_width = math.max(s(60), text_w - lw - s(12)),
    }
    local gap = math.max(s(6), text_w - user_w:getSize().w - lw)
    local head = HorizontalGroup:new{
        align = "center",
        user_w,
        HorizontalSpan:new{ width = gap },
        likes_w,
    }
    local body = TextBoxWidget:new{
        text = tostring(Api.nz(c.content) or ""):gsub("%s+", " "),
        face = Font:getFace("cfont", body_sz),
        width = text_w,
        line_height = 0.16,
    }

    local inner_col = VerticalGroup:new{
        align = "left",
        head,
        VerticalSpan:new{ width = s(2) },
        body,
    }

    if has_replies then
        -- Distinct bordered reply pill so clickable comments with sub-comments stand out clearly on e-ink.
        local pill_txt = TextWidget:new{
            text = string.format("↳ 查看 %d 条子评论 ▸", rc),
            face = Font:getFace("smallinfofontbold", math.max(12, body_sz - 3)),
            fgcolor = Blitbuffer.COLOR_BLACK,
            max_width = math.max(s(60), text_w - s(16)),
        }
        local pill = FrameContainer:new{
            padding_left = s(7),
            padding_right = s(7),
            padding_top = s(2),
            padding_bottom = s(2),
            margin = 0,
            bordersize = s(1),
            color = Blitbuffer.COLOR_DARK_GRAY,
            background = Blitbuffer.COLOR_GRAY_E,
            pill_txt,
        }
        inner_col[#inner_col + 1] = VerticalSpan:new{ width = s(4) }
        inner_col[#inner_col + 1] = pill
    end

    local content_block = inner_col
    if has_replies then
        local ch = inner_col:getSize().h
        content_block = HorizontalGroup:new{
            align = "top",
            LineWidget:new{
                dimen = Geom:new{ w = bar_w, h = ch },
                background = Blitbuffer.COLOR_BLACK,
            },
            HorizontalSpan:new{ width = bar_gap },
            inner_col,
        }
    end

    local row = VerticalGroup:new{
        align = "left",
        VerticalSpan:new{ width = s(6) },
        content_block,
        VerticalSpan:new{ width = s(6) },
        UIKit.hairline(content_w, has_replies and Blitbuffer.COLOR_GRAY or Blitbuffer.COLOR_LIGHT_GRAY),
    }

    if interactive and has_replies and view.on_open_replies then
        return TapItem:new{
            callback = function()
                view.on_open_replies(c, view)
            end,
            row,
        }
    end
    return row
end

local function buildEntry(view, entry, content_w, interactive)
    if entry._parent then
        return buildParentCard(entry.comment, content_w)
    elseif entry._load_more then
        return buildLoadMoreRow(view, content_w, interactive)
    end
    return buildCommentRow(view, entry, content_w, interactive)
end

function CommentView:init()
    self.comments = self.comments or {}
    local bounds = Screen:getSize()
    local pct = Config:getCommentWidth()
    local side = Config:getCommentSide()
    local pw = math.floor(bounds.w * pct / 100)
    local px = (side == "left") and 0 or (bounds.w - pw)

    self._side = side
    self.dimen = Geom:new{ x = px, y = 0, w = pw, h = bounds.h }
    self.ges_events = {
        TapOutside = { GestureRange:new{ ges = "tap", range = bounds } },
        Swipe = { GestureRange:new{ ges = "swipe", range = bounds } },
    }
    if Device:hasKeys() then
        self.key_events = { CloseComments = { { Device.input.group.Back } } }
    end
    self:paginate()
    self:build()
end

function CommentView:show()
    self._alive = true
    UIManager:show(self, "ui", self.dimen, self.dimen.x, self.dimen.y)
end

function CommentView:dismiss()
    self._alive = false
    if self.on_dismiss then pcall(self.on_dismiss, self) end
    UIManager:close(self, "ui", self.dimen)
    return true
end
CommentView.onCloseComments = CommentView.dismiss

function CommentView:paginate()
    local s = UIKit.scale
    local border = s(1)
    local inner_w = self.dimen.w - 2 * border
    local pad_x = s(14)
    local content_w = inner_w - pad_x * 2
    local avail_h = self.dimen.h - 2 * border - UIKit.headerHeight() - UIKit.pagerHeight() - s(10)

    local entries = {}
    if self.is_replies and self.parent_comment then
        entries[#entries + 1] = { _parent = true, comment = self.parent_comment }
    end
    for _i, c in ipairs(self.comments) do
        entries[#entries + 1] = c
    end
    if self.has_more and self.on_load_more then
        entries[#entries + 1] = { _load_more = true }
    end

    self._content_w = content_w
    self._pages = {}
    local cur_page, cur_h = {}, 0
    for _i, entry in ipairs(entries) do
        local probe = buildEntry(self, entry, content_w, false)
        local rh = probe:getSize().h
        probe:free(true)
        if #cur_page > 0 and cur_h + rh > avail_h then
            self._pages[#self._pages + 1] = cur_page
            cur_page = { entry }
            cur_h = rh
        else
            cur_page[#cur_page + 1] = entry
            cur_h = cur_h + rh
        end
    end
    if #cur_page > 0 then self._pages[#self._pages + 1] = cur_page end
    if #self._pages == 0 then self._pages[1] = {} end
    self.page = math.max(1, math.min(self.page, #self._pages))
end

function CommentView:appendPage(new_comments, new_total, has_more, new_api_page)
    if not self._alive then return end
    local seen = {}
    for _i, c in ipairs(self.comments) do
        local id = Api.nz(c.id)
        if id then seen[tostring(id)] = true end
    end
    local added = 0
    for _i, c in ipairs(new_comments or {}) do
        local id = Api.nz(c.id)
        if not id or not seen[tostring(id)] then
            if id then seen[tostring(id)] = true end
            self.comments[#self.comments + 1] = c
            added = added + 1
        end
    end
    if tonumber(new_total) and tonumber(new_total) > (tonumber(self.total) or 0) then
        self.total = tonumber(new_total)
    end
    self.api_page = tonumber(new_api_page) or (self.api_page + 1)
    self.has_more = (has_more == true) and (added > 0)
    self.loading_more = false
    local prev_pages = #self._pages
    self:paginate()
    -- If new items spilled onto the next UI page, jump cleanly to show them immediately.
    if added > 0 and self.page == prev_pages and #self._pages > prev_pages then
        local last_old = self._pages[prev_pages]
        if last_old and #last_old == 1 and last_old[1]._load_more then
            self.page = prev_pages
        end
    end
    self:redraw()
end

function CommentView:setLoadError(msg)
    if not self._alive then return end
    self.loading_more = false
    self:redraw()
    UIManager:show(InfoMessage:new{ text = tostring(msg or _("加载下一页失败")), timeout = 2.5 })
end

local BodyTap = InputContainer:extend{ on_tap = nil, tap_range = nil }
function BodyTap:init()
    self.ges_events = { TapBody = { GestureRange:new{ ges = "tap", range = self.tap_range or self.dimen } } }
end
function BodyTap:onTapBody()
    if self.on_tap then self.on_tap() end
    return true
end

function CommentView:build()
    local s = UIKit.scale
    local border = s(1)
    local inner_w = self.dimen.w - 2 * border
    local inner_h = self.dimen.h - 2 * border
    local pad_x = s(14)
    local body_h = inner_h - UIKit.headerHeight() - UIKit.pagerHeight()

    local hdr_title = string.format("%s（%d）", self.title, tonumber(self.total) or #self.comments)
    local header = UIKit.header{
        width = inner_w,
        title = hdr_title,
        compact = true,
        on_refresh = self.on_refresh and function()
            self:dismiss()
            self.on_refresh()
        end or nil,
        on_close = function() self:dismiss() end,
    }

    local page_items = self._pages[self.page] or {}
    local body_content
    if #page_items == 0 then
        body_content = CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = body_h },
            TextWidget:new{ text = self.is_replies and _("暂无子评论") or _("暂无评论"), face = Font:getFace("smallinfofont", 17) },
        }
    else
        local col = VerticalGroup:new{ align = "left" }
        for _i, entry in ipairs(page_items) do
            col[#col + 1] = buildEntry(self, entry, self._content_w, true)
        end
        body_content = FrameContainer:new{
            width = inner_w,
            height = body_h,
            padding_left = pad_x,
            padding_right = pad_x,
            padding_top = s(2),
            padding_bottom = 0,
            margin = 0,
            bordersize = 0,
            background = Blitbuffer.COLOR_WHITE,
            col,
        }
    end

    local body_wrap = BodyTap:new{
        dimen = Geom:new{ w = inner_w, h = body_h },
        tap_range = Geom:new{
            x = self.dimen.x + border,
            y = self.dimen.y + border + UIKit.headerHeight(),
            w = inner_w,
            h = body_h,
        },
        on_tap = function() self:dismiss() end,
        body_content,
    }

    local pager = UIKit.pager(self, inner_w, {
        page = self.page,
        total = #self._pages,
        go = function(p)
            self.page = p
            self:redraw()
        end,
    })

    local old = self[1]
    self[1] = FrameContainer:new{
        width = self.dimen.w,
        height = self.dimen.h,
        padding = 0,
        margin = 0,
        bordersize = border,
        color = Blitbuffer.COLOR_BLACK,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{ align = "left", header, body_wrap, pager },
    }
    if old then old:free(true) end
end

function CommentView:redraw()
    self:build()
    UIManager:setDirty(self, "ui", self.dimen)
end

function CommentView:onTapOutside(_, ges)
    if ges.pos:notIntersectWith(self.dimen) then
        self:dismiss()
        return true
    end
    -- Let taps inside the panel propagate to Header buttons, TapItem rows, LoadMore button, Pager, and BodyTap.
    return false
end

function CommentView:onSwipe(_, ges)
    if ges.pos:notIntersectWith(self.dimen) then
        self:dismiss()
        return true
    end
    if ges.direction == "west" and self.page < #self._pages then
        self.page = self.page + 1
        self:redraw()
        return true
    elseif ges.direction == "east" and self.page > 1 then
        self.page = self.page - 1
        self:redraw()
        return true
    end
    return true
end

return CommentView
