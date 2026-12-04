--[[
E-ink grayscale wallpaper composer for artistwallpaper.koplugin.

Aligned with onepage.koplugin/onepage_wallpaper.lua:
- Top: Album cover scaled-to-cover & center-cropped, converted to 8-bit grayscale
  with adaptive e-ink tone curve (lifts dark covers so shadows stay clear).
- Middle: Slim dark category/album band ("音乐 · 《专辑名》").
- Bottom-left: Selected 2..4 lines of lyrics + "—— 歌手 · 歌名" byline.
- Bottom-right: Calendar column (weekday + big day numeral + "Mon YYYY") with a
  2px vertical separator painted last.
- Card/Poster styles clip corners row-by-row via Layout.row_inset and add header
  & footer text on the outer light-grey canvas.
- Final buffer is 16-level e-ink dithered (ditherblitFrom), verified via ffi/png,
  written atomically, and published to display/wallpaper.png.
]]

local THIS_DIR = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local Layout = dofile(THIS_DIR .. "layout.lua")

local has_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not has_lfs then
    has_lfs, lfs = pcall(require, "lfs")
end
local has_logger, logger = pcall(require, "logger")
local has_util, util = pcall(require, "util")
local has_ffiutil, ffiutil = pcall(require, "ffi/util")

local Wallpaper = {
    MAX_SOURCE_BYTES = 8 * 1024 * 1024,
    MAX_SOURCE_PIXELS = 12 * 1024 * 1024,
    MAX_PNG_BYTES = 32 * 1024 * 1024,
    MAX_PNG_PIXELS = 12 * 1024 * 1024,
    MAX_IMAGE_EDGE = 4096,
}

local PNG_SIGNATURE = "\137PNG\r\n\26\n"
local PNG_END = "\0\0\0\0IEND\174\66\96\130"

local function log_warn(...)
    if has_logger and logger and logger.warn then logger.warn(...) end
end

local function log_info(...)
    if has_logger and logger and logger.info then logger.info(...) end
end

local function round(v) return math.floor(v + 0.5) end

local function join_path(...)
    local parts = { ... }
    if has_ffiutil and ffiutil and ffiutil.joinPath then
        local acc
        for i = 1, #parts do
            local p = tostring(parts[i] or "")
            if p ~= "" then
                acc = acc and ffiutil.joinPath(acc, p) or p
            end
        end
        return acc or ""
    end
    local out = {}
    for i = 1, #parts do
        local p = tostring(parts[i] or "")
        if p ~= "" then
            if #out > 0 then p = p:gsub("^/+", "") end
            if i < #parts then p = p:gsub("/+$", "") end
            out[#out + 1] = p
        end
    end
    return table.concat(out, "/")
end

local function make_path(dir)
    if has_util and util and util.makePath then
        local ok, err = util.makePath(dir)
        return ok ~= false, err
    end
    return true
end

local function big_endian(data, offset, length)
    local value = 0
    for i = offset, offset + length - 1 do
        value = value * 256 + data:byte(i)
    end
    return value
end

local function dimensions_fit(width, height, max_pixels)
    return width and height and width > 0 and height > 0
        and width <= Wallpaper.MAX_IMAGE_EDGE and height <= Wallpaper.MAX_IMAGE_EDGE
        and width * height <= max_pixels
end

----------------------------------------------------------------------
-- Image validation & decoding (JPEG + PNG)
----------------------------------------------------------------------

local function jpeg_dimensions(data)
    local pos = 3
    while pos <= #data and data:byte(pos) == 255 do
        repeat pos = pos + 1 until pos > #data or data:byte(pos) ~= 255
        if pos > #data then return end
        local marker = data:byte(pos)
        pos = pos + 1
        if not marker or marker == 0 or marker == 218 or marker == 222
            or (marker >= 208 and marker <= 217) or pos + 1 > #data then
            return
        end
        local length = big_endian(data, pos, 2)
        if length < 2 or pos + length > #data then return end
        if marker == 192 or marker == 193 or marker == 194 then
            if length < 11 or length ~= 8 + 3 * data:byte(pos + 7) then return end
            return big_endian(data, pos + 5, 2), big_endian(data, pos + 3, 2)
        end
        if marker >= 192 and marker <= 207 and marker ~= 196 and marker ~= 204 then return end
        pos = pos + length
    end
end

local function png_dimensions(data)
    if #data < 24 then return nil end
    if data:sub(1, 16) ~= PNG_SIGNATURE .. "\0\0\0\13IHDR" then return nil end
    return big_endian(data, 17, 4), big_endian(data, 21, 4)
end

function Wallpaper.is_valid_png(path)
    if not path or path == "" then return false end
    local attrs = has_lfs and lfs.attributes(path)
    if attrs and (attrs.mode ~= "file" or attrs.size < 45 or attrs.size > Wallpaper.MAX_PNG_BYTES) then
        return false
    end
    local file = io.open(path, "rb")
    if not file then return false end
    local head = file:read(24)
    local tail
    if file:seek("end", -12) then tail = file:read(12) end
    local closed = file:close()
    if not closed or not head or #head ~= 24 or not tail or #tail ~= 12 then return false end
    if head:sub(1, 16) ~= PNG_SIGNATURE .. "\0\0\0\13IHDR" or tail ~= PNG_END then return false end
    if not dimensions_fit(big_endian(head, 17, 4), big_endian(head, 21, 4), Wallpaper.MAX_PNG_PIXELS) then
        return false
    end

    local ffi_ok, ffi = pcall(require, "ffi")
    local png_ok, Png = pcall(require, "ffi/png")
    if ffi_ok and png_ok and Png and Png.decodeFromFile then
        local called, ok, image = pcall(Png.decodeFromFile, path, 1)
        if not called or not ok then return false end
        if image and image.data then
            ffi.C.free(image.data)
        end
    end
    return true
end

local function decode_cover(RenderImage, path)
    local file, err = io.open(path, "rb")
    if not file then return nil, err or "open_error" end
    local size = file:seek("end")
    if not size or size < 45 then
        file:close()
        return nil, "cover_too_small"
    end
    if size > Wallpaper.MAX_SOURCE_BYTES then
        file:close()
        return nil, "cover_too_large"
    end
    file:seek("set", 0)
    local data = file:read(size)
    file:close()
    if not data or #data ~= size then
        return nil, "cover_read_error"
    end

    local w, h
    if data:sub(1, 2) == "\255\216" and data:sub(-2) == "\255\217" then
        w, h = jpeg_dimensions(data)
    elseif data:sub(1, 8) == PNG_SIGNATURE and data:sub(-12) == PNG_END then
        w, h = png_dimensions(data)
    else
        return nil, "unsupported_cover_format"
    end

    if not dimensions_fit(w, h, Wallpaper.MAX_SOURCE_PIXELS) then
        return nil, "cover_dimensions_invalid"
    end

    local ok, image = pcall(RenderImage.renderImageData, RenderImage, data, #data, false)
    if not ok or not image then
        return nil, tostring(image or "cannot_decode_cover")
    end
    return image
end

----------------------------------------------------------------------
-- E-ink adaptive grayscale tone mapping on BB8 cover buffer
----------------------------------------------------------------------

local function enhance_cover_for_eink(cover_bb, Blitbuffer)
    local ok = pcall(function()
        local w, h = cover_bb:getWidth(), cover_bb:getHeight()
        if w <= 0 or h <= 0 then return end

        local hist = {}
        for i = 0, 255 do hist[i] = 0 end
        local step = math.max(1, math.floor(math.min(w, h) / 96))
        local sum, count = 0, 0
        for y = 0, h - 1, step do
            for x = 0, w - 1, step do
                local v = cover_bb:getPixel(x, y).a
                hist[v] = hist[v] + 1
                sum = sum + v
                count = count + 1
            end
        end
        if count == 0 then return end

        local mean_luma = sum / count
        local p90_target = math.ceil(count * 0.90)
        local acc, p90_luma = 0, 220
        for v = 0, 255 do
            acc = acc + hist[v]
            if acc >= p90_target then
                p90_luma = v
                break
            end
        end

        local lut = Layout.build_eink_lut(mean_luma, p90_luma)
        local color_lut = {}
        for v = 0, 255 do
            color_lut[v] = Blitbuffer.Color8(lut[v])
        end

        for y = 0, h - 1 do
            for x = 0, w - 1 do
                local v = cover_bb:getPixel(x, y).a
                cover_bb:setPixel(x, y, color_lut[v])
            end
        end
    end)
    if not ok then
        log_warn("artistwallpaper: 封面自适应增强跳过，使用默认灰度")
    end
end

----------------------------------------------------------------------
-- Typography helper (aligned with onepage_wallpaper.lua)
----------------------------------------------------------------------

local function text_in_box(text, box, size, min_size, fgcolor, bgcolor, alignment)
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local Font = require("ui/font")
    local Screen = require("device").screen
    local screen_scale = Screen:scaleBySize(1024) / 1024
    if screen_scale <= 0 then screen_scale = 1 end

    local current = size
    while true do
        local widget = TextBoxWidget:new{
            text = text,
            face = Font:getFace("cfont", math.max(1, round(current / screen_scale))),
            width = math.max(1, box.w),
            height = math.max(1, box.h),
            height_adjust = true,
            height_overflow_show_ellipsis = true,
            alignment = alignment or "left",
            alignment_strict = true,
            auto_para_direction = true,
            fgcolor = fgcolor,
            bgcolor = bgcolor,
        }
        if current <= min_size or (not widget.line_with_ellipsis and widget:getSize().h <= box.h) then
            return widget
        end
        widget:free()
        current = math.max(min_size, current - 1)
    end
end

local function paint_text(text, box, size, min_size, fgcolor, bgcolor, alignment, bb, valign)
    if type(text) ~= "string" or text == "" then return end
    local widget = text_in_box(text, box, size, min_size, fgcolor, bgcolor, alignment)
    local y = box.y
    if valign == "center" then
        local measured, height = pcall(function() return widget:getSize().h end)
        if measured and type(height) == "number" and height < box.h then
            y = box.y + math.floor((box.h - height) / 2)
        end
    elseif valign == "bottom" then
        local measured, height = pcall(function() return widget:getSize().h end)
        if measured and type(height) == "number" and height < box.h then
            y = box.y + (box.h - height)
        end
    end
    local painted, perr = pcall(widget.paintTo, widget, bb, box.x, y)
    widget:free()
    if not painted then error("Cannot paint text: " .. tostring(perr)) end
end

----------------------------------------------------------------------
-- Screen resolution detection (always portrait for KOReader screensaver)
----------------------------------------------------------------------

function Wallpaper.target_resolution(cfg_width, cfg_height)
    local w = math.floor(tonumber(cfg_width) or 0)
    local h = math.floor(tonumber(cfg_height) or 0)
    if w > 0 and h > 0 then
        return w, h
    end
    local dev_ok, Device = pcall(require, "device")
    if dev_ok and Device and Device.screen then
        local sw, sh = Device.screen:getWidth(), Device.screen:getHeight()
        if sw and sh and sw > 0 and sh > 0 then
            if sw > sh then sw, sh = sh, sw end
            return sw, sh
        end
    end
    return Layout.DEFAULT_WIDTH, Layout.DEFAULT_HEIGHT
end

----------------------------------------------------------------------
-- Publish & archive helpers
----------------------------------------------------------------------

local function copy_file_atomic(source, target)
    local input, err = io.open(source, "rb")
    if not input then return false, err or "open_source_failed" end
    local tmp = target .. ".tmp"
    local output, oerr = io.open(tmp, "wb")
    if not output then
        input:close()
        return false, oerr or "open_tmp_failed"
    end
    while true do
        local chunk = input:read(64 * 1024)
        if not chunk then break end
        local wok, werr = output:write(chunk)
        if not wok then
            input:close()
            output:close()
            os.remove(tmp)
            return false, werr or "write_failed"
        end
    end
    input:close()
    local closed, cerr = output:close()
    if not closed then
        os.remove(tmp)
        return false, cerr or "close_failed"
    end
    if not Wallpaper.is_valid_png(tmp) then
        os.remove(tmp)
        return false, "invalid_display_png"
    end
    local rok, rerr = os.rename(tmp, target)
    if not rok then
        os.remove(tmp)
        return false, rerr or "rename_failed"
    end
    return true
end

function Wallpaper.publish_to_display(source_png, display_dir)
    if not source_png or not Wallpaper.is_valid_png(source_png) then
        return false, "invalid_source_png"
    end
    local made, merr = make_path(display_dir)
    if not made then return false, merr or "mkdir_failed" end
    local target = join_path(display_dir, "wallpaper.png")
    local ok, err = copy_file_atomic(source_png, target)
    if not ok then return false, err end
    return true, nil, target
end

function Wallpaper.prune_archive(output_dir, keep_limit)
    keep_limit = tonumber(keep_limit) or 20
    if keep_limit <= 0 or not has_lfs then return end
    if lfs.attributes(output_dir, "mode") ~= "directory" then return end
    local files = {}
    for name in lfs.dir(output_dir) do
        if name:match("^artist_%d+.*%.png$") then
            local full = join_path(output_dir, name)
            local attrs = lfs.attributes(full)
            if attrs and attrs.mode == "file" then
                files[#files + 1] = { path = full, name = name, mtime = attrs.modification or 0 }
            end
        end
    end
    if #files <= keep_limit then return end
    table.sort(files, function(a, b)
        if a.mtime ~= b.mtime then return a.mtime > b.mtime end
        return a.name > b.name
    end)
    for i = keep_limit + 1, #files do
        os.remove(files[i].path)
    end
end

----------------------------------------------------------------------
-- Main compose & publish pipeline (onepage-style: cover + band + lyrics/calendar)
----------------------------------------------------------------------

function Wallpaper.compose(params)
    params = params or {}
    local output_path = params.output_path
    if type(output_path) ~= "string" or output_path == "" then
        return false, "missing_output_path"
    end

    local out_dir = output_path:match("^(.+)/[^/]+$")
    if out_dir and out_dir ~= "" then
        local made, merr = make_path(out_dir)
        if not made then return false, merr or "mkdir_failed" end
    end

    local width, height = Wallpaper.target_resolution(params.width, params.height)
    local style = Layout.style(params.style)
    local contrast = Layout.contrast(params.contrast)
    local L = Layout.for_screen(width, height, style, contrast)
    local valid, why = Layout.validate(L)
    if not valid then return false, why end

    local date_parts = Layout.date_parts(params.timestamp or os.time())

    local tmp = output_path .. ".tmp"
    os.remove(tmp)

    local original, cover_bb, panel, canvas, eink
    local ok, err = pcall(function()
        local bb_ok, Blitbuffer = pcall(require, "ffi/blitbuffer")
        if not bb_ok or not Blitbuffer then error("Blitbuffer unavailable") end
        local RenderImage = require("ui/renderimage")
        local function color(v) return Blitbuffer.Color8(v) end
        local colors = L.colors

        local panel_w = L.card and L.card.w or width
        local panel_h = L.card and L.card.h or height
        local ox = L.card and L.card.x or 0
        local oy = L.card and L.card.y or 0
        local C = L.content

        local function local_box(b, dx, dy, dw, dh)
            return {
                x = b.x - ox + (dx or 0),
                y = b.y - oy + (dy or 0),
                w = b.w + (dw or 0),
                h = b.h + (dh or 0),
            }
        end

        panel = Blitbuffer.new(panel_w, panel_h, Blitbuffer.TYPE_BB8)
        panel:paintRect(0, 0, panel_w, panel_h, color(colors.card))

        -- 1. Album cover photo (scale-to-cover, center-crop, adaptive e-ink grayscale)
        local pb = local_box(C.photo)
        if params.cover_path and params.cover_path ~= "" then
            local dec_err
            original, dec_err = decode_cover(RenderImage, params.cover_path)
            if not original then
                log_warn("artistwallpaper: 封面解码失败，改用占位框", tostring(dec_err))
            end
        end

        if original then
            local iw, ih = original:getWidth(), original:getHeight()
            local scale = math.max(pb.w / iw, pb.h / ih)
            local sw, sh = math.max(1, round(iw * scale)), math.max(1, round(ih * scale))
            local scaled = RenderImage:scaleBlitBuffer(original, sw, sh, false)
            if not scaled then error("Cannot scale album cover") end

            local sx, sy = math.floor((sw - pb.w) / 2), math.floor((sh - pb.h) / 2)
            cover_bb = Blitbuffer.new(pb.w, pb.h, Blitbuffer.TYPE_BB8)
            local blit_ok = pcall(cover_bb.blitFrom, cover_bb, scaled, 0, 0, sx, sy, pb.w, pb.h)
            scaled:free()
            if not blit_ok then error("Cannot blit scaled cover") end

            enhance_cover_for_eink(cover_bb, Blitbuffer)
            panel:blitFrom(cover_bb, pb.x, pb.y, 0, 0, pb.w, pb.h)
            cover_bb:free()
            cover_bb = nil
        else
            panel:paintRect(pb.x, pb.y, pb.w, pb.h, color(0xE0))
            local track_title = (params.meta and params.meta.track_name) or "♪"
            paint_text(track_title, pb, L.fonts.title_fallback, L.fonts.lyrics_min,
                color(colors.meta), color(0xE0), "center", panel, "center")
        end

        -- 2. Slim dark category/album band ("音乐 · 《专辑名》")
        local cat = local_box(C.cat)
        panel:paintRect(cat.x, cat.y, cat.w, cat.h, color(colors.cat))
        paint_text(Layout.band_text(params.meta), cat,
            L.fonts.category, L.fonts.category,
            color(colors.cat_text), color(colors.cat), "center", panel, "center")

        -- 3. Bottom-left info panel & bottom-right calendar panel
        local info = local_box(C.info)
        local date = local_box(C.date)
        panel:paintRect(info.x, info.y, info.w, info.h, color(colors.info))
        panel:paintRect(date.x, date.y, date.w, date.h, color(colors.date))

        -- 3a. Left: 2..4 lines of lyrics + "—— 歌手 · 歌名"
        local lbox = local_box(C.lyrics)
        local lyrics_text = type(params.lyrics_text) == "string"
            and params.lyrics_text:match("^%s*(.-)%s*$") or ""
        if lyrics_text ~= "" then
            paint_text(lyrics_text, lbox,
                L.fonts.lyrics, L.fonts.lyrics_min,
                color(colors.text), color(colors.info), "left", panel, "center")
        else
            local fallback_title = (params.meta and params.meta.track_name) or ""
            if fallback_title ~= "" then
                paint_text("《" .. fallback_title .. "》", lbox,
                    L.fonts.title_fallback, L.fonts.lyrics_min,
                    color(colors.text), color(colors.info), "left", panel, "center")
            end
        end

        local bbox = local_box(C.byline)
        local byline_text = Layout.byline_text(params.meta)
        if byline_text ~= "" then
            paint_text(byline_text, bbox,
                L.fonts.byline, L.fonts.byline_min,
                color(colors.meta), color(colors.info), "left", panel, "bottom")
        end

        -- 3b. Right: Calendar column (weekday + large day numeral + "Mon YYYY")
        local dpad = round(date.w * 0.08)
        local wk_box = {
            x = date.x + dpad, y = date.y + round(date.h * 0.10),
            w = math.max(1, date.w - 2 * dpad), h = round(date.h * 0.18),
        }
        local day_box = {
            x = date.x, y = date.y + round(date.h * 0.28),
            w = date.w, h = round(date.h * 0.46),
        }
        local mon_box = {
            x = date.x + dpad, y = date.y + round(date.h * 0.76),
            w = math.max(1, date.w - 2 * dpad), h = round(date.h * 0.18),
        }
        local date_fg, date_bg = color(colors.text), color(colors.date)
        paint_text(date_parts.weekday, wk_box, L.fonts.weekday, L.fonts.weekday,
            color(colors.meta), date_bg, "center", panel, "center")
        paint_text(date_parts.day, day_box, L.fonts.day, L.fonts.day_min,
            date_fg, date_bg, "center", panel, "center")
        paint_text(date_parts.month_year, mon_box, L.fonts.month, L.fonts.month,
            color(colors.meta), date_bg, "center", panel, "center")

        -- Vertical separator painted last so TextBoxWidget backgrounds don't erase it.
        if L.contrast == "high" then
            panel:paintRect(date.x, date.y, 2, date.h, color(colors.rule))
        end

        -- 4. Composite onto canvas (rounded corners + outer header/footer for card/poster)
        if L.card then
            canvas = Blitbuffer.new(width, height, Blitbuffer.TYPE_BB8)
            canvas:paintRect(0, 0, width, height, color(colors.canvas))
            local c = L.card
            for row = 0, panel_h - 1 do
                local inset = Layout.row_inset(row, panel_h, c.radius, c.radius)
                local left = math.max(0, inset)
                local right = math.min(panel_w, panel_w - inset)
                if right > left then
                    canvas:blitFrom(panel, c.x + left, c.y + row, left, row, right - left, 1)
                end
            end
            paint_text("ARTIST · LYRICS", L.header, L.fonts.header, L.fonts.header,
                color(colors.text), color(colors.canvas), "center", canvas, "center")
            paint_text(Layout.footer_text(params.meta, date_parts), L.footer, L.fonts.footer, L.fonts.footer,
                color(colors.text), color(colors.canvas), "center", canvas, "center")
        else
            canvas = panel
            panel = nil
        end

        -- 5. 16-level e-ink dithering & verified PNG export
        eink = Blitbuffer.new(width, height, Blitbuffer.TYPE_BB8)
        eink:ditherblitFrom(canvas, 0, 0, 0, 0, width, height)
        local written, detail = eink:writeToFile(tmp, "png")
        if written == false then
            error(type(detail) == "string" and detail or "Cannot write wallpaper PNG", 0)
        end
        if not Wallpaper.is_valid_png(tmp) then
            error("Incomplete or corrupted wallpaper PNG", 0)
        end
    end)

    if cover_bb then cover_bb:free() end
    if panel then panel:free() end
    if canvas then canvas:free() end
    if eink then eink:free() end
    if original then original:free() end

    if not ok then
        os.remove(tmp)
        log_warn("artistwallpaper: 壁纸合成失败", tostring(err))
        return false, tostring(err)
    end

    local renamed, rerr = os.rename(tmp, output_path)
    if not renamed then
        os.remove(tmp)
        return false, tostring(rerr or "rename_failed")
    end

    if params.display_dir and params.display_dir ~= "" then
        local pub_ok, pub_err = Wallpaper.publish_to_display(output_path, params.display_dir)
        if not pub_ok then
            log_warn("artistwallpaper: 发布屏保图失败", tostring(pub_err))
        end
    end

    log_info("artistwallpaper: 壁纸已合成", output_path, width .. "x" .. height)
    return true, output_path
end

return Wallpaper
