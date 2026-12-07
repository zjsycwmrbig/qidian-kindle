-- Suwayomi-style left side drawer modal menu (anchored below header, tap outside / swipe west to dismiss).
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local UIKit = require("qidian.ui_kit")

local Drawer = InputContainer:extend{
    modal = true,
    stop_events_propagation = true,
    owner = nil,
    actions = nil,
}

function Drawer:init()
    local bounds = Device.screen:getSize()
    local w = math.min(UIKit.scale(290), math.floor(bounds.w * 0.60))
    local top = self.owner and self.owner.drawer_top or UIKit.headerHeight()
    local h = self.owner and self.owner.drawer_height or (bounds.h - top)
    self.dimen = Geom:new{ x = 0, y = top, w = w, h = h }

    local border = UIKit.scale(1)
    local inner_w = w - 2 * border
    local col = VerticalGroup:new{ align = "left" }
    for _i, act in ipairs(self.actions or {}) do
        col[#col + 1] = UIKit.SettingRow:new{
            width = inner_w,
            single_line = true,
            row_height = 46,
            inset = 14,
            leading_width = 34,
            leading = act.icon and UIKit.icon(act.icon, 20) or nil,
            label = act.label,
            callback = function()
                self:dismiss()
                if act.callback then act.callback() end
            end,
        }
        col[#col + 1] = UIKit.hairline(inner_w, Blitbuffer.COLOR_LIGHT_GRAY)
    end

    self[1] = FrameContainer:new{
        width = w,
        height = h,
        padding = 0,
        margin = 0,
        bordersize = border,
        color = Blitbuffer.COLOR_BLACK,
        background = Blitbuffer.COLOR_WHITE,
        col,
    }
    self.ges_events = {
        DrawerTap = { GestureRange:new{ ges = "tap", range = bounds } },
        DrawerSwipe = { GestureRange:new{ ges = "swipe", range = bounds } },
    }
    if Device:hasKeys() then
        self.key_events = { CloseDrawer = { { Device.input.group.Back } } }
    end
end

function Drawer:dismiss()
    if self.owner and self.owner.drawer == self then
        UIManager:close(self, "ui", self.dimen)
    else
        UIManager:close(self)
    end
    return true
end

function Drawer:onCloseDialog() return self:dismiss() end
Drawer.onCloseDrawer = Drawer.onCloseDialog
Drawer.onSetDimensions = Drawer.dismiss

function Drawer:onCloseWidget()
    if self.owner and self.owner.drawer == self then
        self.owner.drawer = nil
    end
end

function Drawer:onDrawerTap(_, ges)
    if ges.pos:notIntersectWith(self.dimen) then self:dismiss() end
    return true
end

function Drawer:onDrawerSwipe(_, ges)
    if ges.direction == "west" then self:dismiss() end
    return true
end

return Drawer
