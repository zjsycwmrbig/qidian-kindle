-- Non-full-width modal side-sheet comment viewer (minimal, compact, paginated, NO scrollbar).
-- Side ("left" | "right") and width (55%..85%) are configurable in Settings.
local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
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
    on_refresh = nil,
}

local function buildRow(c, content_w)
    local s = UIKit.scale
    local body_sz = Config:getCommentFontSize()
    local user_sz = math.max(12, body_sz - 2)
    local likes_sz = math.max(11, body_sz - 3)
    local user = tostring(Api.nz(c.user) or "匿名")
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
        max_width = math.max(s(60), content_w - lw - s(12)),
    }
    local gap = math.max(s(6), content_w - user_w:getSize().w - lw)
    local head = HorizontalGroup:new{
        align = "center",
        user_w,
        HorizontalSpan:new{ width = gap },
        likes_w,
    }
    local body = TextBoxWidget:new{
        text = tostring(Api.nz(c.content) or ""):gsub("%s+", " "),
        face = Font:getFace("cfont", body_sz),
        width = content_w,
        line_height = 0.16,
    }
    return VerticalGroup:new{
        align = "left",
        VerticalSpan:new{ width = s(6) },
        head,
        VerticalSpan:new{ width = s(2) },
        body,
        VerticalSpan:new{ width = s(6) },
        UIKit.hairline(content_w, Blitbuffer.COLOR_LIGHT_GRAY),
    }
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
    UIManager:show(self, "ui", self.dimen, self.dimen.x, self.dimen.y)
end

function CommentView:dismiss()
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

    -- Store comment DATA tables per page (not live widgets!), so freeing old pages never destroys cached pages.
    self._content_w = content_w
    self._pages = {}
    local cur_page, cur_h = {}, 0
    for _i, c in ipairs(self.comments) do
        local probe = buildRow(c, content_w)
        local rh = probe:getSize().h
        probe:free(true)
        if #cur_page > 0 and cur_h + rh > avail_h then
            self._pages[#self._pages + 1] = cur_page
            cur_page = { c }
            cur_h = rh
        else
            cur_page[#cur_page + 1] = c
            cur_h = cur_h + rh
        end
    end
    if #cur_page > 0 then self._pages[#self._pages + 1] = cur_page end
    if #self._pages == 0 then self._pages[1] = {} end
    self.page = math.max(1, math.min(self.page, #self._pages))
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
            TextWidget:new{ text = _("暂无评论"), face = Font:getFace("smallinfofont", 17) },
        }
    else
        local col = VerticalGroup:new{ align = "left" }
        for _i, c in ipairs(page_items) do
            col[#col + 1] = buildRow(c, self._content_w)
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
    -- Let taps inside the panel propagate to Header buttons, Pager buttons, and BodyTap (which closes).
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
