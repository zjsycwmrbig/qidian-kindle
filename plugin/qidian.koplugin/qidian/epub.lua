-- Minimal pure-Lua uncompressed EPUB (ZIP_STORED) packager for font-obfuscated chapters.
-- CREngine loads @font-face embedded fonts natively from EPUB containers (including woff2/ttf).
local bit = require("bit")

local Epub = {}

local crc_table
local function crc32(str)
    if not crc_table then
        crc_table = {}
        for i = 0, 255 do
            local c = i
            for _ = 1, 8 do
                if bit.band(c, 1) ~= 0 then
                    c = bit.bxor(bit.rshift(c, 1), 0xEDB88320)
                else
                    c = bit.rshift(c, 1)
                end
            end
            crc_table[i] = c
        end
    end
    local crc = 0xFFFFFFFF
    for i = 1, #str do
        local b = str:byte(i)
        crc = bit.bxor(bit.rshift(crc, 8), crc_table[bit.band(bit.bxor(crc, b), 0xFF)])
    end
    crc = bit.bxor(crc, 0xFFFFFFFF)
    if crc < 0 then crc = crc + 4294967296 end
    return crc
end

local function u16(n)
    return string.char(n % 256, math.floor(n / 256) % 256)
end

local function u32(n)
    return string.char(
        n % 256,
        math.floor(n / 256) % 256,
        math.floor(n / 65536) % 256,
        math.floor(n / 16777216) % 256
    )
end

local function xmlEsc(s)
    return (tostring(s or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end

local MIME_BY_FMT = {
    woff2 = "font/woff2",
    woff = "font/woff",
    ttf = "font/ttf",
    otf = "font/otf",
}

local function buildZip(entries)
    local out = {}
    local central = {}
    local offset = 0

    for _i, e in ipairs(entries) do
        local name = e.name
        local data = e.data
        local crc = crc32(data)
        local sz = #data
        local nlen = #name

        local local_hdr = "PK\3\4"
            .. u16(20) -- version needed: 2.0
            .. u16(0)  -- flags
            .. u16(0)  -- method: STORED
            .. u16(0)  -- mod time
            .. u16(0)  -- mod date
            .. u32(crc)
            .. u32(sz)
            .. u32(sz)
            .. u16(nlen)
            .. u16(0)  -- extra len
            .. name

        out[#out + 1] = local_hdr
        out[#out + 1] = data

        central[#central + 1] = "PK\1\2"
            .. u16(20) -- version made by
            .. u16(20) -- version needed
            .. u16(0)  -- flags
            .. u16(0)  -- method: STORED
            .. u16(0)  -- mod time
            .. u16(0)  -- mod date
            .. u32(crc)
            .. u32(sz)
            .. u32(sz)
            .. u16(nlen)
            .. u16(0)  -- extra len
            .. u16(0)  -- comment len
            .. u16(0)  -- disk start
            .. u16(0)  -- internal attrs
            .. u32(0)  -- external attrs
            .. u32(offset)
            .. name

        offset = offset + #local_hdr + sz
    end

    local cd = table.concat(central)
    local eocd = "PK\5\6"
        .. u16(0)
        .. u16(0)
        .. u16(#entries)
        .. u16(#entries)
        .. u32(#cd)
        .. u32(offset)
        .. u16(0)

    out[#out + 1] = cd
    out[#out + 1] = eocd
    return table.concat(out)
end

-- Write a single-chapter EPUB embedding `xhtml` and any font files in `font_items`.
-- Each font item: { file = "<sha>.woff2", path = "/abs/path/<sha>.woff2", format = "woff2" }
function Epub.write(epub_path, title, xhtml, font_items)
    local manifest = { '    <item id="ch" href="chapter.xhtml" media-type="application/xhtml+xml"/>' }
    local font_entries = {}
    local idx = 0
    for _i, fi in ipairs(font_items or {}) do
        if fi.file and fi.path then
            local f = io.open(fi.path, "rb")
            if f then
                local bytes = f:read("*a")
                f:close()
                if bytes and #bytes > 0 then
                    idx = idx + 1
                    local mime = MIME_BY_FMT[fi.format] or "application/octet-stream"
                    manifest[#manifest + 1] = string.format(
                        '    <item id="f%d" href="%s" media-type="%s"/>',
                        idx, xmlEsc(fi.file), mime)
                    font_entries[#font_entries + 1] = {
                        name = "OEBPS/" .. fi.file,
                        data = bytes,
                    }
                end
            end
        end
    end

    local container_xml = '<?xml version="1.0" encoding="utf-8"?>\n'
        .. '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">\n'
        .. '  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>\n'
        .. '</container>'

    local opf_xml = '<?xml version="1.0" encoding="utf-8"?>\n'
        .. '<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">\n'
        .. '  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">\n'
        .. '    <dc:identifier id="uid">qidian-chapter</dc:identifier>\n'
        .. '    <dc:title>' .. xmlEsc(title or "章节") .. '</dc:title>\n'
        .. '    <dc:language>zh-CN</dc:language>\n'
        .. '  </metadata>\n'
        .. '  <manifest>\n'
        .. table.concat(manifest, "\n") .. '\n'
        .. '  </manifest>\n'
        .. '  <spine><itemref idref="ch"/></spine>\n'
        .. '</package>'

    local entries = {
        { name = "mimetype", data = "application/epub+zip" },
        { name = "META-INF/container.xml", data = container_xml },
        { name = "OEBPS/content.opf", data = opf_xml },
        { name = "OEBPS/chapter.xhtml", data = xhtml },
    }
    for _i, fe in ipairs(font_entries) do
        entries[#entries + 1] = fe
    end

    local blob = buildZip(entries)
    local tmp = epub_path .. ".tmp"
    local wf, err = io.open(tmp, "wb")
    if not wf then return false, err end
    wf:write(blob)
    wf:close()
    os.remove(epub_path)
    local ok, rerr = os.rename(tmp, epub_path)
    if not ok then
        os.remove(tmp)
        return false, rerr
    end
    return true
end

return Epub
