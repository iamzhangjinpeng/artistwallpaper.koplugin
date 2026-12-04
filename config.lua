--[[
Configuration & persistent artist store for artistwallpaper.koplugin.

Handles:
- Default plugin settings (output path, screensaver mode, lyric lines, country,
  style, contrast, pick mode, resolution, scoring weights).
- Persistence via KOReader G_reader_settings (with clean defaults).
- Atomic read/write of artists.json (stored under KOReader settings directory
  when available, falling back to plugin data/artists.json).
]]

local PLUGIN_DIR = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local Http = dofile(PLUGIN_DIR .. "api/http.lua")

local has_util, util = pcall(require, "util")
local has_ffiutil, ffiutil = pcall(require, "ffi/util")
local has_ds, DataStorage = pcall(require, "datastorage")
local has_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not has_lfs then
    has_lfs, lfs = pcall(require, "lfs")
end

local Config = {}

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
            if #out > 0 then
                p = p:gsub("^/+", "")
            end
            if i < #parts then
                p = p:gsub("/+$", "")
            end
            out[#out + 1] = p
        end
    end
    return table.concat(out, "/")
end

local function make_path(dir)
    if not dir or dir == "" then return false, "empty_path" end
    if has_util and util and util.makePath then
        local ok, err = util.makePath(dir)
        return ok ~= false, err
    end
    if has_lfs and lfs then
        local cur = dir:sub(1, 1) == "/" and "/" or ""
        for seg in dir:gmatch("[^/]+") do
            cur = cur == "" and seg or (cur == "/" and ("/" .. seg) or (cur .. "/" .. seg))
            if lfs.attributes(cur, "mode") ~= "directory" then
                local ok, err = lfs.mkdir(cur)
                if not ok and lfs.attributes(cur, "mode") ~= "directory" then
                    return false, err
                end
            end
        end
        return true
    end
    return true
end

local function file_exists(path)
    if not path or path == "" then return false end
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

Config.join_path = join_path
Config.make_path = make_path
Config.PLUGIN_DIR = PLUGIN_DIR

----------------------------------------------------------------------
-- Defaults
----------------------------------------------------------------------

local function default_output_dir()
    if has_ds and DataStorage and DataStorage.getDataDir then
        local ok, data_dir = pcall(DataStorage.getDataDir, DataStorage)
        if ok and type(data_dir) == "string" and data_dir ~= "" then
            return join_path(data_dir, "screenshots", "artistwallpaper")
        end
    end
    return "/mnt/us/koreader/screenshots/artistwallpaper"
end

local function default_artists_file()
    if has_ds and DataStorage and DataStorage.getSettingsDir then
        local ok, settings_dir = pcall(DataStorage.getSettingsDir, DataStorage)
        if ok and type(settings_dir) == "string" and settings_dir ~= "" then
            return join_path(settings_dir, "artistwallpaper", "artists.json")
        end
    end
    return join_path(PLUGIN_DIR, "data", "artists.json")
end

Config.DEFAULTS = {
    output_dir = default_output_dir(),
    overwrite_screensaver = true,
    auto_daily_update = true,
    last_auto_date = "",
    auto_preview = true,
    lyric_lines = 3,          -- 2, 3, 4, or "auto"
    lyrics_source_mode = "auto", -- "auto", "netease", "lrclib"
    country = "cn",           -- "cn", "us", "hk", "tw", "jp"
    style = "card",           -- "card", "poster", "fullscreen"
    contrast = "high",        -- "high", "classic"
    artist_pick_mode = "random", -- "random", "round_robin"
    resolution_width = 0,     -- 0 = auto detect device portrait screen
    resolution_height = 0,    -- 0 = auto detect device portrait screen
    http_timeout = 15,
    job_timeout = 50,
    track_cache_ttl = 7 * 24 * 3600,
    max_saved_wallpapers = 20,
    scoring_weights = {
        repeat_weight = 3.0,
        position_weight = 2.5,
        edge_penalty = -2.0,
        length_weight = 2.0,
        emotion_weight = 1.5,
        filler_penalty = -4.0,
        structure_weight = 1.2,
        top_candidate_pool = 3,
    },
}

Config.SUPPORTED_COUNTRIES = {
    { "cn", "中国大陆 (cn)" },
    { "us", "美国 (us)" },
    { "hk", "中国香港 (hk)" },
    { "tw", "中国台湾 (tw)" },
    { "jp", "日本 (jp)" },
}

Config.LYRIC_LINE_OPTIONS = {
    { "auto", "自动 (2~4 行)" },
    { 2, "2 行" },
    { 3, "3 行（默认）" },
    { 4, "4 行" },
}

Config.LYRICS_SOURCE_OPTIONS = {
    { "auto", "自动（中文网易云 / 外文LRCLIB）" },
    { "netease", "网易云优先（LRCLIB 兜底）" },
    { "lrclib", "LRCLIB 优先（网易云兜底）" },
}

Config.WALLPAPER_STYLES = {
    { "card", "白底圆角卡（默认）" },
    { "poster", "满版圆角卡" },
    { "fullscreen", "全屏极简" },
}

Config.CONTRAST_MODES = {
    { "high", "高对比白（默认）" },
    { "classic", "经典灰" },
}

Config.PICK_MODES = {
    { "random", "随机抽取（默认）" },
    { "round_robin", "按列表轮换" },
}

local SETTING_PREFIX = "artistwallpaper_"
Config.SETTING_SCREENSAVER_BACKUP = "artistwallpaper_screensaver_backup"

local function deep_copy(tbl)
    if type(tbl) ~= "table" then return tbl end
    local out = {}
    for k, v in pairs(tbl) do
        out[k] = deep_copy(v)
    end
    return out
end

local function get_settings_store()
    if type(G_reader_settings) == "table" and G_reader_settings.readSetting then
        return G_reader_settings
    end
    return nil
end

function Config.get(key)
    local store = get_settings_store()
    local val
    if store then
        val = store:readSetting(SETTING_PREFIX .. key)
    end
    if val == nil then
        return deep_copy(Config.DEFAULTS[key])
    end
    if key == "scoring_weights" and type(val) == "table" then
        local merged = deep_copy(Config.DEFAULTS.scoring_weights)
        for k, v in pairs(val) do
            if type(v) == "number" then merged[k] = v end
        end
        return merged
    end
    return val
end

function Config.set(key, value)
    local store = get_settings_store()
    if not store then return false end
    store:saveSetting(SETTING_PREFIX .. key, value)
    store:flush()
    return true
end

function Config.all()
    local cfg = {}
    for k in pairs(Config.DEFAULTS) do
        cfg[k] = Config.get(k)
    end
    return cfg
end

function Config.get_output_dir()
    local dir = Config.get("output_dir")
    if type(dir) ~= "string" or dir:match("^%s*$") then
        dir = Config.DEFAULTS.output_dir
    end
    return (dir:gsub("/+$", ""))
end

function Config.get_display_dir()
    return join_path(Config.get_output_dir(), "display")
end

function Config.get_cover_dir()
    return join_path(Config.get_output_dir(), "covers")
end

function Config.get_latest_wallpaper_path()
    return join_path(Config.get_display_dir(), "wallpaper.png")
end

-- Beijing time (UTC+8) compact date string "YYYYMMDD", aligned with onepage.koplugin.
function Config.beijing_today_str(now_ts)
    local t = os.date("!*t", (tonumber(now_ts) or os.time()) + 8 * 3600)
    return string.format("%04d%02d%02d", t.year, t.month, t.day)
end

-- True when the automatic daily scheduler should fetch a fresh wallpaper for today.
function Config.should_auto_update_today(last_auto_date, has_wallpaper, now_ts)
    local today = Config.beijing_today_str(now_ts)
    if not has_wallpaper then return true, today end
    return tostring(last_auto_date or "") ~= today, today
end

function Config.get_artists_path(override_path)
    if type(override_path) == "string" and override_path ~= "" then
        return override_path
    end
    return default_artists_file()
end

----------------------------------------------------------------------
-- Artists JSON persistence
----------------------------------------------------------------------

local function normalize_key(name)
    if type(name) ~= "string" then return "" end
    local s = name:gsub("\227\128\128", " "):gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
    return s:lower()
end

local function empty_store()
    return {
        version = 1,
        last_index = 0,
        artists = {},
    }
end

local function read_json_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local content = f:read("*a")
    f:close()
    if not content or content == "" then return nil end
    local data = Http.json_decode(content)
    if type(data) ~= "table" then return nil end
    return data
end

local function write_json_atomic(path, tbl)
    local dir = path:match("^(.+)/[^/]+$")
    if dir and dir ~= "" then
        local ok, err = make_path(dir)
        if not ok then return false, err or "mkdir_failed" end
    end
    -- Ensure empty artists array serializes as [] in fallback encoder
    if type(tbl.artists) == "table" and #tbl.artists == 0 then
        tbl.artists.__is_array = true
    end
    local encoded, enc_err = Http.json_encode(tbl)
    if type(tbl.artists) == "table" then
        tbl.artists.__is_array = nil
    end
    if not encoded then return false, enc_err or "encode_failed" end

    local tmp = path .. ".tmp"
    local f, err = io.open(tmp, "wb")
    if not f then return false, err or "open_failed" end
    local wok, werr = f:write(encoded)
    local cok, cerr = f:close()
    if not wok or not cok then
        os.remove(tmp)
        return false, werr or cerr or "write_failed"
    end
    local rok, rerr = os.rename(tmp, path)
    if not rok then
        os.remove(tmp)
        return false, rerr or "rename_failed"
    end
    return true
end

function Config.load_artists_store(override_path)
    local path = Config.get_artists_path(override_path)
    local data = read_json_file(path)
    if not data and not override_path then
        local seed_path = join_path(PLUGIN_DIR, "data", "artists.json")
        if seed_path ~= path and file_exists(seed_path) then
            data = read_json_file(seed_path)
        end
    end
    if type(data) ~= "table" then
        return empty_store()
    end
    if type(data.artists) ~= "table" then
        data.artists = {}
    end
    data.version = tonumber(data.version) or 1
    data.last_index = tonumber(data.last_index) or 0
    return data
end

function Config.save_artists_store(store, override_path)
    if type(store) ~= "table" then return false, "invalid_store" end
    local path = Config.get_artists_path(override_path)
    return write_json_atomic(path, store)
end

function Config.list_artists(override_path)
    local store = Config.load_artists_store(override_path)
    return store.artists
end

function Config.find_artist(store, artist_name, artist_id)
    if type(store) ~= "table" or type(store.artists) ~= "table" then return nil end
    local key = normalize_key(artist_name)
    for idx, item in ipairs(store.artists) do
        if artist_id and item.artist_id and tonumber(item.artist_id) == tonumber(artist_id) then
            return item, idx
        end
        if key ~= "" and normalize_key(item.artist_name) == key then
            return item, idx
        end
    end
    return nil
end

function Config.add_artist(record, override_path)
    if type(record) ~= "table" or type(record.artist_name) ~= "string" then
        return false, "invalid_record"
    end
    local name = record.artist_name:match("^%s*(.-)%s*$")
    if name == "" then return false, "empty_name" end

    local store = Config.load_artists_store(override_path)
    local existing = Config.find_artist(store, name, record.artist_id)
    if existing then
        return false, "already_exists", existing
    end

    local entry = {
        artist_name = name,
        query_name = record.query_name or name,
        artist_id = record.artist_id,
        country = record.country or Config.get("country"),
        added_at = record.added_at or os.time(),
        top_tracks = type(record.top_tracks) == "table" and record.top_tracks or {},
        tracks_cached_at = record.tracks_cached_at or os.time(),
    }
    store.artists[#store.artists + 1] = entry
    local ok, err = Config.save_artists_store(store, override_path)
    if not ok then return false, err end
    return true, nil, entry
end

function Config.update_artist_tracks(artist_name, artist_id, tracks, country, override_path)
    local store = Config.load_artists_store(override_path)
    local item = Config.find_artist(store, artist_name, artist_id)
    if not item then return false, "not_found" end
    if type(tracks) == "table" and #tracks > 0 then
        item.top_tracks = tracks
        item.tracks_cached_at = os.time()
    end
    if country then item.country = country end
    return Config.save_artists_store(store, override_path)
end

function Config.remove_artist(artist_name, artist_id, override_path)
    local store = Config.load_artists_store(override_path)
    local _, idx = Config.find_artist(store, artist_name, artist_id)
    if not idx then return false, "not_found" end
    table.remove(store.artists, idx)
    if store.last_index >= idx and store.last_index > 0 then
        store.last_index = store.last_index - 1
    end
    if store.last_index > #store.artists then
        store.last_index = 0
    end
    local ok, err = Config.save_artists_store(store, override_path)
    if not ok then return false, err end
    return true
end

function Config.pick_artist(mode, override_path, rng)
    local store = Config.load_artists_store(override_path)
    local list = store.artists
    if #list == 0 then return nil, "no_artists" end
    mode = mode or Config.get("artist_pick_mode") or "random"

    if mode == "round_robin" then
        local next_idx = (tonumber(store.last_index) or 0) % #list + 1
        store.last_index = next_idx
        Config.save_artists_store(store, override_path)
        return list[next_idx], nil, next_idx
    end

    local rand_fn = rng or math.random
    local idx = rand_fn(1, #list)
    if #list > 1 and idx == store.last_index and not rng then
        idx = (idx % #list) + 1
    end
    store.last_index = idx
    Config.save_artists_store(store, override_path)
    return list[idx], nil, idx
end

return Config
