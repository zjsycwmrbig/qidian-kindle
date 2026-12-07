-- Suwayomi-aligned flat e-ink UI kit:
-- Header, TabBar, Pager + JumpDialog, SettingRow, ProgressBar, FlatButton.
local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local IconWidget = require("ui/widget/iconwidget")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputText = require("ui/widget/inputtext")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local ProgressWidget = require("ui/widget/progresswidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local Screen = Device.screen
local UIKit = {}

function UIKit.scale(px) return Screen:scaleBySize(px) end

function UIKit.hairline(width, color)
    return LineWidget:new{
        dimen = Geom:new{ w = width, h = UIKit.scale(1) },
        background = color or Blitbuffer.COLOR_LIGHT_GRAY,
    }
end

function UIKit.icon(name, px)
    return IconWidget:new{
        icon = name,
        width = UIKit.scale(px or 24),
        height = UIKit.scale(px or 24),
        alpha = true,
    }
end

-- Flat rectangular button (Suwayomi FlatButton: radius=0, optional black fill).
function UIKit.flatButton(opts)
    local btn = Button:new{
        text = opts.text,
        width = opts.width,
        height = UIKit.scale(opts.compact and 32 or 38),
        text_font_face = "smallinfofontbold",
        text_font_size = opts.compact and 15 or 18,
        padding = 0,
        margin = 0,
        bordersize = opts.border or UIKit.scale(opts.compact and 1 or 2),
        radius = 0,
        avoid_text_truncation = false,
        enabled = opts.enabled ~= false,
        callback = opts.callback,
        show_parent = opts.show_parent,
    }
    if opts.filled and btn.enabled then
        btn.frame.background = Blitbuffer.COLOR_BLACK
        btn.label_widget.fgcolor = Blitbuffer.COLOR_WHITE
    end
    return btn
end

-- Flat reading progress bar + percent (Suwayomi reading_progress.lua style).
function UIKit.progressBar(done, total, compact)
    local row = HorizontalGroup:new{ align = "center" }
    local frac, pct
    if total and total > 0 and done and done >= 0 then
        frac = math.max(0, math.min(1, done / total))
        pct = math.floor(frac * 100 + 0.5)
    end
    if frac then
        row[#row + 1] = ProgressWidget:new{
            width = UIKit.scale(compact and 36 or 52),
            height = UIKit.scale(6),
            radius = 0,
            margin_v = 0,
            margin_h = 0,
            percentage = frac,
        }
        row[#row + 1] = HorizontalSpan:new{ width = UIKit.scale(5) }
    end
    row[#row + 1] = TextWidget:new{
        text = pct and (pct .. "%") or "—",
        face = Font:getFace("smallinfofontbold", 14),
    }
    return row
end

-- Flat navigation/setting row (Suwayomi SettingRow style).
local SettingRow = InputContainer:extend{
    label = "",
    value = "",
    detail_line = nil,
    width = nil,
    row_height = nil,
    inset = 18,
    single_line = false,
    leading = nil,
    leading_width = 52,
    trailing = nil,
    hide_chevron = false,
    muted = false,
    callback = nil,
    hold_callback = nil,
}

function SettingRow:init()
    local s = UIKit.scale
    local height = s(self.row_height or (self.single_line and 44 or 64))
    local pad_x = s(self.inset or 18)
    local chev_sz = s(20)
    local lead_w = self.leading and s(self.leading_width or 52) or 0
    local trail_w = self.trailing and (self.trailing:getSize().w + s(8)) or 0
    local chev_w = (self.single_line or self.hide_chevron) and 0 or (chev_sz + s(12))
    local left_w = math.max(s(60), self.width - trail_w - lead_w - 2 * pad_x - chev_w)

    local lbl = TextWidget:new{
        text = self.label or "",
        face = Font:getFace(self.muted and "smallinfofont" or "smallinfofontbold", self.single_line and 17 or 18),
        fgcolor = self.muted and Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK,
        max_width = left_w,
    }
    local content = lbl
    if not self.single_line then
        content = VerticalGroup:new{
            align = "left",
            lbl,
            VerticalSpan:new{ width = s(3) },
            TextWidget:new{
                text = self.value or "",
                face = Font:getFace("x_smallinfofont", 15),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                max_width = left_w,
            },
        }
        if self.detail_line then
            content[#content + 1] = TextWidget:new{
                text = self.detail_line,
                face = Font:getFace("x_smallinfofont", 13),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                max_width = left_w,
            }
        end
    end

    self.dimen = Geom:new{ w = self.width, h = height }
    local row = HorizontalGroup:new{}
    if self.leading then
        row[#row + 1] = CenterContainer:new{ dimen = Geom:new{ w = lead_w, h = height }, self.leading }
    end
    row[#row + 1] = LeftContainer:new{ dimen = Geom:new{ w = left_w, h = height }, content }
    if self.trailing then
        row[#row + 1] = CenterContainer:new{ dimen = Geom:new{ w = trail_w, h = height }, self.trailing }
    end
    if chev_w > 0 then
        row[#row + 1] = CenterContainer:new{
            dimen = Geom:new{ w = chev_w, h = height },
            UIKit.icon("chevron.right", 20),
        }
    end

    self[1] = FrameContainer:new{
        width = self.width,
        height = height,
        padding_left = pad_x,
        padding_right = pad_x,
        padding_top = 0,
        padding_bottom = 0,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        row,
    }
    self.ges_events = {
        TapRow = { GestureRange:new{ ges = "tap", range = self.dimen } },
    }
    if self.hold_callback then
        self.ges_events.HoldRow = { GestureRange:new{ ges = "hold", range = self.dimen } }
    end
end

function SettingRow:getSize() return self.dimen end
function SettingRow:onTapRow() if self.callback then self.callback() end; return true end
function SettingRow:onHoldRow() if self.hold_callback then self.hold_callback() end; return true end

UIKit.SettingRow = SettingRow

-- Flat header icon button.
local HeaderBtn = InputContainer:extend{ icon = nil, callback = nil }
function HeaderBtn:init()
    self[1] = CenterContainer:new{ dimen = self.dimen, UIKit.icon(self.icon, 24) }
    self.ges_events = { TapBtn = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end
function HeaderBtn:getSize() return self.dimen end
function HeaderBtn:onTapBtn() if self.callback then self.callback() end; return true end

function UIKit.headerHeight() return UIKit.scale(55) end

-- Shared flat page header (Suwayomi Header style: 54px + 1px gray bottom line).
function UIKit.header(opts)
    local width = opts.width or Screen:getWidth()
    local h = UIKit.scale(54)
    local bw = UIKit.scale(54)

    local left = HorizontalGroup:new{}
    local right = HorizontalGroup:new{}
    local function add(grp, icon, cb)
        grp[#grp + 1] = HeaderBtn:new{ icon = icon, callback = cb, dimen = Geom:new{ w = bw, h = h } }
    end
    if opts.on_back then add(left, "chevron.left", opts.on_back) end
    if opts.on_menu then add(left, "appbar.menu", opts.on_menu) end
    if opts.on_refresh then add(right, "cre.render.reload", opts.on_refresh) end
    if opts.on_close then add(right, "close", opts.on_close) end

    local side_slots = math.max(1, #left, #right)
    local side_w = side_slots * bw
    if #left < side_slots then left[#left + 1] = HorizontalSpan:new{ width = (side_slots - #left) * bw } end
    if #right < side_slots then table.insert(right, 1, HorizontalSpan:new{ width = (side_slots - #right) * bw }) end

    local title_w = math.max(UIKit.scale(60), width - 2 * side_w)
    local title = TextWidget:new{
        text = opts.title or "",
        face = Font:getFace("smallinfofontbold", opts.compact and 19 or 22),
        max_width = title_w - UIKit.scale(12),
    }

    return FrameContainer:new{
        width = width,
        height = h + UIKit.scale(1),
        padding = 0,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            HorizontalGroup:new{
                left,
                CenterContainer:new{ dimen = Geom:new{ w = title_w, h = h }, title },
                right,
            },
            UIKit.hairline(width, Blitbuffer.COLOR_GRAY),
        },
    }
end

-- Bottom TabBar (exact Suwayomi TabBar style: 74px high, 2px black top indicator on active tab).
local TabBtn = InputContainer:extend{
    tab_id = nil, label = nil, icon = nil, selected = false, callback = nil,
}
function TabBtn:init()
    local s = UIKit.scale
    self[1] = FrameContainer:new{
        width = self.dimen.w,
        height = self.dimen.h,
        padding = 0,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            LineWidget:new{
                dimen = Geom:new{ w = self.dimen.w, h = s(2) },
                background = self.selected and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
            },
            CenterContainer:new{
                dimen = Geom:new{ w = self.dimen.w, h = self.dimen.h - s(2) },
                VerticalGroup:new{
                    align = "center",
                    UIKit.icon(self.icon, 25),
                    VerticalSpan:new{ width = s(4) },
                    TextWidget:new{
                        text = self.label,
                        face = Font:getFace(self.selected and "smallinfofontbold" or "smallinfofont", 16),
                        max_width = self.dimen.w - s(8),
                    },
                },
            },
        },
    }
    self.ges_events = { TapTab = { GestureRange:new{ ges = "tap", range = self.dimen } } }
end
function TabBtn:getSize() return self.dimen end
function TabBtn:onTapTab() if self.callback then self.callback(self.tab_id) end; return true end

function UIKit.tabBarHeight() return UIKit.scale(75) end

function UIKit.tabBar(opts)
    local sw = opts.width or Screen:getWidth()
    local bh = UIKit.scale(74)
    local bw = math.floor(sw / #opts.items)
    local row = HorizontalGroup:new{}
    for i, it in ipairs(opts.items) do
        local w = (i == #opts.items) and (sw - bw * (#opts.items - 1)) or bw
        row[#row + 1] = TabBtn:new{
            tab_id = it.id,
            label = it.label,
            icon = it.icon,
            selected = opts.active == it.id,
            callback = opts.on_select,
            dimen = Geom:new{ w = w, h = bh },
        }
    end
    return FrameContainer:new{
        width = sw,
        height = bh + UIKit.scale(1),
        padding = 0,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            UIKit.hairline(sw, Blitbuffer.COLOR_GRAY),
            row,
        },
    }
end

-- Suwayomi-style JumpDialog (页码 / 项码 jump, triggered by tapping `page/total` in Pager).
local JumpDialog = InputContainer:extend{
    modal = true,
    stop_events_propagation = true,
    is_always_active = true,
}

local function toInt(v) return tonumber(tostring(v or ""):match("^%s*(%d+)%s*$")) end

function JumpDialog:init()
    local s = UIKit.scale
    local inset, border = s(18), s(1)
    local inner = math.min(Screen:getWidth() - 2 * s(20), s(320)) - 2 * (inset + border)
    local lbl_w, pad = s(62), s(6)
    local inp_w = inner - lbl_w - 2 * (pad + border)
    local lbl_face = Font:getFace("smallinfofontbold", 16)
    local function field(max_v, hint_default)
        return InputText:new{
            parent = self, focused = false, width = inp_w,
            hint = max_v and ("1 – " .. max_v) or hint_default,
            padding = pad, margin = 0, bordersize = border, scroll = true,
            input_type = "number", face = Font:getFace("smallinfofont", 16),
            enter_callback = function() self:submit() end,
        }
    end
    self.page_input = field(self.model.total, "输入页码")
    self.item_input = self.model.item_count and field(self.model.item_count, "输入序号") or nil

    local col = VerticalGroup:new{ align = "left" }
    local function addRow(name, inp)
        col[#col + 1] = HorizontalGroup:new{
            align = "center",
            LeftContainer:new{
                dimen = Geom:new{ w = lbl_w, h = inp:getSize().h },
                TextWidget:new{ text = name, face = lbl_face },
            },
            inp,
        }
    end
    addRow("页码", self.page_input)
    if self.item_input then
        col[#col + 1] = VerticalSpan:new{ width = s(10) }
        addRow("项码", self.item_input)
    end
    col[#col + 1] = VerticalSpan:new{ width = s(16) }
    col[#col + 1] = UIKit.flatButton{
        text = "跳转", width = inner, filled = true, show_parent = self,
        callback = function() self:submit() end,
    }

    self.frame = FrameContainer:new{
        padding = inset, bordersize = border, background = Blitbuffer.COLOR_WHITE, col,
    }
    self.frame:getSize()
    self[1] = CenterContainer:new{ dimen = Screen:getSize():copy(), ignore_if_over = "height", self.frame }
    self.ges_events = { TapOutside = { GestureRange:new{ ges = "tap", range = Screen:getSize() } } }
    if Device:hasKeys() then self.key_events = { CloseDialog = { { Device.input.group.Back } } } end
end

function JumpDialog:getFocusableWidgetXY() end
function JumpDialog:onShowKeyboard()
    if self.focused then return end
    self:onSwitchFocus(self.page_input)
end
function JumpDialog:onKeyboardHeightChanged()
    local f = self.focused
    self[1].dimen.h = Screen:getHeight() - (f and f:isKeyboardVisible() and f:getKeyboardDimen().h or 0)
end
function JumpDialog:onSwitchFocus(field)
    if self.focused and self.focused ~= field then
        self.focused:onCloseKeyboard()
        self.focused:unfocus()
    end
    self.focused = field
    field:focus()
    field:onShowKeyboard()
    self:onKeyboardHeightChanged()
    UIManager:setDirty(self, "ui")
    return true
end
function JumpDialog:onTapOutside(_, ges)
    if ges.pos:notIntersectWith(self.frame.dimen) then
        if self.focused and self.focused:isKeyboardVisible() then
            self.focused:onCloseKeyboard()
            self:onKeyboardHeightChanged()
            UIManager:setDirty(self, "ui")
        else
            self:onCloseDialog()
        end
    end
    return true
end
function JumpDialog:onCloseDialog()
    if self.focused then self.focused:onCloseKeyboard() end
    UIManager:close(self)
    return true
end
function JumpDialog:submit()
    local m = self.model
    local it_txt = self.item_input and self.item_input:getText() or ""
    local pg_txt = self.page_input:getText() or ""
    if it_txt == "" and pg_txt == "" then
        UIManager:show(InfoMessage:new{ text = "请输入页码或项码", timeout = 2 })
        return
    end
    if it_txt ~= "" then
        local idx = toInt(it_txt)
        if not idx or idx < 1 or (m.item_count and idx > m.item_count) then
            UIManager:show(InfoMessage:new{ text = "项码超出范围", timeout = 2 })
            return
        end
        self:onCloseDialog()
        if m.go_item then m.go_item(idx)
        elseif m.page_size then m.go(math.ceil(idx / m.page_size)) end
        return
    end
    local pg = toInt(pg_txt)
    if not pg or pg < 1 or (m.total and pg > m.total) then
        UIManager:show(InfoMessage:new{ text = "页码超出范围", timeout = 2 })
        return
    end
    self:onCloseDialog()
    m.go(pg)
end

-- Suwayomi Pager (`|<` `<` `page/total` `>` `>|`, tapping `page/total` opens JumpDialog).
function UIKit.pagerHeight() return UIKit.scale(39) end

function UIKit.pager(parent, width, model)
    local total = math.max(1, model.total or 1)
    local page = math.max(1, math.min(model.page or 1, total))
    local ph = UIKit.scale(38)
    local bw = math.min(UIKit.scale(50), math.floor(width / 7))
    local row = HorizontalGroup:new{}
    local function ctrl(icon, text, enabled, cb)
        local btn = Button:new{
            icon = icon, text = text, bordersize = 0, padding = 0,
            width = icon and bw or nil, height = ph,
            padding_h = text and UIKit.scale(12) or 0,
            margin = 0, icon_width = UIKit.scale(22), icon_height = UIKit.scale(22),
            text_font_bold = false, text_font_size = 17,
            show_parent = parent, callback = cb,
        }
        btn:enableDisable(enabled and not model.busy)
        row[#row + 1] = btn
    end
    ctrl("chevron.first", nil, page > 1, function() model.go(1) end)
    ctrl("chevron.left", nil, page > 1, function() model.go(page - 1) end)
    ctrl(nil, string.format("%d/%d", page, total), total > 1, function()
        local dlg = JumpDialog:new{ model = model }
        UIManager:show(dlg)
        dlg:onShowKeyboard()
    end)
    ctrl("chevron.right", nil, page < total, function() model.go(page + 1) end)
    ctrl("chevron.last", nil, page < total, function() model.go(total) end)

    return FrameContainer:new{
        width = width,
        height = ph + UIKit.scale(1),
        padding = 0,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            UIKit.hairline(width, Blitbuffer.COLOR_LIGHT_GRAY),
            CenterContainer:new{ dimen = Geom:new{ w = width, h = ph }, row },
        },
    }
end

return UIKit
