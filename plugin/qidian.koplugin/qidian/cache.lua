-- Local disk cache for shelf, TOC, chapters (HTML + meta), and comments.
local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")
local Async = require("qidian.async")
local Epub = require("qidian.epub")

local Cache = {}
local removeDir

local function ensureDir(path)
    if lfs.attributes(path, "mode") == "directory" then return path end
    local cur = path:sub(1, 1) == "/" and "" or nil
    for part in path:gmatch("[^/]+") do
        cur = (cur == nil) and part or (cur .. "/" .. part)
        if part ~= "." and lfs.attributes(cur, "mode") ~= "directory" then
            lfs.mkdir(cur)
        end
    end
    return path
end

function Cache.root()
    local base = DataStorage.getFullDataDir and DataStorage:getFullDataDir() or DataStorage:getDataDir()
    return ensureDir(base .. "/cache/qidian")
end

local function writeLua(path, tbl)
    local f, err = io.open(path, "w")
    if not f then return false, err end
    f:write("return ", Async.serialize(tbl))
    f:close()
    return true
end

local function readLua(path)
    if lfs.attributes(path, "mode") ~= "file" then return nil end
    local fn = loadfile(path)
    if not fn then return nil end
    local ok, data = pcall(fn)
    if ok and type(data) == "table" then return data end
    return nil
end

-- ---- shelf
function Cache.getShelf()
    return readLua(Cache.root() .. "/shelf.lua")
end

function Cache.saveShelf(books)
    return writeLua(Cache.root() .. "/shelf.lua", {
        updated_at = os.time(),
        books = books or {},
    })
end

-- ---- store & book details
local function sanitizeKey(key)
    return (tostring(key or "default"):gsub("[^%w%-_%.]", "_"))
end

local function storePath(key)
    return ensureDir(Cache.root() .. "/store") .. "/" .. sanitizeKey(key) .. ".lua"
end

function Cache.getStore(key)
    return readLua(storePath(key))
end

function Cache.saveStore(key, data)
    if type(data) ~= "table" then return false end
    local copy = {}
    for k, v in pairs(data) do copy[k] = v end
    copy.updated_at = os.time()
    return writeLua(storePath(key), copy)
end

local function detailPath(book_id)
    return ensureDir(Cache.root() .. "/details") .. "/" .. tostring(book_id) .. ".lua"
end

function Cache.getBookDetail(book_id)
    return readLua(detailPath(book_id))
end

function Cache.saveBookDetail(book_id, detail)
    if type(detail) ~= "table" then return false end
    local copy = {}
    for k, v in pairs(detail) do copy[k] = v end
    copy.updated_at = os.time()
    return writeLua(detailPath(book_id), copy)
end

function Cache.clearStore()
    removeDir(Cache.root() .. "/store")
    removeDir(Cache.root() .. "/details")
end

-- ---- toc
local function tocPath(book_id)
    return ensureDir(Cache.root() .. "/toc") .. "/" .. tostring(book_id) .. ".lua"
end

function Cache.getToc(book_id)
    return readLua(tocPath(book_id))
end

function Cache.saveToc(book_id, toc)
    return writeLua(tocPath(book_id), {
        updated_at = os.time(),
        book_id = tostring(book_id),
        title = toc.title,
        volumes = toc.volumes or {},
    })
end

-- ---- chapters
local function bookChapterDir(book_id)
    return ensureDir(Cache.root() .. "/chapters/" .. tostring(book_id))
end

function Cache.chapterHtmlPath(book_id, cid)
    return bookChapterDir(book_id) .. "/" .. tostring(cid) .. ".html"
end

function Cache.chapterXhtmlPath(book_id, cid)
    return bookChapterDir(book_id) .. "/" .. tostring(cid) .. ".xhtml"
end

function Cache.chapterEpubPath(book_id, cid)
    return bookChapterDir(book_id) .. "/" .. tostring(cid) .. ".epub"
end

function Cache.fontPath(filename)
    return ensureDir(Cache.root() .. "/fonts") .. "/" .. tostring(filename)
end

function Cache.hasFont(filename)
    local a = lfs.attributes(Cache.fontPath(filename))
    return a ~= nil and a.mode == "file" and (a.size or 0) > 256
end

local function chapterMetaPath(book_id, cid)
    return bookChapterDir(book_id) .. "/" .. tostring(cid) .. ".meta.lua"
end

local function chapterMetaCompatible(meta)
    if not meta then return false end
    local was_encrypted = (meta.encrypted == true) or (meta.decoded_from_encrypted == true)
    if not was_encrypted then return true end
    local Config = require("qidian.config")
    local want = Config:getDecodeMode()
    local fm = meta.font_mode
    if want == "ocr" then
        return fm == "ocr-v1"
    elseif want == "composite" then
        return fm == "composite-v4" or fm == "legacy-range"
    end
    -- auto mode: accept OCR v1, composite-v4, or legacy-range
    return fm == "ocr-v1" or fm == "composite-v4" or fm == "legacy-range"
end

function Cache.chapterSet(book_id)
    local set = {}
    local dir = Cache.root() .. "/chapters/" .. tostring(book_id)
    if lfs.attributes(dir, "mode") ~= "directory" then return set end
    for fname in lfs.dir(dir) do
        local cid = fname:match("^(.+)%.html$") or fname:match("^(.+)%.epub$")
        if cid and not set[cid] then
            local meta = readLua(chapterMetaPath(book_id, cid))
            if chapterMetaCompatible(meta) then set[cid] = true end
        end
    end
    return set
end

function Cache.getChapter(book_id, cid)
    local meta = readLua(chapterMetaPath(book_id, cid))
    if not chapterMetaCompatible(meta) then return nil end
    if meta.is_epub then
        local ep = Cache.chapterEpubPath(book_id, cid)
        if lfs.attributes(ep, "mode") == "file" then return ep, meta end
    end
    local hp = Cache.chapterHtmlPath(book_id, cid)
    if lfs.attributes(hp, "mode") == "file" then return hp, meta end
    local ep = Cache.chapterEpubPath(book_id, cid)
    if lfs.attributes(ep, "mode") == "file" then return ep, meta end
    return nil
end

function Cache.repackChapterEpub(book_id, cid, xhtml, meta)
    local ep = Cache.chapterEpubPath(book_id, cid)
    local font_items = {}
    for _i, f in ipairs(meta and meta.fonts or {}) do
        if type(f) == "table" and f.file then
            font_items[#font_items + 1] = {
                file = f.file,
                path = Cache.fontPath(f.file),
                format = f.format,
            }
        end
    end
    local ok, err = Epub.write(ep, meta and meta.title or "", xhtml, font_items)
    if not ok then return nil, "写入章节 EPUB 失败: " .. tostring(err) end
    return ep
end

function Cache.saveChapter(book_id, cid, html, meta)
    local has_fonts = type(meta.fonts) == "table" and #meta.fonts > 0
    local out_path
    if has_fonts then
        local xp = Cache.chapterXhtmlPath(book_id, cid)
        local f, err = io.open(xp, "w")
        if not f then return nil, "写入缓存失败: " .. tostring(err) end
        f:write(html)
        f:close()
        local ep, eerr = Cache.repackChapterEpub(book_id, cid, html, meta)
        if not ep then return nil, eerr end
        meta.is_epub = true
        os.remove(Cache.chapterHtmlPath(book_id, cid))
        out_path = ep
    else
        local hp = Cache.chapterHtmlPath(book_id, cid)
        local f, err = io.open(hp, "w")
        if not f then return nil, "写入缓存失败: " .. tostring(err) end
        f:write(html)
        f:close()
        meta.is_epub = nil
        os.remove(Cache.chapterEpubPath(book_id, cid))
        os.remove(Cache.chapterXhtmlPath(book_id, cid))
        out_path = hp
    end
    meta.updated_at = os.time()
    local ok, merr = writeLua(chapterMetaPath(book_id, cid), meta)
    if not ok then return nil, "写入元数据失败: " .. tostring(merr) end
    return out_path, meta
end

-- ---- covers
function Cache.coverPath(book_id)
    return ensureDir(Cache.root() .. "/covers") .. "/" .. tostring(book_id) .. ".jpg"
end

function Cache.hasCover(book_id)
    local a = lfs.attributes(Cache.coverPath(book_id))
    return a ~= nil and a.mode == "file" and (a.size or 0) > 200
end

-- ---- comments (1 compact file per chapter: comments/<book_id>/<chapter_id>.lua)
-- Stores only { [seg] = { t = total, c = { {user, content, likes}, ... } } }
-- Eliminates FAT32 4KB-per-file cluster bloat and unused metadata fields (~12x smaller).
local function chapterCommentPath(book_id, cid)
    return ensureDir(Cache.root() .. "/comments/" .. tostring(book_id)) .. "/" .. tostring(cid) .. ".lua"
end

local function packComments(data)
    local arr = {}
    for _i, c in ipairs(data.comments or {}) do
        local u = type(c.user) == "string" and c.user or (type(c[1]) == "string" and c[1] or "")
        local txt = type(c.content) == "string" and c.content or (type(c[2]) == "string" and c[2] or "")
        local likes = tonumber(c.likes or c[3]) or 0
        local id = c.root_id or c.id or c[4]
        local rc = tonumber(c.reply_count or c[5]) or 0
        local rto = c.reply_to or c[6]
        local row = { u, txt, likes }
        if id and tostring(id) ~= "" then row[4] = tostring(id) end
        if rc > 0 then row[5] = rc end
        if type(rto) == "string" and rto ~= "" then row[6] = rto end
        arr[#arr + 1] = row
    end
    local rec = { t = tonumber(data.total) or #arr, c = arr }
    if data.has_more ~= nil then rec.m = data.has_more == true end
    if tonumber(data.page) and tonumber(data.page) > 1 then rec.p = tonumber(data.page) end
    return rec
end

local function unpackComments(seg, rec)
    if not rec then return nil end
    local out = {}
    for _i, row in ipairs(rec.c or {}) do
        out[#out + 1] = {
            user = row[1],
            content = row[2],
            likes = row[3],
            id = row[4],
            root_id = row[4],
            reply_count = tonumber(row[5]) or 0,
            reply_to = row[6],
        }
    end
    local total = rec.t or #out
    local has_more = (rec.m == true) or (rec.m == nil and total > #out)
    return {
        segment = tonumber(seg),
        page = tonumber(rec.p) or 1,
        total = total,
        has_more = has_more,
        comments = out,
    }
end

function Cache.getComments(book_id, cid, seg, _page)
    local s = tonumber(seg) or -1
    local bag = readLua(chapterCommentPath(book_id, cid))
    if bag and bag[s] then
        return unpackComments(s, bag[s])
    end
    return nil
end

function Cache.saveComments(book_id, cid, seg, _page, data)
    local s = tonumber(seg) or -1
    local p = chapterCommentPath(book_id, cid)
    local bag = readLua(p) or {}
    bag[s] = packComments(data)
    return writeLua(p, bag)
end

function Cache.getReplies(book_id, cid, root_id)
    local rid = tostring(root_id or "")
    if rid == "" then return nil end
    local bag = readLua(chapterCommentPath(book_id, cid))
    if bag and type(bag._r) == "table" and bag._r[rid] then
        local data = unpackComments(-1, bag._r[rid])
        if data then data.root_id = rid end
        return data
    end
    return nil
end

function Cache.saveReplies(book_id, cid, root_id, data)
    local rid = tostring(root_id or "")
    if rid == "" then return false end
    local p = chapterCommentPath(book_id, cid)
    local bag = readLua(p) or {}
    if type(bag._r) ~= "table" then bag._r = {} end
    bag._r[rid] = packComments(data)
    return writeLua(p, bag)
end

-- Bulk-save multiple segments for one chapter in a single disk write.
function Cache.saveChapterComments(book_id, cid, seg_map)
    local p = chapterCommentPath(book_id, cid)
    local bag = readLua(p) or {}
    local n = 0
    for seg_k, cdata in pairs(seg_map or {}) do
        local s = tonumber(seg_k)
        if s and cdata then
            bag[s] = packComments(cdata)
            n = n + 1
        end
    end
    if n > 0 then writeLua(p, bag) end
    return n
end

function Cache.chapterCommentCount(book_id, cid)
    local bag = readLua(chapterCommentPath(book_id, cid))
    if not bag then return 0 end
    local n = 0
    for _ in pairs(bag) do n = n + 1 end
    return n
end

-- ---- formatting helpers
function Cache.formatTime(ts)
    if not ts then return "未知" end
    local now = os.time()
    if os.date("%Y%m%d", ts) == os.date("%Y%m%d", now) then
        return os.date("%H:%M", ts)
    end
    return os.date("%m-%d %H:%M", ts)
end

function Cache.formatBytes(n)
    n = tonumber(n) or 0
    if n < 1024 then return string.format("%d B", n) end
    if n < 1024 * 1024 then return string.format("%.1f KB", n / 1024) end
    return string.format("%.2f MB", n / (1024 * 1024))
end

-- ---- stats & cleanup
removeDir = function(dir)
    if lfs.attributes(dir, "mode") ~= "directory" then return end
    for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." then
            local p = dir .. "/" .. name
            if lfs.attributes(p, "mode") == "directory" then
                removeDir(p)
            else
                os.remove(p)
            end
        end
    end
    lfs.rmdir(dir)
end

function Cache.stats()
    local root = Cache.root()
    local st = {
        has_shelf = false,
        shelf_ts = nil,
        toc_count = 0,
        chapter_count = 0,
        comment_count = 0,
        total_bytes = 0,
        books = {},
    }
    local shelf_titles = {}
    local shelf_path = root .. "/shelf.lua"
    local sa = lfs.attributes(shelf_path)
    if sa and sa.mode == "file" then
        st.has_shelf = true
        st.total_bytes = st.total_bytes + (sa.size or 0)
        local sh = readLua(shelf_path)
        if sh then
            st.shelf_ts = sh.updated_at
            for _i, b in ipairs(sh.books or {}) do
                shelf_titles[tostring(b.book_id)] = b.title
            end
        end
    end

    local books_map = {}
    local function ensureBook(bid)
        if not books_map[bid] then
            books_map[bid] = {
                book_id = bid,
                title = shelf_titles[bid] or ("书号 " .. bid),
                chapters = 0,
                comments = 0,
                bytes = 0,
                has_toc = false,
            }
        end
        return books_map[bid]
    end

    local toc_dir = root .. "/toc"
    if lfs.attributes(toc_dir, "mode") == "directory" then
        for name in lfs.dir(toc_dir) do
            if name:match("%.lua$") then
                local a = lfs.attributes(toc_dir .. "/" .. name)
                if a and a.mode == "file" then
                    st.toc_count = st.toc_count + 1
                    st.total_bytes = st.total_bytes + (a.size or 0)
                    local bid = name:gsub("%.lua$", "")
                    if not shelf_titles[bid] then
                        local t = readLua(toc_dir .. "/" .. name)
                        if t and t.title then shelf_titles[bid] = t.title end
                    end
                    local bm = ensureBook(bid)
                    bm.title = shelf_titles[bid] or bm.title
                    bm.has_toc = true
                    bm.bytes = bm.bytes + (a.size or 0)
                end
            end
        end
    end

    local ch_dir = root .. "/chapters"
    if lfs.attributes(ch_dir, "mode") == "directory" then
        for bid in lfs.dir(ch_dir) do
            if bid ~= "." and bid ~= ".." then
                local bdir = ch_dir .. "/" .. bid
                if lfs.attributes(bdir, "mode") == "directory" then
                    local cnt, bytes = 0, 0
                    for fname in lfs.dir(bdir) do
                        if fname ~= "." and fname ~= ".." then
                            local a = lfs.attributes(bdir .. "/" .. fname)
                            if a and a.mode == "file" then
                                bytes = bytes + (a.size or 0)
                                if fname:match("%.html$") or fname:match("%.epub$") then cnt = cnt + 1 end
                            end
                        end
                    end
                    if cnt > 0 or bytes > 0 then
                        st.chapter_count = st.chapter_count + cnt
                        st.total_bytes = st.total_bytes + bytes
                        local bm = ensureBook(bid)
                        bm.chapters = cnt
                        bm.bytes = bm.bytes + bytes
                    end
                end
            end
        end
    end

    local cm_dir = root .. "/comments"
    if lfs.attributes(cm_dir, "mode") == "directory" then
        for entry in lfs.dir(cm_dir) do
            if entry ~= "." and entry ~= ".." then
                local ep = cm_dir .. "/" .. entry
                local ea = lfs.attributes(ep)
                if ea and ea.mode == "directory" then
                    local bm = ensureBook(entry)
                    for fname in lfs.dir(ep) do
                        if fname:match("%.lua$") then
                            local fa = lfs.attributes(ep .. "/" .. fname)
                            if fa and fa.mode == "file" then
                                local bag = readLua(ep .. "/" .. fname)
                                local seg_n = 0
                                if bag then for _ in pairs(bag) do seg_n = seg_n + 1 end end
                                st.comment_count = st.comment_count + seg_n
                                st.total_bytes = st.total_bytes + (fa.size or 0)
                                bm.comments = bm.comments + seg_n
                                bm.bytes = bm.bytes + (fa.size or 0)
                            end
                        end
                    end
                elseif ea and ea.mode == "file" and entry:match("%.lua$") then
                    st.comment_count = st.comment_count + 1
                    st.total_bytes = st.total_bytes + (ea.size or 0)
                    local bid = entry:match("^([^_]+)_")
                    if bid then
                        local bm = ensureBook(bid)
                        bm.comments = bm.comments + 1
                        bm.bytes = bm.bytes + (ea.size or 0)
                    end
                end
            end
        end
    end

    for _bid, bm in pairs(books_map) do
        if bm.chapters > 0 or bm.comments > 0 or bm.has_toc then
            st.books[#st.books + 1] = bm
        end
    end
    table.sort(st.books, function(a, b) return a.bytes > b.bytes end)
    return st
end

-- List cached chapters for a specific novel (with per-chapter cached comment count & size).
function Cache.bookChapters(book_id)
    local bid = tostring(book_id)
    local cm_counts, cm_bytes = {}, {}
    local cm_bdir = Cache.root() .. "/comments/" .. bid
    if lfs.attributes(cm_bdir, "mode") == "directory" then
        for fname in lfs.dir(cm_bdir) do
            local cid = fname:match("^(.+)%.lua$")
            if cid then
                local a = lfs.attributes(cm_bdir .. "/" .. fname)
                cm_bytes[cid] = a and a.size or 0
                cm_counts[cid] = Cache.chapterCommentCount(bid, cid)
            end
        end
    end

    local by_id = {}
    local bdir = Cache.root() .. "/chapters/" .. bid
    if lfs.attributes(bdir, "mode") == "directory" then
        for fname in lfs.dir(bdir) do
            local cid = fname:match("^(.+)%.html$") or fname:match("^(.+)%.epub$")
            if cid then
                local a = lfs.attributes(bdir .. "/" .. fname)
                local meta = readLua(bdir .. "/" .. cid .. ".meta.lua")
                if chapterMetaCompatible(meta) then
                    by_id[cid] = {
                        chapter_id = cid,
                        title = (meta and meta.title) or ("章节 " .. cid),
                        bytes = (a and a.size or 0) + (cm_bytes[cid] or 0),
                        comments = cm_counts[cid] or 0,
                    }
                end
            end
        end
    end

    local out, seen = {}, {}
    local toc = Cache.getToc(bid)
    if toc and toc.volumes then
        for _i, v in ipairs(toc.volumes) do
            for _j, ch in ipairs(v.chapters or {}) do
                local cid = tostring(ch.chapter_id)
                if by_id[cid] then
                    out[#out + 1] = by_id[cid]
                    seen[cid] = true
                end
            end
        end
    end
    for cid, item in pairs(by_id) do
        if not seen[cid] then out[#out + 1] = item end
    end
    return out
end

function Cache.clearBookComments(book_id)
    local bid = tostring(book_id)
    removeDir(Cache.root() .. "/comments/" .. bid)
end

function Cache.clearChapter(book_id, cid)
    local bid, c = tostring(book_id), tostring(cid)
    os.remove(Cache.root() .. "/chapters/" .. bid .. "/" .. c .. ".html")
    os.remove(Cache.root() .. "/chapters/" .. bid .. "/" .. c .. ".epub")
    os.remove(Cache.root() .. "/chapters/" .. bid .. "/" .. c .. ".xhtml")
    os.remove(Cache.root() .. "/chapters/" .. bid .. "/" .. c .. ".meta.lua")
    os.remove(Cache.root() .. "/comments/" .. bid .. "/" .. c .. ".lua")
end

function Cache.markChapterSubscribed(book_id, cid)
    local bid, c = tostring(book_id), tostring(cid)
    local toc = Cache.getToc(bid)
    if toc and type(toc.volumes) == "table" then
        local changed = false
        for _i, v in ipairs(toc.volumes) do
            for _j, ch in ipairs(v.chapters or {}) do
                if tostring(ch.chapter_id) == c and not ch.subscribed then
                    ch.subscribed = true
                    changed = true
                end
            end
        end
        if changed then Cache.saveToc(bid, toc) end
    end
    os.remove(Cache.root() .. "/chapters/" .. bid .. "/" .. c .. ".html")
    os.remove(Cache.root() .. "/chapters/" .. bid .. "/" .. c .. ".epub")
    os.remove(Cache.root() .. "/chapters/" .. bid .. "/" .. c .. ".xhtml")
    os.remove(Cache.root() .. "/chapters/" .. bid .. "/" .. c .. ".meta.lua")
end

function Cache.clearComments()
    removeDir(Cache.root() .. "/comments")
end

function Cache.clearLists()
    os.remove(Cache.root() .. "/shelf.lua")
    removeDir(Cache.root() .. "/toc")
    Cache.clearStore()
end

function Cache.clearBook(book_id)
    local bid = tostring(book_id)
    removeDir(Cache.root() .. "/chapters/" .. bid)
    os.remove(Cache.root() .. "/toc/" .. bid .. ".lua")
    removeDir(Cache.root() .. "/comments/" .. bid)
end

function Cache.clearAll()
    removeDir(Cache.root())
end

return Cache
