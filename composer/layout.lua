--[[
Pure-Lua layout geometry, typography sizing, calendar formatting, and
e-ink grayscale tone-curve LUT for artistwallpaper.koplugin.

Aligned directly with onepage.koplugin/onepage_layout.lua:
- Top: Album cover photo (scale-to-cover, center-crop).
- Middle: Slim dark band showing album / music label.
- Bottom-left: Selected 2..4 lines of lyrics + artist & track signature.
- Bottom-right: Calendar column (weekday + large day numeral + "Mon YYYY")
  separated by a 2px vertical rule.
- Three styles: "card" (白底圆角卡), "poster" (满版圆角卡), "fullscreen" (全屏),
  and two palettes: "high" (高对比白，默认) and "classic" (经典灰).
]]

local Layout = {
    VERSION = 2,
    DEFAULT_STYLE = "card",
    DEFAULT_CONTRAST = "high",
    DEFAULT_WIDTH = 1072,
    DEFAULT_HEIGHT = 1448,
}

local STYLES = { card = true, poster = true, fullscreen = true }
local MONTHS = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }
local WEEKDAYS_EN = { "SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT" }

local function round(v) return math.floor(v + 0.5) end
Layout.round = round

function Layout.style(value)
    return STYLES[value] and value or Layout.DEFAULT_STYLE
end

function Layout.is_card(style)
    return style == "card" or style == "poster"
end

function Layout.contrast(value)
    return (value == "classic" and "classic") or "high"
end

function Layout.month_name(month)
    return MONTHS[tonumber(month) or 0] or "Jan"
end

function Layout.weekday_name(wday)
    return WEEKDAYS_EN[tonumber(wday) or 0] or "MON"
end

-- Build calendar date components from a timestamp or explicit date table.
-- Uses Beijing time (UTC+8) when given a raw Unix timestamp, matching onepage.koplugin.
function Layout.date_parts(date_input)
    if type(date_input) == "table" and date_input.year and date_input.month and date_input.day then
        local y = tonumber(date_input.year) or 2026
        local m = tonumber(date_input.month) or 1
        local d = tonumber(date_input.day) or 1
        local wday = tonumber(date_input.wday)
        if not wday then
            local ts = os.time({ year = y, month = m, day = d, hour = 12 })
            wday = os.date("*t", ts).wday
        end
        return {
            year = string.format("%04d", y),
            month = m,
            day = string.format("%02d", d),
            month_year = Layout.month_name(m) .. " " .. string.format("%04d", y),
            weekday = Layout.weekday_name(wday),
            compact = string.format("%04d%02d%02d", y, m, d),
            dotted = string.format("%04d.%02d.%02d", y, m, d),
        }
    end
    local ts = tonumber(date_input) or os.time()
    local t = os.date("!*t", ts + 8 * 3600)
    return {
        year = string.format("%04d", t.year),
        month = t.month,
        day = string.format("%02d", t.day),
        month_year = Layout.month_name(t.month) .. " " .. string.format("%04d", t.year),
        weekday = Layout.weekday_name(t.wday),
        compact = string.format("%04d%02d%02d", t.year, t.month, t.day),
        dotted = string.format("%04d.%02d.%02d", t.year, t.month, t.day),
    }
end

-- Greys are 0..255. Matches onepage.koplugin's classic and high-contrast palettes.
local PALETTES = {
    classic = {
        canvas = 0xEE,
        card = 0xFF,
        cat = 0x4A,
        cat_text = 0xFF,
        info = 0xD9,
        date = 0xFA,
        text = 0x1A,
        meta = 0x44,
        rule = 0xC0,
    },
    high = {
        canvas = 0xE8,
        card = 0xFF,
        cat = 0x22,
        cat_text = 0xFF,
        info = 0xFF,
        date = 0xFF,
        text = 0x00,
        meta = 0x44,
        rule = 0x99,
    },
}

-- Content split inside an arbitrary card/screen rectangle:
--   top    -> album cover (photo)
--   middle -> slim category/album band (cat)
--   bottom -> left lyrics+byline (info) | right calendar (date)
local function content_boxes(x, y, w, h, compact)
    -- Album covers are 1:1 squares: target ~72% height (capped at w) so square
    -- artwork keeps near-100% visibility without slicing off bottom cover text,
    -- while reserving ~24% below for lyrics/byline + calendar.
    local photo_h = math.min(w, round(h * (compact and 0.720 or 0.725)))
    local cat_h = round(h * (compact and 0.042 or 0.042))
    local info_h = h - photo_h - cat_h
    local date_w = round(w * 0.215)
    local info_w = w - date_w

    local pad_x = round(w * 0.036)
    local pad_y = math.max(10, round(info_h * 0.085))
    local inner_h = math.max(24, info_h - 2 * pad_y)
    local byline_h = math.max(20, round(inner_h * 0.24))
    local gap = math.max(6, round(inner_h * 0.06))
    local lyrics_h = math.max(24, inner_h - byline_h - gap)

    local info_x = x
    local info_y = y + photo_h + cat_h

    return {
        x = x, y = y, w = w, h = h,
        photo = { x = x, y = y, w = w, h = photo_h },
        cat = { x = x, y = y + photo_h, w = w, h = cat_h },
        info = { x = info_x, y = info_y, w = info_w, h = info_h },
        lyrics = {
            x = info_x + pad_x,
            y = info_y + pad_y,
            w = math.max(1, info_w - 2 * pad_x),
            h = lyrics_h,
        },
        byline = {
            x = info_x + pad_x,
            y = info_y + pad_y + lyrics_h + gap,
            w = math.max(1, info_w - 2 * pad_x),
            h = byline_h,
        },
        date = { x = x + info_w, y = info_y, w = date_w, h = info_h },
    }
end

function Layout.for_screen(width, height, style, contrast)
    width = math.floor(tonumber(width) or 0)
    height = math.floor(tonumber(height) or 0)
    assert(width > 0 and height > 0, "invalid screen size")

    style = Layout.style(style)
    contrast = Layout.contrast(contrast)
    local colors = PALETTES[contrast]

    local result = {
        version = Layout.VERSION,
        style = style,
        contrast = contrast,
        width = width,
        height = height,
        colors = colors,
    }

    if style == "fullscreen" then
        result.card = nil
        result.content = content_boxes(0, 0, width, height, false)
        result.header = nil
        result.footer = nil
    else
        local margin_x = round(width * 0.084)
        local card_y = round(height * 0.088)
        local card_h = round(height * 0.812)
        local radius = round(math.min(width, height) * 0.042)
        result.card = {
            x = margin_x,
            y = card_y,
            w = width - 2 * margin_x,
            h = card_h,
            radius = radius,
        }
        local c = result.card
        if style == "poster" then
            result.content = content_boxes(c.x, c.y, c.w, c.h, true)
        else
            local pad = round(width * 0.028)
            result.content = content_boxes(c.x + pad, c.y + pad, c.w - 2 * pad, c.h - 2 * pad, true)
        end
        result.header = { x = c.x, y = round(card_y * 0.34), w = c.w, h = round(card_y * 0.44) }
        local below = height - (c.y + c.h)
        result.footer = { x = c.x, y = c.y + c.h + round(below * 0.26), w = c.w, h = round(below * 0.46) }
    end

    local box = result.content
    local is_card = Layout.is_card(style)
    local unit = is_card and box.w or width

    local lyrics = math.max(12, math.min(round(unit * (is_card and 0.042 or 0.036)),
        math.floor(box.lyrics.h * 0.24)))
    local lyrics_min = math.max(10, math.min(round(unit * 0.024), lyrics))
    local byline = math.max(11, math.min(round(unit * (is_card and 0.025 or 0.022)),
        math.floor(box.byline.h * 0.62)))
    local byline_min = math.max(10, math.min(round(unit * 0.018), byline))
    local day = math.max(24, math.min(round(unit * 0.092), math.floor(box.date.h * 0.34)))

    result.fonts = {
        lyrics = lyrics,
        lyrics_min = lyrics_min,
        title_fallback = math.max(16, math.min(round(unit * 0.052), math.floor(box.lyrics.h * 0.36))),
        byline = byline,
        byline_min = byline_min,
        category = math.max(10, math.min(round(unit * 0.022), math.floor(box.cat.h * 0.65))),
        weekday = math.max(10, math.min(round(unit * 0.021), math.floor(box.date.h * 0.14))),
        day = day,
        day_min = math.max(18, round(day * 0.72)),
        month = math.max(10, math.min(round(unit * 0.021), math.floor(box.date.h * 0.14))),
        header = math.max(10, round(width * 0.019)),
        footer = math.max(10, round(width * 0.017)),
    }
    result.padding = round(unit * 0.032)

    -- Keep top-level aliases for convenience
    result.cover = box.photo
    result.lyrics = box.lyrics
    result.byline = box.byline
    result.date = box.date
    return result
end

-- Horizontal inset for one row of a rounded card (same arc formula as onepage.koplugin).
function Layout.row_inset(y_in_card, card_h, radius_x, radius_y)
    if radius_x <= 0 or radius_y <= 0 then return 0 end
    local edge = math.min(y_in_card + 0.5, card_h - y_in_card - 0.5)
    if edge >= radius_y then return 0 end
    local arc = math.max(0, 1 - edge / radius_y)
    return round(radius_x * (1 - math.sqrt(1 - arc * arc)))
end

local function clean_str(s)
    if type(s) ~= "string" then return "" end
    return s:match("^%s*(.-)%s*$") or ""
end

-- Slim dark band label between cover and bottom panel.
function Layout.band_text(meta)
    if type(meta) ~= "table" then return "音乐 · 歌词" end
    local album = clean_str(meta.collection_name)
    if album ~= "" then
        return "音乐  ·  《" .. album .. "》"
    end
    return "音乐  ·  歌词"
end

-- Bottom-left signature beneath lyrics: "—— 歌手 · 歌名"
function Layout.byline_text(meta)
    if type(meta) ~= "table" then return "" end
    local artist = clean_str(meta.artist_name)
    local track = clean_str(meta.track_name)
    if artist ~= "" and track ~= "" then
        return "—— " .. artist .. " · " .. track
    elseif track ~= "" then
        return "—— " .. track
    elseif artist ~= "" then
        return "—— " .. artist
    end
    return ""
end

-- Full attribution string for UI titles, toasts, and diagnostics: "歌手 - 歌名 · 《专辑名》"
function Layout.attribution_text(meta)
    if type(meta) ~= "table" then return "" end
    local artist = clean_str(meta.artist_name)
    local track = clean_str(meta.track_name)
    local album = clean_str(meta.collection_name)

    local head = ""
    if artist ~= "" and track ~= "" then
        head = artist .. " - " .. track
    elseif track ~= "" then
        head = track
    elseif artist ~= "" then
        head = artist
    end

    if album ~= "" then
        if head ~= "" then
            return head .. " · 《" .. album .. "》"
        end
        return "《" .. album .. "》"
    end
    return head
end

-- Card/Poster outer footer below the rounded card.
function Layout.footer_text(meta, date_parts)
    local bits = {}
    if type(date_parts) == "table" and clean_str(date_parts.dotted) ~= "" then
        bits[#bits + 1] = date_parts.dotted
    end
    if type(meta) == "table" then
        local artist = clean_str(meta.artist_name)
        local track = clean_str(meta.track_name)
        local album = clean_str(meta.collection_name)
        if artist ~= "" then bits[#bits + 1] = artist end
        if album ~= "" then
            bits[#bits + 1] = "《" .. album .. "》"
        elseif track ~= "" then
            bits[#bits + 1] = track
        end
    end
    return table.concat(bits, "  ·  ")
end

-- Adaptive 256-entry e-ink grayscale tone-mapping LUT (indexed 0..255 -> 0..255).
function Layout.build_eink_lut(mean_luma, p90_luma)
    mean_luma = tonumber(mean_luma) or 128
    p90_luma = tonumber(p90_luma) or 220

    local gamma = 1.0
    local black_floor = 12
    local white_ceil = 250
    local gain = 1.0

    if mean_luma < 65 or p90_luma < 130 then
        gamma = 0.72
        black_floor = 22
        gain = 1.08
    elseif mean_luma < 95 or p90_luma < 165 then
        gamma = 0.84
        black_floor = 18
        gain = 1.04
    elseif mean_luma > 210 then
        gamma = 1.08
        black_floor = 8
        gain = 1.0
    end

    local lut = {}
    local span = white_ceil - black_floor
    for v = 0, 255 do
        local norm = v / 255.0
        local lifted = norm ^ gamma
        local centered = (lifted - 0.5) * gain + 0.5
        if centered < 0 then centered = 0 elseif centered > 1 then centered = 1 end
        local mapped = round(black_floor + centered * span)
        if mapped < 0 then mapped = 0 elseif mapped > 255 then mapped = 255 end
        lut[v] = mapped
    end
    return lut
end

function Layout.validate(L)
    if type(L) ~= "table" or not L.content then
        return false, "missing layout content"
    end
    local b = L.content
    if b.photo.h + b.cat.h + b.info.h ~= b.h then
        return false, "vertical split mismatch"
    end
    if b.info.w + b.date.w ~= b.w then
        return false, "horizontal split mismatch"
    end
    if b.lyrics.y + b.lyrics.h > b.byline.y then
        return false, "lyrics overlaps byline"
    end
    if b.byline.y + b.byline.h > b.info.y + b.info.h then
        return false, "byline out of info box"
    end
    if L.card then
        local c = L.card
        if c.x < 0 or c.y < 0 or c.x + c.w > L.width or c.y + c.h > L.height then
            return false, "card out of canvas"
        end
        if b.x < c.x or b.y < c.y or b.x + b.w > c.x + c.w or b.y + b.h > c.y + c.h then
            return false, "content out of card"
        end
    end
    for name, size in pairs(L.fonts or {}) do
        if type(size) ~= "number" or size <= 0 then
            return false, "invalid font size: " .. tostring(name)
        end
    end
    if L.fonts.lyrics_min > L.fonts.lyrics then
        return false, "lyrics_min exceeds lyrics"
    end
    if L.fonts.byline_min > L.fonts.byline then
        return false, "byline_min exceeds byline"
    end
    return true
end

return Layout
