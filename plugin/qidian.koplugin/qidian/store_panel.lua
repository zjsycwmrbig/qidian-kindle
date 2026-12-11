-- Bookstore ("书城") view and Book Detail panel aligned with the flat monochrome e-ink UIKit.
local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local CenterContainer = require("ui/widget/container/centercontainer")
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
local LeftContainer = require("ui/widget/container/leftcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local RightContainer = require("ui/widget/container/rightcontainer")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local TopContainer = require("ui/widget/container/topcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local Api = require("qidian.api")
local Cache = require("qidian.cache")
local CachePanel = require("qidian.cache_panel")
local Config = require("qidian.config")
local UIKit = require("qidian.ui_kit")
local _ = require("gettext")

local StorePanel = {}

local CHANNELS = {
    { id = "hotsales", label = "畅销", title = "畅销榜" },
    { id = "yuepiao", label = "月票", title = "月票榜" },
    { id = "readindex", label = "阅读", title = "阅读指数榜" },
    { id = "recom", label = "推荐", title = "推荐票榜" },
    { id = "finish", label = "完本", title = "完本精选" },
}

local CHANNEL_TITLES = {
    hotsales = "畅销榜",
    yuepiao = "月票榜",
    readindex = "阅读指数榜",
    recom = "推荐票榜",
    finish = "完本精选",
    home = "首页推荐",
}

local function nz(v)
    local r = Api.nz and Api.nz(v) or v
    if type(r) == "string" then
        local trimmed = r:match("^%s*(.-)%s*$")
        return trimmed ~= "" and trimmed or nil
    end
    return nil
end

local function trim(s)
    if type(s) ~= "string" then return "" end
    return s:match("^%s*(.-)%s*$") or ""
end

local function hashStr(str)
    local h = 5381
    for i = 1, #str do
        h = (h * 33 + str:byte(i)) % 4294967296
    end
    return string.format("%08x", h)
end

local function storeCacheKey(channel, page, query)
    local q = trim(query or "")
    local p = math.max(1, tonumber(page) or 1)
    if q ~= "" then
        return "search_" .. hashStr(q:lower()) .. "_p" .. tostring(p)
    end
    return tostring(channel or "hotsales") .. "_p" .. tostring(p)
end

local function formatTime(ts)
    local n = tonumber(ts)
    if not n or n <= 0 then return "" end
    return os.date("%m-%d %H:%M", n)
end

local function joinMeta(parts)
    local out = {}
    for _i, p in ipairs(parts) do
        local s = nz(p)
        if s then out[#out + 1] = s end
    end
    return table.concat(out, " · ")
end

local function isBookInShelf(home, book)
    if not book or not book.book_id then return false end
    if home and home.isOnShelf and home:isOnShelf(book.book_id) then return true end
    return book.in_shelf == true
end

local function mergeBook(base, extra)
    local out = {}
    if type(base) == "table" then
        for k, v in pairs(base) do out[k] = v end
    end
    if type(extra) == "table" then
        for k, v in pairs(extra) do
            if k == "in_shelf" or k == "is_vip" then
                out[k] = (out[k] == true) or (v == true)
            elseif k == "tags" then
                if type(v) == "table" and #v > 0 then out[k] = v end
            elseif nz(v) ~= nil or (type(v) == "number" and v > 0) then
                out[k] = v
            end
        end
    end
    return out
end

local function utf8Chars(str)
    local chars = {}
    for ch in tostring(str or ""):gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        chars[#chars + 1] = ch
    end
    return chars
end

local function paginateSynopsis(text, chars_per_line, max_lines)
    local cleaned = trim(tostring(text or ""))
    if cleaned == "" then return { "暂无作品简介。" } end
    local cpl = math.max(12, math.floor(chars_per_line or 24))
    local lim = math.max(3, math.floor(max_lines or 8))
    local visual_lines = {}
    for raw_para in (cleaned .. "\n"):gmatch("(.-)\n") do
        local para = trim(raw_para)
        if para ~= "" then
            local chars = utf8Chars(para)
            local buf, weight = {}, 0
            for _i, ch in ipairs(chars) do
                local w = (#ch == 1) and 0.55 or 1.0
                if weight + w > cpl and #buf > 0 then
                    visual_lines[#visual_lines + 1] = table.concat(buf)
                    buf, weight = { ch }, w
                else
                    buf[#buf + 1] = ch
                    weight = weight + w
                end
            end
            if #buf > 0 then
                visual_lines[#visual_lines + 1] = table.concat(buf)
            end
            visual_lines[#visual_lines + 1] = ""
        end
    end
    while #visual_lines > 0 and visual_lines[#visual_lines] == "" do
        table.remove(visual_lines)
    end
    if #visual_lines == 0 then return { "暂无作品简介。" } end

    local pages, cur = {}, {}
    for _i, ln in ipairs(visual_lines) do
        if #cur == 0 and ln == "" then
            -- skip leading blank line on a new page
        elseif #cur >= lim then
            while #cur > 0 and cur[#cur] == "" do table.remove(cur) end
            pages[#pages + 1] = table.concat(cur, "\n")
            cur = (ln ~= "") and { ln } or {}
        else
            cur[#cur + 1] = ln
        end
    end
    while #cur > 0 and cur[#cur] == "" do table.remove(cur) end
    if #cur > 0 then
        pages[#pages + 1] = table.concat(cur, "\n")
    end
    return #pages > 0 and pages or { cleaned }
end

local function mkBadge(text, max_w, opts)
    local s = UIKit.scale
    opts = opts or {}
    local filled = opts.filled == true
    local font_size = opts.font_size or 11
    return FrameContainer:new{
        bordersize = 1,
        color = Blitbuffer.COLOR_BLACK,
        padding = s(3),
        padding_top = 0,
        padding_bottom = 0,
        background = filled and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
        TextWidget:new{
            text = text,
            face = Font:getFace("smallinfofontbold", font_size),
            fgcolor = filled and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK,
            max_width = max_w,
        },
    }
end

-- Physical-book-styled cover with stacked right/bottom page edges.
-- Renders a typographic print-cover mockup before the remote JPEG arrives.
local function buildStyledCover(home, book, cover_w, cover_h, opts)
    local s = UIKit.scale
    opts = opts or {}
    local stack = opts.compact and s(2) or s(4)
    local step = math.max(1, math.floor(stack / 2))
    local inner_w = math.max(s(24), cover_w - 2)
    local inner_h = math.max(s(32), cover_h - 2)

    local face_widget
    if book and book.book_id and Cache.hasCover(book.book_id) then
        face_widget = ImageWidget:new{
            original_in_nightmode = true,
            file = Cache.coverPath(book.book_id),
            width = inner_w,
            height = inner_h,
            scale_factor = 0,
        }
    else
        local spine_w = opts.compact and s(4) or s(7)
        local pad_x = opts.compact and s(4) or s(7)
        local text_w = math.max(s(16), inner_w - spine_w - pad_x * 2 - 1)
        local title_size = opts.large and 17 or (opts.compact and 11 or 13)
        local author_size = opts.large and 12 or (opts.compact and 9 or 10)
        local title_txt = nz(book and book.title) or "起点作品"
        local author_txt = nz(book and book.author)
        local cat_txt = (not opts.compact) and nz(book and book.category) or nil

        local col = VerticalGroup:new{ align = "center" }
        if cat_txt then
            col[#col + 1] = TextWidget:new{
                text = cat_txt,
                face = Font:getFace("x_smallinfofont", math.max(9, author_size - 1)),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                max_width = text_w,
            }
            col[#col + 1] = VerticalSpan:new{ width = s(4) }
        end
        col[#col + 1] = TextBoxWidget:new{
            text = title_txt,
            face = Font:getFace("smallinfofontbold", title_size),
            width = text_w,
            alignment = "center",
            line_height = 0.14,
            height = math.floor(inner_h * 0.56),
            height_overflow_show_ellipsis = true,
        }
        col[#col + 1] = VerticalSpan:new{ width = s(4) }
        col[#col + 1] = FrameContainer:new{
            width = math.max(s(12), math.floor(text_w * 0.45)),
            height = 1,
            padding = 0,
            margin = 0,
            bordersize = 0,
            background = Blitbuffer.COLOR_GRAY_3,
            VerticalSpan:new{ width = 1 },
        }
        if author_txt then
            col[#col + 1] = VerticalSpan:new{ width = s(4) }
            col[#col + 1] = TextWidget:new{
                text = author_txt,
                face = Font:getFace("x_smallinfofont", author_size),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                max_width = text_w,
            }
        end

        local spine = FrameContainer:new{
            width = spine_w,
            height = inner_h,
            padding = 0,
            margin = 0,
            bordersize = 0,
            background = Blitbuffer.COLOR_GRAY_E,
            VerticalSpan:new{ width = inner_h },
        }
        local crease = FrameContainer:new{
            width = 1,
            height = inner_h,
            padding = 0,
            margin = 0,
            bordersize = 0,
            background = Blitbuffer.COLOR_GRAY_9,
            VerticalSpan:new{ width = inner_h },
        }
        local content_box = CenterContainer:new{
            dimen = Geom:new{ w = inner_w - spine_w - 1, h = inner_h },
            FrameContainer:new{
                width = math.max(s(16), inner_w - spine_w - s(7)),
                height = math.max(s(22), inner_h - s(8)),
                padding = s(2),
                margin = 0,
                bordersize = opts.compact and 0 or 1,
                color = Blitbuffer.COLOR_GRAY_B,
                background = Blitbuffer.COLOR_WHITE,
                CenterContainer:new{
                    dimen = Geom:new{
                        w = math.max(s(12), inner_w - spine_w - s(13)),
                        h = math.max(s(18), inner_h - s(14)),
                    },
                    col,
                },
            },
        }
        face_widget = HorizontalGroup:new{ align = "center", spine, crease, content_box }
    end

    local face_layers = {
        dimen = Geom:new{ w = inner_w, h = inner_h },
        allow_mirroring = false,
        CenterContainer:new{ dimen = Geom:new{ w = inner_w, h = inner_h }, face_widget },
    }
    local rank = opts.show_rank ~= false and book and tonumber(book.rank) or nil
    if rank and rank >= 1 then
        local rb = mkBadge("#" .. tostring(math.floor(rank)), inner_w - s(4), {
            filled = rank <= 3,
            font_size = opts.compact and 9 or 11,
        })
        rb.overlap_offset = { 0, 0 }
        face_layers[#face_layers + 1] = rb
    end
    if opts.show_shelf ~= false and isBookInShelf(home, book) then
        local sb = mkBadge("在架", inner_w - s(4), {
            filled = false,
            font_size = opts.compact and 9 or 10,
        })
        sb.overlap_align = "right"
        face_layers[#face_layers + 1] = sb
    end
    if opts.show_vip ~= false and book and book.is_vip then
        local vb = mkBadge("VIP", inner_w - s(4), {
            filled = false,
            font_size = opts.compact and 9 or 10,
        })
        vb.overlap_offset = { 0, math.max(0, inner_h - vb:getSize().h) }
        face_layers[#face_layers + 1] = vb
    end

    local front = FrameContainer:new{
        width = cover_w,
        height = cover_h,
        padding = 0,
        margin = 0,
        bordersize = 1,
        color = Blitbuffer.COLOR_BLACK,
        background = Blitbuffer.COLOR_WHITE,
        OverlapGroup:new(face_layers),
    }
    local page_back = FrameContainer:new{
        width = cover_w,
        height = cover_h,
        padding = 0,
        margin = 0,
        bordersize = 1,
        color = Blitbuffer.COLOR_GRAY_7,
        background = Blitbuffer.COLOR_GRAY_E,
        VerticalSpan:new{ width = inner_h },
    }
    page_back.overlap_offset = { stack, stack }
    local page_mid = FrameContainer:new{
        width = cover_w,
        height = cover_h,
        padding = 0,
        margin = 0,
        bordersize = 1,
        color = Blitbuffer.COLOR_GRAY_5,
        background = Blitbuffer.COLOR_WHITE,
        VerticalSpan:new{ width = inner_h },
    }
    page_mid.overlap_offset = { step, step }
    front.overlap_offset = { 0, 0 }

    return OverlapGroup:new{
        dimen = Geom:new{ w = cover_w + stack, h = cover_h + stack },
        allow_mirroring = false,
        page_back,
        page_mid,
        front,
    }
end

local StoreBookTile = InputContainer:extend{}

function StoreBookTile:init()
    local s = UIKit.scale
    local b = self.book
    local stack = s(4)
    local cw = math.min(self.width - s(8) - stack, math.floor(self.poster_h * 0.71))
    local cover = buildStyledCover(self.home, b, cw, self.poster_h, {
        show_rank = true,
        show_shelf = true,
        show_vip = true,
    })
    local sub = joinMeta({ b and b.author, b and b.category })
    if sub == "" then sub = nz(b and b.words) or nz(b and b.status) or "" end
    local body = VerticalGroup:new{
        align = "center",
        cover,
        VerticalSpan:new{ width = s(4) },
        TextWidget:new{
            text = nz(b and b.title) or "",
            face = Font:getFace("smallinfofont", 14),
            max_width = self.width - s(6),
        },
        TextWidget:new{
            text = sub,
            face = Font:getFace("x_smallinfofont", 11),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = self.width - s(6),
        },
    }
    self.dimen = Geom:new{ w = self.width, h = body:getSize().h + s(6) }
    self[1] = CenterContainer:new{ dimen = self.dimen, body }
    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
        Hold = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }
end

function StoreBookTile:onTap()
    if self.book and self.on_select then self.on_select(self.book) end
    return true
end

function StoreBookTile:onHold()
    if self.book and self.on_hold then self.on_hold(self.book) end
    return true
end

local StoreBookRow = InputContainer:extend{}

function StoreBookRow:init()
    local s = UIKit.scale
    local b = self.book
    local pad_x = s(12)
    local pad_y = s(8)
    local ch = self.row_height - pad_y * 2 - s(3)
    local cw = math.max(s(42), math.floor(ch * 0.71))
    local cover = buildStyledCover(self.home, b, cw, ch, {
        compact = true,
        show_rank = true,
        show_shelf = true,
        show_vip = true,
    })
    local gap = s(10)
    local text_w = math.max(s(80), self.width - pad_x * 2 - cover:getSize().w - gap)
    local meta = joinMeta({ b and b.author, b and b.category, b and b.status, b and b.words })
    local desc = nz(b and b.intro)
    if not desc then
        local latest = nz(b and b.latest_chapter)
        desc = latest and ("最新：" .. latest) or "点击查看简介与目录"
    end
    local info = VerticalGroup:new{
        align = "left",
        TextWidget:new{
            text = nz(b and b.title) or "",
            face = Font:getFace("smallinfofontbold", 16),
            max_width = text_w,
        },
        VerticalSpan:new{ width = s(3) },
        TextWidget:new{
            text = meta ~= "" and meta or "起点中文网",
            face = Font:getFace("x_smallinfofont", 12),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = text_w,
        },
        VerticalSpan:new{ width = s(4) },
        TextBoxWidget:new{
            text = desc,
            face = Font:getFace("x_smallinfofont", 13),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            width = text_w,
            line_height = 0.14,
            height = math.max(s(28), ch - s(44)),
            height_overflow_show_ellipsis = true,
        },
    }
    local row = HorizontalGroup:new{
        align = "center",
        cover,
        HorizontalSpan:new{ width = gap },
        TopContainer:new{
            dimen = Geom:new{ w = text_w, h = cover:getSize().h },
            info,
        },
    }
    self.dimen = Geom:new{ w = self.width, h = self.row_height }
    self[1] = VerticalGroup:new{
        align = "left",
        FrameContainer:new{
            width = self.width,
            height = self.row_height - 1,
            padding = 0,
            padding_left = pad_x,
            padding_right = pad_x,
            margin = 0,
            bordersize = 0,
            background = Blitbuffer.COLOR_WHITE,
            LeftContainer:new{
                dimen = Geom:new{ w = self.width - pad_x * 2, h = self.row_height - 1 },
                row,
            },
        },
        UIKit.hairline(self.width, Blitbuffer.COLOR_GRAY_B),
    }
    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
        Hold = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }
end

function StoreBookRow:onTap()
    if self.book and self.on_select then self.on_select(self.book) end
    return true
end

function StoreBookRow:onHold()
    if self.book and self.on_hold then self.on_hold(self.book) end
    return true
end

-- ---- Data operations

function StorePanel.pageTitle(home)
    if home.store_book then
        return nz(home.store_detail and home.store_detail.title) or nz(home.store_book.title) or "书籍详情"
    end
    local q = trim(home.store_query or "")
    if q ~= "" then
        return "搜索：" .. q
    end
    local ch = home.store_channel or Config:getStoreChannel()
    return CHANNEL_TITLES[ch] or (home.store_data and nz(home.store_data.title)) or "书城"
end

function StorePanel.ensureLoaded(home)
    if home.store_book or home.store_data then return end
    local ch = home.store_channel or Config:getStoreChannel()
    home.store_channel = ch
    home.store_remote_page = home.store_remote_page or 1
    home.store_local_page = home.store_local_page or 1
    local key = storeCacheKey(ch, home.store_remote_page, home.store_query)
    local cached = Cache.getStore(key)
    if cached and type(cached.books) == "table" and #cached.books > 0 then
        home.store_data = cached
        home.store_cache_key = key
        home.store_error = nil
        return
    end
    UIManager:nextTick(function()
        if home.alive and home.selected_tab == "store" and not home.store_data then
            StorePanel.fetchList(home, false)
        end
    end)
end

function StorePanel.fetchList(home, force)
    local ch = home.store_channel or Config:getStoreChannel()
    local rpage = math.max(1, tonumber(home.store_remote_page) or 1)
    local q = trim(home.store_query or "")
    local key = storeCacheKey(ch, rpage, q)
    if not force then
        local cached = Cache.getStore(key)
        if cached and type(cached.books) == "table" and #cached.books > 0 then
            home.store_data = cached
            home.store_cache_key = key
            home.store_error = nil
            home.store_local_page = 1
            home._cover_key = nil
            home:refresh()
            return
        end
    end
    local label
    if q ~= "" then
        label = string.format(_("正在搜索“%s”第 %d 页…"), q, rpage)
    else
        local title = CHANNEL_TITLES[ch] or "书城"
        label = force
            and string.format(_("正在强制刷新%s…"), title)
            or string.format(_("正在加载%s第 %d 页…"), title, rpage)
    end
    Api.async(function()
        return Api.store(ch, rpage, q, force)
    end, label, function(data, err)
        if not home.alive then return end
        if not data then
            home.store_error = tostring(err or "加载失败")
            UIManager:show(InfoMessage:new{ text = _("书城加载失败: ") .. home.store_error })
            home:refresh()
            return
        end
        data.updated_at = data.updated_at or os.time()
        Cache.saveStore(key, data)
        home.store_data = data
        home.store_cache_key = key
        home.store_error = nil
        home.store_local_page = 1
        home._cover_key = nil
        home:refresh()
    end)
end

function StorePanel.selectChannel(home, channel_id)
    home.store_channel = channel_id
    home.store_query = nil
    home.store_remote_page = 1
    home.store_local_page = 1
    home.store_book = nil
    home.store_detail = nil
    home.store_detail_page = 1
    Config:setStoreChannel(channel_id)
    StorePanel.fetchList(home, false)
end

function StorePanel.openSearchDialog(home)
    local dlg
    dlg = InputDialog:new{
        title = _("搜索起点书城"),
        input = home.store_query or "",
        input_hint = _("输入书名或作者关键词"),
        buttons = {
            {
                {
                    text = _("取消"),
                    id = "close",
                    callback = function() UIManager:close(dlg) end,
                },
                {
                    text = _("搜索"),
                    is_enter_default = true,
                    callback = function()
                        local kw = trim(dlg:getInputText() or "")
                        UIManager:close(dlg)
                        if kw == "" then return end
                        home.store_query = kw
                        home.store_remote_page = 1
                        home.store_local_page = 1
                        home.store_book = nil
                        home.store_detail = nil
                        home.store_detail_page = 1
                        StorePanel.fetchList(home, false)
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function StorePanel.openDetail(home, book, force)
    if not book or not book.book_id then return end
    local bid = tostring(book.book_id)
    home.store_book = book
    home.store_detail_page = 1
    home._cover_key = nil

    local cached = Cache.getBookDetail(bid)
    if cached and not force then
        home.store_detail = mergeBook(book, cached)
        home:refresh()
        return
    end

    home.store_detail = cached and mergeBook(book, cached) or mergeBook(book, nil)
    home:refresh()

    local label = force and _("正在强制刷新书籍详情…") or _("正在加载书籍详情…")
    Api.async(function()
        return Api.bookDetail(bid, force)
    end, label, function(detail, err)
        if not home.alive then return end
        if not home.store_book or tostring(home.store_book.book_id) ~= bid then return end
        if not detail then
            UIManager:show(InfoMessage:new{ text = _("详情加载失败: ") .. tostring(err), timeout = 3 })
            return
        end
        Cache.saveBookDetail(bid, detail)
        home.store_detail = mergeBook(home.store_book, detail)
        home:refresh()
    end)
end

local function propagateInShelf(home, book)
    local bid = tostring(book.book_id)
    book.in_shelf = true
    if home.store_book and tostring(home.store_book.book_id) == bid then
        home.store_book.in_shelf = true
    end
    if home.store_detail and tostring(home.store_detail.book_id) == bid then
        home.store_detail.in_shelf = true
        Cache.saveBookDetail(bid, home.store_detail)
    else
        local cached_d = Cache.getBookDetail(bid)
        if cached_d then
            cached_d.in_shelf = true
            Cache.saveBookDetail(bid, cached_d)
        end
    end
    if home.store_data and type(home.store_data.books) == "table" then
        local touched = false
        for _i, item in ipairs(home.store_data.books) do
            if tostring(item.book_id) == bid then
                item.in_shelf = true
                touched = true
            end
        end
        if touched and home.store_cache_key then
            Cache.saveStore(home.store_cache_key, home.store_data)
        end
    end
    if home.markBookInShelf then
        home:markBookInShelf(book)
    end
end

function StorePanel.addToShelf(home, book)
    if not book or not book.book_id then return end
    if isBookInShelf(home, book) then
        UIManager:show(InfoMessage:new{ text = _("本书已在书架中"), timeout = 2 })
        return
    end
    local bid = tostring(book.book_id)
    local snapshot = mergeBook(book, home.store_detail and tostring(home.store_detail.book_id) == bid and home.store_detail or nil)
    Api.async(function()
        return Api.addToShelf(bid)
    end, _("正在加入书架…"), function(res, err)
        if not home.alive then return end
        if not res then
            UIManager:show(InfoMessage:new{ text = _("加入书架失败: ") .. tostring(err) })
            return
        end
        propagateInShelf(home, snapshot)
        UIManager:show(InfoMessage:new{ text = nz(res.message) or _("已加入书架"), timeout = 2 })
        home:refresh()
    end)
end

local function firstChapterFromToc(toc)
    if type(toc) ~= "table" or type(toc.volumes) ~= "table" then return nil end
    for _i, v in ipairs(toc.volumes) do
        if type(v.chapters) == "table" and #v.chapters > 0 then
            return v.chapters[1].chapter_id
        end
    end
    return nil
end

function StorePanel.readBook(home, book, detail)
    if not book or not book.book_id then return end
    local bid = tostring(book.book_id)
    local title = nz(detail and detail.title) or nz(book.title) or ""
    local prog = Config:getProgress(bid)
    local cid = prog and prog.chapter_id
    if not cid then
        cid = nz(detail and detail.first_chapter_id)
    end
    if not cid then
        local cached_toc = Cache.getToc(bid)
        cid = firstChapterFromToc(cached_toc)
    end
    if cid then
        home:closeSelf()
        require("qidian.reader"):open(bid, cid, title, false)
        return
    end
    Api.async(function()
        return Api.toc(bid, false)
    end, _("正在获取首章…"), function(toc, err)
        if not home.alive then return end
        if not toc then
            UIManager:show(InfoMessage:new{ text = _("目录加载失败: ") .. tostring(err) })
            return
        end
        toc.updated_at = os.time()
        Cache.saveToc(bid, toc)
        local first_cid = firstChapterFromToc(toc)
        if not first_cid then
            UIManager:show(InfoMessage:new{ text = _("未找到可阅读的章节"), timeout = 2 })
            return
        end
        home:closeSelf()
        require("qidian.reader"):open(bid, first_cid, nz(toc.title) or title, false)
    end)
end

function StorePanel.openBookMenu(home, book)
    if not book or not book.book_id then return end
    local in_shelf = isBookInShelf(home, book)
    local dlg
    local function act(fn)
        return function()
            UIManager:close(dlg)
            fn()
        end
    end
    dlg = ButtonDialog:new{
        title = nz(book.title) or _("书籍操作"),
        buttons = {
            { { text = _("查看详情"), callback = act(function() StorePanel.openDetail(home, book, false) end) } },
            { {
                text = in_shelf and _("✓ 已在书架") or _("加入书架"),
                enabled = not in_shelf,
                callback = act(function() StorePanel.addToShelf(home, book) end),
            } },
            { {
                text = _("查看目录"),
                callback = act(function()
                    home.toc_from_store = true
                    home:openBookToc(book, false)
                end),
            } },
            { {
                text = Config:getProgress(book.book_id) and _("继续阅读") or _("立即阅读"),
                callback = act(function() StorePanel.readBook(home, book, Cache.getBookDetail(book.book_id)) end),
            } },
        },
    }
    UIManager:show(dlg)
end

function StorePanel.drawerActions(home)
    if home.store_book then
        local cur = mergeBook(home.store_book, home.store_detail)
        local in_shelf = isBookInShelf(home, cur)
        local acts = {
            { label = "强制刷新详情", icon = "cre.render.reload", callback = function()
                StorePanel.openDetail(home, home.store_book, true)
            end },
        }
        if not in_shelf then
            acts[#acts + 1] = { label = "加入书架", icon = "book.opened", callback = function()
                StorePanel.addToShelf(home, cur)
            end }
        end
        acts[#acts + 1] = { label = "批量缓存章节…", icon = "appbar.filebrowser", callback = function()
            CachePanel.openBatchDialog(home, cur, Cache.getToc(cur.book_id), nil)
        end }
        return acts
    end
    local is_grid = Config:getStoreMode() == "grid"
    return {
        { label = "搜索书城…", icon = "appbar.search", callback = function() StorePanel.openSearchDialog(home) end },
        { label = "强制刷新当前榜页", icon = "cre.render.reload", callback = function() StorePanel.fetchList(home, true) end },
        { label = is_grid and "切换为图文书单" or "切换为封面网格", icon = "appbar.pageview", callback = function()
            Config:setStoreMode(is_grid and "list" or "grid")
            home.store_local_page = 1
            home:refresh()
        end },
        { label = "浏览首页推荐", icon = "book.opened", callback = function() StorePanel.selectChannel(home, "home") end },
        { label = "清理书城缓存", icon = "appbar.filebrowser", callback = function()
            Cache.clearStore()
            home.store_data = nil
            home.store_cache_key = nil
            UIManager:show(InfoMessage:new{ text = _("已清理书城列表与详情缓存"), timeout = 2 })
            home:refresh()
        end },
    }
end

-- ---- Builders

local function buildChannelBar(home, sw)
    local s = UIKit.scale
    local pad_x = s(10)
    local gap = s(5)
    local count = #CHANNELS + 1
    local btn_w = math.floor((sw - pad_x * 2 - gap * (count - 1)) / count)
    local active_q = trim(home.store_query or "") ~= ""
    local active_ch = home.store_channel or Config:getStoreChannel()

    local row = HorizontalGroup:new{ align = "center" }
    for i, ch in ipairs(CHANNELS) do
        if i > 1 then row[#row + 1] = HorizontalSpan:new{ width = gap } end
        row[#row + 1] = UIKit.flatButton{
            text = ch.label,
            width = btn_w,
            compact = true,
            border = 1,
            filled = (not active_q) and (active_ch == ch.id),
            show_parent = home,
            callback = function() StorePanel.selectChannel(home, ch.id) end,
        }
    end
    row[#row + 1] = HorizontalSpan:new{ width = gap }
    row[#row + 1] = UIKit.flatButton{
        text = "搜索",
        width = btn_w,
        compact = true,
        border = 1,
        filled = active_q,
        show_parent = home,
        callback = function() StorePanel.openSearchDialog(home) end,
    }
    return VerticalGroup:new{
        align = "left",
        FrameContainer:new{
            width = sw,
            padding = s(6),
            padding_left = pad_x,
            padding_right = pad_x,
            margin = 0,
            bordersize = 0,
            background = Blitbuffer.COLOR_WHITE,
            row,
        },
        UIKit.hairline(sw, Blitbuffer.COLOR_GRAY_B),
    }
end

local function buildStatusBar(home, sw)
    local s = UIKit.scale
    local pad_x = s(12)
    local data = home.store_data
    local q = trim(home.store_query or "")
    local rpage = math.max(1, tonumber(data and data.page or home.store_remote_page) or 1)
    local total_rpages = math.max(rpage, tonumber(data and data.total_pages) or rpage)
    local has_more = data and (data.has_more == true or total_rpages > rpage) or false
    local ch = home.store_channel or Config:getStoreChannel()
    local is_home = (q == "" and ch == "home")
    local count = (data and type(data.books) == "table") and #data.books or 0

    local right_btns = HorizontalGroup:new{ align = "center" }
    if q ~= "" then
        right_btns[#right_btns + 1] = UIKit.flatButton{
            text = "清除",
            compact = true,
            border = 1,
            show_parent = home,
            callback = function()
                home.store_query = nil
                home.store_remote_page = 1
                home.store_local_page = 1
                StorePanel.fetchList(home, false)
            end,
        }
        right_btns[#right_btns + 1] = HorizontalSpan:new{ width = s(4) }
    end
    if not is_home then
        right_btns[#right_btns + 1] = UIKit.flatButton{
            text = "上榜页",
            compact = true,
            border = 1,
            enabled = rpage > 1,
            show_parent = home,
            callback = function()
                home.store_remote_page = math.max(1, rpage - 1)
                home.store_local_page = 1
                StorePanel.fetchList(home, false)
            end,
        }
        right_btns[#right_btns + 1] = HorizontalSpan:new{ width = s(4) }
        right_btns[#right_btns + 1] = UIKit.flatButton{
            text = "下榜页",
            compact = true,
            border = 1,
            enabled = has_more and rpage < 20,
            show_parent = home,
            callback = function()
                home.store_remote_page = math.min(20, rpage + 1)
                home.store_local_page = 1
                StorePanel.fetchList(home, false)
            end,
        }
    end
    local rw = right_btns:getSize().w
    local lw = math.max(s(80), sw - pad_x * 2 - rw - s(8))

    local label_text
    if not data then
        label_text = home.store_error and ("加载失败：" .. home.store_error) or "点击刷新或等待加载书城…"
    else
        local head = is_home and "首页推荐" or string.format("第%d/%d榜页", rpage, total_rpages)
        local tstr = formatTime(data.updated_at)
        label_text = joinMeta({ head, string.format("共%d本", count), tstr })
    end

    local line = HorizontalGroup:new{
        align = "center",
        LeftContainer:new{
            dimen = Geom:new{ w = lw, h = math.max(s(24), right_btns:getSize().h) },
            TextWidget:new{
                text = label_text,
                face = Font:getFace("x_smallinfofont", 12),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                max_width = lw,
            },
        },
        HorizontalSpan:new{ width = s(8) },
        RightContainer:new{
            dimen = Geom:new{ w = rw, h = math.max(s(24), right_btns:getSize().h) },
            right_btns,
        },
    }
    return VerticalGroup:new{
        align = "left",
        FrameContainer:new{
            width = sw,
            padding = s(4),
            padding_left = pad_x,
            padding_right = pad_x,
            margin = 0,
            bordersize = 0,
            background = Blitbuffer.COLOR_WHITE,
            line,
        },
        UIKit.hairline(sw, Blitbuffer.COLOR_GRAY_E),
    }
end

local function buildEmptyState(home, sw, h, msg, btn_text, btn_cb)
    local s = UIKit.scale
    return CenterContainer:new{
        dimen = Geom:new{ w = sw, h = math.max(s(60), h) },
        VerticalGroup:new{
            align = "center",
            TextBoxWidget:new{
                text = msg,
                face = Font:getFace("smallinfofont", 16),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                width = sw - s(48),
                alignment = "center",
            },
            VerticalSpan:new{ width = s(12) },
            UIKit.flatButton{
                text = btn_text or "重新加载",
                border = 1,
                show_parent = home,
                callback = btn_cb or function() StorePanel.fetchList(home, true) end,
            },
        },
    }
end

local function buildListBody(home, sw, bh)
    local s = UIKit.scale
    local ch_bar = buildChannelBar(home, sw)
    local st_bar = buildStatusBar(home, sw)
    local used_h = ch_bar:getSize().h + st_bar:getSize().h
    local list_h = math.max(s(80), bh - used_h)

    local data = home.store_data
    local books = data and data.books or nil
    local content
    if not books then
        content = buildEmptyState(
            home, sw, list_h,
            home.store_error and ("无法获取书城数据：" .. home.store_error) or "正在准备书城数据，请确保浏览器中的起点标签页已连接。",
            "立即加载",
            function() StorePanel.fetchList(home, true) end
        )
        home.pagination = { page = 1, total = 1, go = function() end }
    elseif #books == 0 then
        content = buildEmptyState(
            home, sw, list_h,
            trim(home.store_query or "") ~= "" and "未找到匹配的书籍，换个关键词试试。" or "当前榜页暂未解析到书籍。",
            "强制刷新",
            function() StorePanel.fetchList(home, true) end
        )
        home.pagination = { page = 1, total = 1, go = function() end }
    else
        local mode = Config:getStoreMode()
        local per_page, cols, rows, poster_h, row_h
        if mode == "list" then
            row_h = s(112)
            per_page = math.max(1, math.floor(list_h / row_h))
        else
            cols = Config:getShelfCols()
            local cfg_rows = Config:getShelfRows()
            rows = cfg_rows > 0 and cfg_rows or (cols == 4 and 4 or 3)
            local pad_v = s(8)
            local cell_h = math.floor((list_h - pad_v) / rows)
            local label_h = s(46)
            poster_h = math.max(s(66), cell_h - label_h)
            per_page = math.max(1, cols * rows)
        end

        local total_pages = math.max(1, math.ceil(#books / per_page))
        local page = math.max(1, math.min(total_pages, tonumber(home.store_local_page) or 1))
        home.store_local_page = page
        home.pagination = {
            page = page,
            total = total_pages,
            go = function(p)
                home.store_local_page = math.max(1, math.min(total_pages, p))
                home:refresh()
            end,
        }

        local first_idx = (page - 1) * per_page + 1
        local last_idx = math.min(#books, first_idx + per_page - 1)
        local slice = {}
        for i = first_idx, last_idx do slice[#slice + 1] = books[i] end
        if home.loadCovers then home:loadCovers(slice) end

        local container = VerticalGroup:new{ align = "left" }
        if mode == "list" then
            for _i, b in ipairs(slice) do
                container[#container + 1] = StoreBookRow:new{
                    home = home,
                    book = b,
                    width = sw,
                    row_height = row_h,
                    on_select = function(item) StorePanel.openDetail(home, item, false) end,
                    on_hold = function(item) StorePanel.openBookMenu(home, item) end,
                }
            end
        else
            local pad_x = s(8)
            local tile_w = math.floor((sw - pad_x * 2) / cols)
            container[#container + 1] = VerticalSpan:new{ width = s(4) }
            for r = 1, rows do
                local start_i = (r - 1) * cols + 1
                if start_i > #slice then break end
                local line = HorizontalGroup:new{ align = "top", HorizontalSpan:new{ width = pad_x } }
                for c = 1, cols do
                    local item = slice[start_i + c - 1]
                    if item then
                        line[#line + 1] = StoreBookTile:new{
                            home = home,
                            book = item,
                            width = tile_w,
                            poster_h = poster_h,
                            on_select = function(bk) StorePanel.openDetail(home, bk, false) end,
                            on_hold = function(bk) StorePanel.openBookMenu(home, bk) end,
                        }
                    else
                        line[#line + 1] = HorizontalSpan:new{ width = tile_w }
                    end
                end
                container[#container + 1] = line
            end
        end
        content = TopContainer:new{ dimen = Geom:new{ w = sw, h = list_h }, container }
    end

    return TopContainer:new{
        dimen = Geom:new{ w = sw, h = bh },
        VerticalGroup:new{ align = "left", ch_bar, st_bar, content },
    }
end

local function buildTagRows(tags, max_w)
    if type(tags) ~= "table" or #tags == 0 then return nil end
    local s = UIKit.scale
    local gap = s(6)
    local vgap = s(5)
    local group = VerticalGroup:new{ align = "left" }
    local row = HorizontalGroup:new{ align = "center" }
    local row_w = 0
    local row_count = 1
    for _i, raw in ipairs(tags) do
        local t = nz(raw)
        if t then
            local pill = FrameContainer:new{
                bordersize = 1,
                color = Blitbuffer.COLOR_GRAY_7,
                padding = s(6),
                padding_top = s(2),
                padding_bottom = s(2),
                background = Blitbuffer.COLOR_WHITE,
                TextWidget:new{
                    text = t,
                    face = Font:getFace("x_smallinfofont", 12),
                    max_width = max_w - s(14),
                },
            }
            local pw = pill:getSize().w
            local add_w = (row_w == 0) and pw or (gap + pw)
            if row_w > 0 and row_w + add_w > max_w then
                group[#group + 1] = row
                row_count = row_count + 1
                if row_count > 2 then
                    return group
                end
                group[#group + 1] = VerticalSpan:new{ width = vgap }
                row = HorizontalGroup:new{ align = "center", pill }
                row_w = pw
            else
                if row_w > 0 then row[#row + 1] = HorizontalSpan:new{ width = gap } end
                row[#row + 1] = pill
                row_w = row_w + add_w
            end
        end
    end
    if row_w > 0 then group[#group + 1] = row end
    return #group > 0 and group or nil
end

local function buildDetailBody(home, sw, bh)
    local s = UIKit.scale
    local book = mergeBook(home.store_book, home.store_detail)
    if home.loadCovers then home:loadCovers({ book }) end

    local pad_x = s(16)
    local pad_y = s(14)
    local content_w = sw - pad_x * 2
    local cov_w = math.min(s(128), math.floor(content_w * 0.30))
    local cov_h = math.floor(cov_w / 0.71)
    local cover = buildStyledCover(home, book, cov_w, cov_h, {
        large = true,
        show_rank = true,
        show_shelf = false,
        show_vip = false,
    })

    local info_gap = s(14)
    local info_w = math.max(s(120), content_w - cover:getSize().w - info_gap)
    local in_shelf = isBookInShelf(home, book)

    local badges = HorizontalGroup:new{ align = "center" }
    local function pushBadge(txt, filled)
        if #badges > 0 then badges[#badges + 1] = HorizontalSpan:new{ width = s(5) } end
        badges[#badges + 1] = mkBadge(txt, info_w, { filled = filled, font_size = 11 })
    end
    local rank = tonumber(book.rank)
    if rank and rank >= 1 then pushBadge(string.format("#%d", math.floor(rank)), rank <= 3) end
    local status = nz(book.status)
    if status then pushBadge(status, false) end
    if book.is_vip then pushBadge("VIP", false) end
    if in_shelf then pushBadge("已在书架", true) end

    local info_col = VerticalGroup:new{
        align = "left",
        TextBoxWidget:new{
            text = nz(book.title) or "未知作品",
            face = Font:getFace("smallinfofontbold", 20),
            width = info_w,
            line_height = 0.14,
            height = s(56),
            height_overflow_show_ellipsis = true,
        },
        VerticalSpan:new{ width = s(5) },
        TextWidget:new{
            text = "作者：" .. (nz(book.author) or "未知"),
            face = Font:getFace("smallinfofont", 14),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = info_w,
        },
    }
    local cat_line = joinMeta({ book.category, book.sub_category, book.words })
    if cat_line ~= "" then
        info_col[#info_col + 1] = VerticalSpan:new{ width = s(3) }
        info_col[#info_col + 1] = TextWidget:new{
            text = cat_line,
            face = Font:getFace("x_smallinfofont", 13),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = info_w,
        }
    end
    if #badges > 0 then
        info_col[#info_col + 1] = VerticalSpan:new{ width = s(7) }
        info_col[#info_col + 1] = badges
    end
    local latest = nz(book.latest_chapter)
    if latest then
        info_col[#info_col + 1] = VerticalSpan:new{ width = s(7) }
        info_col[#info_col + 1] = TextWidget:new{
            text = "最新：" .. latest,
            face = Font:getFace("x_smallinfofont", 12),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = info_w,
        }
    end
    local ch_count = tonumber(book.chapter_count)
    local vol_count = tonumber(book.volume_count)
    local upd = nz(book.latest_update)
    local sub_info = joinMeta({
        (ch_count and ch_count > 0) and string.format("%d 卷 · %d 章", math.max(1, vol_count or 1), ch_count) or nil,
        upd and ("更新：" .. upd) or nil,
    })
    if sub_info ~= "" then
        info_col[#info_col + 1] = VerticalSpan:new{ width = s(2) }
        info_col[#info_col + 1] = TextWidget:new{
            text = sub_info,
            face = Font:getFace("x_smallinfofont", 11),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = info_w,
        }
    end

    local hero = HorizontalGroup:new{
        align = "top",
        cover,
        HorizontalSpan:new{ width = info_gap },
        info_col,
    }

    local btn_gap = s(10)
    local half_w = math.floor((content_w - btn_gap) / 2)
    local has_prog = Config:getProgress(book.book_id) ~= nil
    local primary_row = HorizontalGroup:new{
        align = "center",
        UIKit.flatButton{
            text = in_shelf and "✓ 已在书架" or "加入书架",
            width = half_w,
            border = 1,
            filled = not in_shelf,
            enabled = not in_shelf,
            show_parent = home,
            callback = function() StorePanel.addToShelf(home, book) end,
        },
        HorizontalSpan:new{ width = btn_gap },
        UIKit.flatButton{
            text = has_prog and "继续阅读" or "立即阅读",
            width = half_w,
            border = 1,
            filled = in_shelf,
            show_parent = home,
            callback = function() StorePanel.readBook(home, book, book) end,
        },
    }
    local secondary_row = HorizontalGroup:new{
        align = "center",
        UIKit.flatButton{
            text = "查看目录",
            width = half_w,
            compact = true,
            border = 1,
            show_parent = home,
            callback = function()
                home.toc_from_store = true
                home:openBookToc(book, false)
            end,
        },
        HorizontalSpan:new{ width = btn_gap },
        UIKit.flatButton{
            text = "批量缓存",
            width = half_w,
            compact = true,
            border = 1,
            show_parent = home,
            callback = function()
                CachePanel.openBatchDialog(home, book, Cache.getToc(book.book_id), nil)
            end,
        },
    }

    local top_col = VerticalGroup:new{
        align = "left",
        VerticalSpan:new{ width = pad_y },
        hero,
        VerticalSpan:new{ width = s(14) },
        primary_row,
        VerticalSpan:new{ width = s(8) },
        secondary_row,
    }
    local tag_rows = buildTagRows(book.tags, content_w)
    if tag_rows then
        top_col[#top_col + 1] = VerticalSpan:new{ width = s(12) }
        top_col[#top_col + 1] = tag_rows
    end
    top_col[#top_col + 1] = VerticalSpan:new{ width = s(12) }
    top_col[#top_col + 1] = UIKit.hairline(content_w, Blitbuffer.COLOR_GRAY_9)
    top_col[#top_col + 1] = VerticalSpan:new{ width = s(10) }

    local intro_font_px = 16
    local intro_face = Font:getFace("cfont", intro_font_px)
    local section_hdr = TextWidget:new{
        text = "作品简介",
        face = Font:getFace("smallinfofontbold", 15),
        max_width = content_w,
    }
    top_col[#top_col + 1] = section_hdr
    top_col[#top_col + 1] = VerticalSpan:new{ width = s(8) }

    local remain_h = math.max(s(64), bh - top_col:getSize().h - pad_y)
    local line_px = math.max(s(22), math.floor(s(intro_font_px) * 1.48))
    local max_lines = math.max(3, math.floor(remain_h / line_px))
    local chars_per_line = math.max(12, math.floor(content_w / math.max(s(14), s(intro_font_px) * 1.06)))
    local pages = paginateSynopsis(nz(book.intro), chars_per_line, max_lines)
    local cur_page = math.max(1, math.min(#pages, tonumber(home.store_detail_page) or 1))
    home.store_detail_page = cur_page
    home.pagination = {
        page = cur_page,
        total = #pages,
        go = function(p)
            home.store_detail_page = math.max(1, math.min(#pages, p))
            home:refresh()
        end,
    }

    top_col[#top_col + 1] = TextBoxWidget:new{
        text = pages[cur_page],
        face = intro_face,
        width = content_w,
        line_height = 0.22,
        height = remain_h,
        height_overflow_show_ellipsis = true,
    }
    -- top_col was measured before the synopsis block was appended. Reset the
    -- cached offsets so every child receives a layout entry before painting.
    top_col:resetLayout()

    return TopContainer:new{
        dimen = Geom:new{ w = sw, h = bh },
        FrameContainer:new{
            width = sw,
            padding = 0,
            padding_left = pad_x,
            padding_right = pad_x,
            margin = 0,
            bordersize = 0,
            background = Blitbuffer.COLOR_WHITE,
            top_col,
        },
    }
end

function StorePanel.build(home, sw, bh)
    if home.store_book then
        return buildDetailBody(home, sw, bh)
    end
    StorePanel.ensureLoaded(home)
    return buildListBody(home, sw, bh)
end

return StorePanel
