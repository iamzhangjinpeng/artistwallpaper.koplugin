--[[
乐队歌词壁纸 (ArtistWallpaper) — KOReader 插件

核心功能：
- 手动添加/管理喜欢的歌手（添加时通过 iTunes Search API 校验是否存在有效单曲）；
- 随机或轮换抽取歌手及其 iTunes 热门 Top 10 单曲之一，下载高清专辑封面；
- 自动按语种选择歌词源（中文优先网易云音乐，外文优先 LRCLIB，双源自动兜底），
  基于重复度、歌曲位置、句式与长度智能筛选 2~4 行最具代表性的流行歌词；
- 参考 onepage.koplugin 管线，在本地合成适配墨水屏的 16 级灰阶抖动壁纸，
  支持即时预览与安全接管/恢复 KOReader 屏保；
- 注册 Dispatcher 动作，可绑定手势一键生成或预览壁纸。
]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager       = require("ui/uimanager")
local InfoMessage     = require("ui/widget/infomessage")
local ConfirmBox      = require("ui/widget/confirmbox")
local InputDialog     = require("ui/widget/inputdialog")
local ButtonDialog    = require("ui/widget/buttondialog")
local NetworkMgr      = require("ui/network/manager")
local logger          = require("logger")
local util            = require("util")
local ffiutil         = require("ffi/util")
local time            = require("ui/time")
local gettext         = require("gettext")

local has_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not has_lfs then
    has_lfs, lfs = pcall(require, "lfs")
end

local PLUGIN_DIR = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local Config    = dofile(PLUGIN_DIR .. "config.lua")
local Http      = dofile(PLUGIN_DIR .. "api/http.lua")
local Wallpaper = dofile(PLUGIN_DIR .. "composer/wallpaper.lua")
local Layout    = dofile(PLUGIN_DIR .. "composer/layout.lua")

local ArtistWallpaper = WidgetContainer:extend{
    name = "artistwallpaper",
    is_doc_only = false,
}

local WORKER_POLL_INTERVAL = 0.15
local UPDATE_TIMEOUT = 60
local INIT_DELAY = 8          -- 启动后首次自动检查延迟（秒）
local CHECK_INTERVAL = 5 * 60 -- 周期兜底检查（秒），唤醒跨日时立即触发
local MAX_RETRIES = 6         -- Wi-Fi 重连退避最大轮数
local RETRY_BASE = 10         -- 退避基数（秒）
local RETRY_MAX = 120         -- 单次退避上限（秒）

local active_instance = nil
local scheduler_callback = nil
local update_startup_checked = false
local update_needs_restart = false
local update_recovery_path = nil
local worker_seq = 0

----------------------------------------------------------------------
-- Helper utilities
----------------------------------------------------------------------

local function worker_now()
    return time.to_s(time.boottime_or_monotonic())
end

local function is_network_available()
    if NetworkMgr and NetworkMgr.isConnected then
        local ok, connected = pcall(NetworkMgr.isConnected, NetworkMgr)
        if ok then return connected == true end
    end
    return true
end

local function is_wifi_on()
    if NetworkMgr and NetworkMgr.isWifiOn then
        local ok, on = pcall(NetworkMgr.isWifiOn, NetworkMgr)
        if ok then return on == true end
    end
    return true
end

local function show_toast(text, timeout)
    UIManager:show(InfoMessage:new{
        text = text,
        timeout = timeout or 3,
    })
end

local function error_to_zh(reason)
    if reason == "not_found" then return gettext("未找到该歌手的有效歌曲")
    elseif reason == "timeout" then return gettext("网络请求超时，请稍后重试")
    elseif reason == "network_error" then return gettext("网络连接失败，请检查 Wi-Fi")
    elseif reason == "empty_query" then return gettext("歌手名不能为空")
    elseif reason == "already_exists" then return gettext("该歌手已在列表中")
    elseif reason == "no_artists" then return gettext("尚未添加任何歌手，请先添加歌手")
    elseif reason == "invalid_host" then return gettext("目标地址不受信任")
    elseif reason == "file_too_large" then return gettext("封面图片体积过大")
    elseif type(reason) == "string" and reason:match("^http_") then
        return gettext("接口返回异常 (HTTP ") .. reason:sub(6) .. ")"
    end
    return gettext("操作失败：") .. tostring(reason or "unknown")
end

local function label_without_hint(list, value)
    local open_tag, close_tag = "（", "）"
    for _, item in ipairs(list) do
        if item[1] == value then
            local text = item[2]
            if text:sub(-#close_tag) == close_tag then
                local last_open
                local pos = 1
                while true do
                    local found = text:find(open_tag, pos, true)
                    if not found then break end
                    last_open = found
                    pos = found + #open_tag
                end
                if last_open and last_open > 1 then
                    return text:sub(1, last_open - 1)
                end
            end
            return text
        end
    end
    return tostring(value)
end

local function file_exists(path)
    if not path or path == "" then return false end
    local f = io.open(path, "rb")
    if f then f:close(); return true end
    return false
end

local function last_render_meta_path()
    return Config.join_path(Config.get_output_dir(), "last_render.json")
end

local function save_last_render_meta(meta_tbl)
    local path = last_render_meta_path()
    util.makePath(Config.get_output_dir())
    local encoded = Http.json_encode(meta_tbl)
    if not encoded then return end
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then return end
    local wok = f:write(encoded)
    local cok = f:close()
    if wok and cok then
        os.rename(tmp, path)
    else
        os.remove(tmp)
    end
end

local function load_last_render_meta()
    local f = io.open(last_render_meta_path(), "rb")
    if not f then return nil end
    local raw = f:read("*a")
    f:close()
    if not raw or raw == "" then return nil end
    local decoded = Http.json_decode(raw)
    if type(decoded) == "table" then return decoded end
    return nil
end

-- Sweep orphaned temp files left behind by a previous process crash/power-loss.
local function cleanup_stale_temp_files()
    if not has_lfs then return end
    local out_dir = Config.get_output_dir()
    if lfs.attributes(out_dir, "mode") == "directory" then
        for name in lfs.dir(out_dir) do
            if name:match("^%.worker_.*%.json$") or name:match("%.tmp$") or name:match("^%._") then
                local p = Config.join_path(out_dir, name)
                if lfs.attributes(p, "mode") == "file" then os.remove(p) end
            end
        end
    end
    local cover_dir = Config.get_cover_dir()
    if lfs.attributes(cover_dir, "mode") == "directory" then
        for name in lfs.dir(cover_dir) do
            if name:match("^cover_%d+%.img") or name:match("%.tmp$") or name:match("^%._") then
                local p = Config.join_path(cover_dir, name)
                if lfs.attributes(p, "mode") == "file" then os.remove(p) end
            end
        end
    end
end

----------------------------------------------------------------------
-- Lifecycle & Dispatcher registration
----------------------------------------------------------------------

local function schedule_next_auto_check()
    if scheduler_callback then
        UIManager:unschedule(scheduler_callback)
        scheduler_callback = nil
    end
    local instance = active_instance
    if not instance or instance._stopped or update_needs_restart then return end

    local now = os.time()
    local delay
    for _, key in ipairs({ "_startup_at", "_retry_at", "_loop_at" }) do
        local deadline = instance[key]
        if deadline then
            local wait = deadline - now
            if not delay or wait < delay then delay = wait end
        end
    end
    if not delay then return end

    scheduler_callback = function()
        scheduler_callback = nil
        local current = active_instance
        if current and not current._stopped and not update_needs_restart then
            current:_process_scheduled_work()
        end
        schedule_next_auto_check()
    end
    UIManager:scheduleIn(math.max(0, delay), scheduler_callback)
end

function ArtistWallpaper:init()
    if active_instance and active_instance ~= self then
        active_instance:_stop_scheduler()
    end
    active_instance = self

    self._stopped = false
    self._busy = false
    self._worker = nil
    self._poll_cb = nil
    self._loading_dialog = nil
    self._update_dialog = nil
    self._last_track_id = nil
    self._last_status = nil

    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)

    -- Seed random generator once
    pcall(math.randomseed, os.time())

    if not update_startup_checked and not update_needs_restart then
        update_startup_checked = true
        pcall(cleanup_stale_temp_files)
        pcall(function()
            local Update = dofile(PLUGIN_DIR .. "update.lua")
            local paths = Update.paths(self.path or PLUGIN_DIR)
            if paths then
                Update.clean_after_start(paths, true)
            end
        end)
    end

    if not update_needs_restart then
        local now = os.time()
        self._startup_at = now + INIT_DELAY
        self._retry_at = nil
        self._retry_attempt = nil
        self._loop_at = now + CHECK_INTERVAL
        schedule_next_auto_check()
    end
end

function ArtistWallpaper:_stop_scheduler()
    self._startup_at = nil
    self._retry_at = nil
    self._retry_attempt = nil
    self._loop_at = nil
    if active_instance == self then
        active_instance = nil
        if scheduler_callback then
            UIManager:unschedule(scheduler_callback)
            scheduler_callback = nil
        end
    end
end

function ArtistWallpaper:_cancel_auto_retry()
    self._retry_at = nil
    self._retry_attempt = nil
    schedule_next_auto_check()
end

function ArtistWallpaper:_schedule_auto_retry(attempt)
    if self._stopped or active_instance ~= self or self._retry_at then return end
    attempt = tonumber(attempt) or 0
    if attempt >= MAX_RETRIES then
        logger.warn("artistwallpaper: 每日自动更新重试耗尽，等待下次周期检查")
        return
    end
    local delay = math.min(RETRY_BASE * (2 ^ attempt), RETRY_MAX)
    self._retry_at = os.time() + delay
    self._retry_attempt = attempt + 1
    schedule_next_auto_check()
end

function ArtistWallpaper:_process_scheduled_work()
    local now = os.time()
    local should_check = false
    if self._startup_at and self._startup_at <= now then
        self._startup_at = nil
        should_check = true
    end
    if self._loop_at and self._loop_at <= now then
        self._loop_at = now + CHECK_INTERVAL
        should_check = true
    end
    if self._retry_at and self._retry_at <= now then
        local attempt = self._retry_attempt or 1
        self._retry_at = nil
        self._retry_attempt = nil
        self:_check_daily_auto(attempt)
        return
    end
    if should_check then
        self:_check_daily_auto(0)
    end
end

function ArtistWallpaper:_check_daily_auto(retry_attempt)
    if self._stopped or update_needs_restart or self._busy then return end
    if Config.get("auto_daily_update") ~= true then return end

    local has_png = file_exists(Config.get_latest_wallpaper_path())
    local need_update = Config.should_auto_update_today(Config.get("last_auto_date"), has_png)
    if not need_update then
        self:_cancel_auto_retry()
        return
    end

    local artists = Config.list_artists()
    if #artists == 0 then return end

    if not is_network_available() then
        if is_wifi_on() then
            self:_schedule_auto_retry(retry_attempt or 0)
        end
        return
    end

    self:generateWallpaper(nil, {
        silent = true,
        is_auto = true,
        retry_attempt = retry_attempt or 0,
    })
end

function ArtistWallpaper:onDispatcherRegisterActions()
    local ok, Dispatcher = pcall(require, "dispatcher")
    if not ok or not Dispatcher or not Dispatcher.registerAction then return end
    Dispatcher:registerAction("artistwallpaper_generate", {
        category = "none",
        event = "ArtistWallpaperGenerate",
        title = gettext("生成乐队歌词壁纸"),
        general = true,
    })
    Dispatcher:registerAction("artistwallpaper_preview", {
        category = "none",
        event = "ArtistWallpaperPreview",
        title = gettext("预览当前乐队歌词壁纸"),
        general = true,
    })
end

function ArtistWallpaper:onArtistWallpaperGenerate()
    self:generateWallpaper()
    return true
end

function ArtistWallpaper:onArtistWallpaperPreview()
    self:previewLatestWallpaper()
    return true
end

function ArtistWallpaper:_dismiss_loading()
    if self._loading_dialog then
        UIManager:close(self._loading_dialog)
        self._loading_dialog = nil
    end
end

-- Reap a cancelled child process asynchronously so its pipe FD is closed,
-- standby lock is released, and no zombie or staging file is left behind.
local function reap_cancelled_worker(worker)
    local function poll_reap()
        if worker.reaped then return end
        if not ffiutil.isSubProcessDone(worker.pid) then
            pcall(ffiutil.terminateSubProcess, worker.pid)
            UIManager:scheduleIn(WORKER_POLL_INTERVAL, poll_reap)
            return
        end
        worker.reaped = true
        if worker.read_fd then
            pcall(ffiutil.readAllFromFD, worker.read_fd)
            worker.read_fd = nil
        end
        if worker.result_file then
            os.remove(worker.result_file)
        end
        if worker.on_cancel then
            pcall(worker.on_cancel)
        end
        UIManager:allowStandby()
    end
    pcall(ffiutil.terminateSubProcess, worker.pid)
    UIManager:scheduleIn(WORKER_POLL_INTERVAL, poll_reap)
end

function ArtistWallpaper:_cancel_worker()
    if self._poll_cb then
        UIManager:unschedule(self._poll_cb)
        self._poll_cb = nil
    end
    if self._worker and not self._worker.completed then
        local w = self._worker
        w.cancelled = true
        w.completed = true
        reap_cancelled_worker(w)
    end
    self._worker = nil
    self._busy = false
    self:_dismiss_loading()
end

function ArtistWallpaper:onCloseWidget()
    self._stopped = true
    self:_stop_scheduler()
    if self._update_dialog then
        UIManager:close(self._update_dialog)
        self._update_dialog = nil
    end
    self:_cancel_worker()
end

function ArtistWallpaper:stopPlugin()
    self._stopped = true
    self:_stop_scheduler()
    self:_cancel_worker()
    self:_restore_screensaver_settings(false)
end

function ArtistWallpaper:deletePluginSettings()
    self:_stop_scheduler()
    self:_restore_screensaver_settings(true)
    if G_reader_settings then
        for key in pairs(Config.DEFAULTS) do
            G_reader_settings:delSetting("artistwallpaper_" .. key)
        end
        G_reader_settings:delSetting(Config.SETTING_SCREENSAVER_BACKUP)
        G_reader_settings:flush()
    end
end

----------------------------------------------------------------------
-- Non-blocking subprocess runner (aligned with onepage.koplugin)
----------------------------------------------------------------------

function ArtistWallpaper:_run_async(loading_text, child_task, on_done, timeout_sec, on_cancel, silent)
    if self._busy then
        if not silent then
            show_toast(gettext("乐队歌词壁纸任务正在进行中，请稍候…"), 2)
        end
        return false
    end
    if not is_network_available() then
        if not silent then
            show_toast(gettext("当前未连接网络，请先开启 Wi-Fi 后重试"), 3)
        end
        return false
    end

    -- Pass large JSON results via a staging file rather than the pipe FD:
    -- the parent waits for child exit before reading the pipe, so writing > PIPE_BUF
    -- bytes directly to child_write_fd could deadlock on Kindle kernels.
    local out_dir = Config.get_output_dir()
    util.makePath(out_dir)
    worker_seq = worker_seq + 1
    local result_file = Config.join_path(out_dir, string.format(".worker_%d_%d.json", os.time(), worker_seq))
    os.remove(result_file)

    self._busy = true
    if loading_text then
        self._loading_dialog = InfoMessage:new{
            text = loading_text,
        }
        UIManager:show(self._loading_dialog)
    end

    local pid, read_fd
    local started, start_err = pcall(function()
        pid, read_fd = ffiutil.runInSubProcess(function(_, child_write_fd)
            local ok, res = pcall(child_task)
            local payload
            if ok and type(res) == "table" then
                payload = Http.json_encode(res)
            elseif not ok then
                logger.warn("artistwallpaper: 子进程异常", tostring(res))
                payload = Http.json_encode({ ok = false, reason = "network_error" })
            else
                payload = Http.json_encode({ ok = false, reason = tostring(res or "unknown") })
            end
            local token = "er"
            if payload then
                local f = io.open(result_file, "wb")
                if f then
                    local wok = f:write(payload)
                    local cok = f:close()
                    if wok and cok then token = "ok" end
                end
            end
            ffiutil.writeToFD(child_write_fd, token, true)
        end, true)
    end)

    if not started or not pid then
        logger.warn("artistwallpaper: 无法启动后台子进程", tostring(start_err or read_fd))
        os.remove(result_file)
        self._busy = false
        self:_dismiss_loading()
        if not silent then
            show_toast(gettext("无法启动后台网络任务，请稍后重试"), 3)
        end
        return false
    end

    local worker = {
        pid = pid,
        read_fd = read_fd,
        result_file = result_file,
        on_cancel = on_cancel,
        deadline = worker_now() + (timeout_sec or Config.get("job_timeout") or 50),
        completed = false,
        cancelled = false,
        reaped = false,
    }
    self._worker = worker
    UIManager:preventStandby()

    local function poll()
        self._poll_cb = nil
        if worker.completed or self._stopped then return end

        if not ffiutil.isSubProcessDone(worker.pid) then
            if worker_now() >= worker.deadline then
                logger.warn("artistwallpaper: 后台任务超时，终止子进程")
                pcall(ffiutil.terminateSubProcess, worker.pid)
                worker.timed_out = true
            end
            self._poll_cb = poll
            UIManager:scheduleIn(WORKER_POLL_INTERVAL, poll)
            return
        end

        worker.completed = true
        worker.reaped = true
        self._worker = nil
        self._busy = false
        UIManager:allowStandby()
        self:_dismiss_loading()

        local read_ok, token = pcall(ffiutil.readAllFromFD, worker.read_fd)
        worker.read_fd = nil

        local raw
        if not worker.timed_out and read_ok and token == "ok" then
            local f = io.open(worker.result_file, "rb")
            if f then
                raw = f:read("*a")
                f:close()
            end
        end
        os.remove(worker.result_file)

        if worker.cancelled or self._stopped then
            if worker.on_cancel then pcall(worker.on_cancel) end
            return
        end

        local parsed
        if worker.timed_out then
            parsed = { ok = false, reason = "timeout" }
        elseif type(raw) == "string" and raw ~= "" then
            parsed = Http.json_decode(raw)
        end
        if type(parsed) ~= "table" then
            parsed = { ok = false, reason = "network_error" }
        end

        local cb_ok, cb_err = pcall(on_done, parsed)
        if not cb_ok then
            logger.warn("artistwallpaper: 结果回调异常", tostring(cb_err))
            if not silent then
                show_toast(gettext("处理结果时出现异常"), 3)
            end
        end
    end

    self._poll_cb = poll
    UIManager:scheduleIn(WORKER_POLL_INTERVAL, poll)
    return true
end

----------------------------------------------------------------------
-- Screensaver backup / takeover / restore (aligned with onepage.koplugin)
----------------------------------------------------------------------

function ArtistWallpaper:_ensure_screensaver_settings(force)
    if not G_reader_settings then return false end
    if not force and not Config.get("overwrite_screensaver") then return false end

    local backup = G_reader_settings:readSetting(Config.SETTING_SCREENSAVER_BACKUP)
    if type(backup) ~= "table" or backup.version ~= 1 then
        local function snapshot(key)
            local value = G_reader_settings:readSetting(key)
            return { is_set = value ~= nil, value = value }
        end
        backup = {
            version = 1,
            type = snapshot("screensaver_type"),
            dir = snapshot("screensaver_dir"),
            stretch = snapshot("screensaver_stretch_images"),
            show_msg = snapshot("screensaver_show_message"),
        }
        G_reader_settings:saveSetting(Config.SETTING_SCREENSAVER_BACKUP, backup)
        G_reader_settings:flush()
    end

    local display_dir = Config.get_display_dir()
    util.makePath(display_dir)

    local changed = false
    if G_reader_settings:readSetting("screensaver_type") ~= "random_image" then
        G_reader_settings:saveSetting("screensaver_type", "random_image")
        changed = true
    end
    if G_reader_settings:readSetting("screensaver_dir") ~= display_dir then
        G_reader_settings:saveSetting("screensaver_dir", display_dir)
        changed = true
    end
    if not G_reader_settings:isTrue("screensaver_stretch_images") then
        G_reader_settings:saveSetting("screensaver_stretch_images", true)
        changed = true
    end
    if G_reader_settings:isTrue("screensaver_show_message") then
        G_reader_settings:saveSetting("screensaver_show_message", false)
        changed = true
    end
    if changed then
        G_reader_settings:flush()
        logger.info("artistwallpaper: 屏保设置已配置为", display_dir)
    end
    return true
end

function ArtistWallpaper:_restore_screensaver_settings(disable_flag)
    if not G_reader_settings then return end
    local backup = G_reader_settings:readSetting(Config.SETTING_SCREENSAVER_BACKUP)
    if type(backup) == "table" and backup.version == 1 then
        local function restore(key, saved)
            if type(saved) ~= "table" or not saved.is_set then
                G_reader_settings:delSetting(key)
            else
                G_reader_settings:saveSetting(key, saved.value)
            end
        end
        restore("screensaver_type", backup.type)
        restore("screensaver_dir", backup.dir)
        restore("screensaver_stretch_images", backup.stretch)
        restore("screensaver_show_message", backup.show_msg)
    end
    if disable_flag then
        Config.set("overwrite_screensaver", false)
    end
    G_reader_settings:flush()
    if backup ~= nil then
        G_reader_settings:delSetting(Config.SETTING_SCREENSAVER_BACKUP)
        G_reader_settings:flush()
    end
    logger.info("artistwallpaper: 屏保设置已恢复")
end

----------------------------------------------------------------------
-- Add & manage artists
----------------------------------------------------------------------

function ArtistWallpaper:showAddArtistDialog()
    local dialog
    dialog = InputDialog:new{
        title = gettext("添加乐队 / 歌手"),
        input = "",
        input_hint = gettext("输入乐队或歌手名称（如：声音玩具、赵雷、万能青年旅店）"),
        buttons = {
            {
                {
                    text = gettext("取消"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = gettext("校验并添加"),
                    is_enter_default = true,
                    callback = function()
                        local ok, err = pcall(function()
                            local raw_name = dialog:getInputText() or ""
                            local name = raw_name:match("^%s*(.-)%s*$") or ""
                            UIManager:close(dialog)
                            if name == "" then
                                show_toast(gettext("请输入有效的歌手名称"), 2)
                                return
                            end
                            self:_validate_and_add_artist(name)
                        end)
                        if not ok then
                            logger.err("artistwallpaper: 添加歌手异常", tostring(err))
                            show_toast(gettext("添加歌手时发生异常：") .. tostring(err), 4)
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function ArtistWallpaper:_validate_and_add_artist(artist_name)
    local store = Config.load_artists_store()
    if Config.find_artist(store, artist_name) then
        show_toast(gettext("该歌手已在列表中：") .. artist_name, 3)
        return
    end

    local default_country = Config.get("country")
    local http_timeout = Config.get("http_timeout")

    self:_run_async(
        gettext("正在通过 iTunes 校验歌手：") .. artist_name .. "…",
        function()
            local ITunes = dofile(PLUGIN_DIR .. "api/itunes.lua")
            local res = ITunes.validate_artist(artist_name, {
                country = default_country,
                timeout = http_timeout,
            })
            return res
        end,
        function(res)
            if not res.ok then
                if res.reason == "not_found" then
                    show_toast(gettext("添加失败：未找到该歌手的有效歌曲"), 4)
                else
                    show_toast(gettext("添加失败：") .. error_to_zh(res.reason), 4)
                end
                return
            end

            local added, err = Config.add_artist({
                artist_name = res.artist_name or artist_name,
                query_name = artist_name,
                artist_id = res.artist_id,
                country = res.country or default_country,
                added_at = os.time(),
                top_tracks = res.tracks or {},
                tracks_cached_at = os.time(),
            })
            if not added then
                show_toast(gettext("添加失败：") .. error_to_zh(err), 3)
                return
            end

            local display_name = res.artist_name or artist_name
            local count = tonumber(res.track_count) or #(res.tracks or {})
            show_toast(
                string.format(gettext("添加成功：%s\n已匹配 %d 首热门单曲（区服：%s）"),
                    display_name, count, tostring(res.country or default_country)),
                3
            )
        end
    )
end

function ArtistWallpaper:_show_artist_actions(artist)
    local dialog
    local track_count = type(artist.top_tracks) == "table" and #artist.top_tracks or 0
    local info = artist.artist_name
    if artist.country and artist.country ~= "" then
        info = info .. " (" .. artist.country .. ")"
    end
    if track_count > 0 then
        info = info .. string.format(gettext(" · 已缓存 %d 首热门曲"), track_count)
    end

    dialog = ButtonDialog:new{
        title = info,
        buttons = {
            {
                {
                    text = gettext("为该歌手生成壁纸"),
                    callback = function()
                        UIManager:close(dialog)
                        self:generateWallpaper(artist)
                    end,
                },
            },
            {
                {
                    text = gettext("删除该歌手"),
                    callback = function()
                        UIManager:close(dialog)
                        UIManager:show(ConfirmBox:new{
                            text = string.format(gettext("确定要删除歌手「%s」吗？"), artist.artist_name),
                            ok_text = gettext("删除"),
                            ok_callback = function()
                                local removed, err = Config.remove_artist(artist.artist_name, artist.artist_id)
                                if removed then
                                    show_toast(gettext("已删除歌手：") .. artist.artist_name, 2)
                                else
                                    show_toast(gettext("删除失败：") .. error_to_zh(err), 3)
                                end
                            end,
                        })
                    end,
                },
            },
            {
                {
                    text = gettext("取消"),
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

----------------------------------------------------------------------
-- Generate, render, preview, and apply wallpaper
----------------------------------------------------------------------

function ArtistWallpaper:generateWallpaper(specific_artist, opts)
    opts = opts or {}
    local silent = opts.silent == true
    local is_auto = opts.is_auto == true
    local retry_attempt = tonumber(opts.retry_attempt) or 0

    if not is_auto then
        self:_cancel_auto_retry()
    end

    -- Check busy/network BEFORE Config.pick_artist() so a rejected tap never
    -- advances the round-robin index in artists.json.
    if self._busy then
        if not silent then
            show_toast(gettext("乐队歌词壁纸任务正在进行中，请稍候…"), 2)
        end
        return
    end
    if not is_network_available() then
        if not silent then
            show_toast(gettext("当前未连接网络，请先开启 Wi-Fi 后重试"), 3)
        end
        return
    end

    local artist = specific_artist
    if not artist then
        local picked = Config.pick_artist()
        if not picked then
            if not silent then
                UIManager:show(ConfirmBox:new{
                    text = gettext("尚未添加任何乐队/歌手，是否现在添加？"),
                    ok_text = gettext("去添加"),
                    ok_callback = function()
                        self:showAddArtistDialog()
                    end,
                })
            end
            return
        end
        artist = picked
    end

    local output_dir = Config.get_output_dir()
    local cover_dir = Config.get_cover_dir()
    util.makePath(output_dir)
    util.makePath(cover_dir)

    -- Always honor user's default storefront (e.g. cn) first so previously hk-cached
    -- artists automatically upgrade to Simplified Chinese cn tracks when available.
    local default_country = Config.get("country") or artist.country
    local http_timeout = Config.get("http_timeout")
    local lyric_lines = Config.get("lyric_lines")
    local lyrics_source_mode = Config.get("lyrics_source_mode")
    local scoring_weights = Config.get("scoring_weights")
    local cache_ttl = Config.get("track_cache_ttl") or (7 * 24 * 3600)
    local exclude_track_id = self._last_track_id

    local now = os.time()
    local seed_salt = worker_seq + 1
    local cover_path = Config.join_path(cover_dir, string.format("cover_%d_%d.img", now, seed_salt))

    self:_run_async(
        silent and nil or string.format(gettext("正在为「%s」抽取热门单曲与精选歌词…"), artist.artist_name),
        function()
            math.randomseed(os.time() + seed_salt * 131 + (tonumber(artist.artist_id) or 0) % 997)
            local ITunes = dofile(PLUGIN_DIR .. "api/itunes.lua")
            local Lyrics = dofile(PLUGIN_DIR .. "api/lyrics.lua")

            -- Step 1: Fetch fresh Top 10 tracks from iTunes (fall back to recent cache on transient failure)
            local tracks, refreshed_country
            local search_res, search_err = ITunes.search_tracks(artist.artist_name, {
                country = default_country,
                artist_id = artist.artist_id,
                timeout = http_timeout,
            })
            if search_res and type(search_res.tracks) == "table" and #search_res.tracks > 0 then
                tracks = search_res.tracks
                refreshed_country = search_res.country
            elseif type(artist.top_tracks) == "table" and #artist.top_tracks > 0
                and (now - (tonumber(artist.tracks_cached_at) or 0)) <= cache_ttl then
                tracks = artist.top_tracks
                refreshed_country = artist.country
            else
                return { ok = false, reason = search_err or "not_found" }
            end

            -- Step 2: Randomly select 1 track from Top 10
            local track = ITunes.pick_random_track(tracks, exclude_track_id)
            if not track then
                return { ok = false, reason = "not_found" }
            end

            -- Step 3: Download HD album cover (1200 -> 600 -> 100 fallback)
            local cover_ok, cover_info = ITunes.download_artwork(track.artwork_url_100, cover_path, {
                timeout = http_timeout,
            })

            -- Step 4: Fetch & score lyrics (auto language-aware or user-selected source priority)
            local lyrics_res, lyrics_err = Lyrics.fetch_and_select(track, {
                preferred_lines = lyric_lines,
                source_mode = lyrics_source_mode,
                weights = scoring_weights,
                timeout = http_timeout,
            })

            return {
                ok = true,
                artist_name = artist.artist_name,
                artist_id = artist.artist_id,
                refreshed_tracks = search_res and tracks or nil,
                refreshed_country = refreshed_country,
                track = track,
                cover_path = cover_ok and cover_path or nil,
                cover_error = not cover_ok and tostring(cover_info or "") or nil,
                lyrics_text = lyrics_res and lyrics_res.text or "",
                lyrics_source = lyrics_res and lyrics_res.source or nil,
                lyrics_error = not lyrics_res and tostring(lyrics_err or "") or nil,
            }
        end,
        function(res)
            if not res.ok then
                os.remove(cover_path)
                self._last_status = res.reason
                if is_auto then
                    logger.warn("artistwallpaper: 每日自动更新失败", tostring(res.reason))
                    self:_schedule_auto_retry(retry_attempt)
                elseif not silent then
                    show_toast(gettext("生成失败：") .. error_to_zh(res.reason), 4)
                end
                return
            end

            if res.refreshed_tracks then
                Config.update_artist_tracks(res.artist_name, res.artist_id, res.refreshed_tracks, res.refreshed_country)
            end

            local track = res.track or {}
            self._last_track_id = track.track_id

            -- Keep a single stable cover file for offline style/contrast re-render
            local latest_cover = Config.join_path(cover_dir, "latest_cover.img")
            if res.cover_path and file_exists(res.cover_path) then
                os.remove(latest_cover)
                if os.rename(res.cover_path, latest_cover) then
                    res.cover_path = latest_cover
                end
            end

            local meta = {
                artist_name = track.artist_name or res.artist_name or "",
                track_name = track.track_name or "",
                collection_name = track.collection_name or "",
            }
            local gen_ts = os.time()
            local archive_path = Config.join_path(output_dir, string.format("artist_%d.png", gen_ts))
            local display_dir = Config.get_display_dir()

            local ok, composed_or_err = Wallpaper.compose({
                cover_path = res.cover_path,
                lyrics_text = res.lyrics_text,
                meta = meta,
                output_path = archive_path,
                display_dir = display_dir,
                width = Config.get("resolution_width"),
                height = Config.get("resolution_height"),
                style = Config.get("style"),
                contrast = Config.get("contrast"),
                timestamp = gen_ts,
            })

            if not ok then
                self._last_status = "render_failed:" .. tostring(composed_or_err)
                if is_auto then
                    logger.warn("artistwallpaper: 每日自动合成失败", tostring(composed_or_err))
                elseif not silent then
                    show_toast(gettext("壁纸合成失败：") .. tostring(composed_or_err), 4)
                end
                return
            end

            Wallpaper.prune_archive(output_dir, Config.get("max_saved_wallpapers"))
            save_last_render_meta({
                cover_path = res.cover_path or "",
                lyrics_text = res.lyrics_text or "",
                lyrics_source = res.lyrics_source or "",
                meta = meta,
                output_path = archive_path,
                generated_at = gen_ts,
            })

            local applied_screensaver = false
            if Config.get("overwrite_screensaver") then
                applied_screensaver = self:_ensure_screensaver_settings(false)
            end

            -- Mark today as updated so the daily scheduler won't overwrite a fresh render
            Config.set("last_auto_date", Config.beijing_today_str(gen_ts))
            self:_cancel_auto_retry()

            self._last_status = "ok"
            local title_line = Layout.attribution_text(meta)
            if silent then
                logger.info("artistwallpaper: 今日自动壁纸已更新", title_line)
                return
            end

            local status_suffix = applied_screensaver and gettext("（已设为屏保）") or gettext("（已保存）")
            if not res.lyrics_text or res.lyrics_text == "" then
                status_suffix = status_suffix .. gettext(" · 未匹配到歌词，已使用封面版式")
            end

            if Config.get("auto_preview") then
                self:_open_image_preview(Config.get_latest_wallpaper_path(), title_line .. " " .. status_suffix)
            else
                local msg = title_line .. status_suffix
                if res.lyrics_text and res.lyrics_text ~= "" then
                    msg = msg .. "\n\n" .. res.lyrics_text
                end
                show_toast(msg, 4)
            end
        end,
        nil,
        function()
            os.remove(cover_path)
            os.remove(cover_path .. ".tmp")
        end,
        silent
    )
end

-- Offline re-render when user switches wallpaper style or contrast palette.
function ArtistWallpaper:_rerender_latest_offline()
    local saved = load_last_render_meta()
    if not saved or type(saved.meta) ~= "table" then return false end
    local cover = (type(saved.cover_path) == "string" and file_exists(saved.cover_path))
        and saved.cover_path or nil
    local archive_path = saved.output_path
    if type(archive_path) ~= "string" or archive_path == "" then
        archive_path = Config.join_path(Config.get_output_dir(), string.format("artist_%d.png", os.time()))
    end
    local ok = Wallpaper.compose({
        cover_path = cover,
        lyrics_text = saved.lyrics_text or "",
        meta = saved.meta,
        output_path = archive_path,
        display_dir = Config.get_display_dir(),
        width = Config.get("resolution_width"),
        height = Config.get("resolution_height"),
        style = Config.get("style"),
        contrast = Config.get("contrast"),
        timestamp = saved.generated_at or os.time(),
    })
    return ok == true
end

function ArtistWallpaper:_open_image_preview(png_path, title_text)
    if not file_exists(png_path) then
        show_toast(gettext("尚未生成任何壁纸，请先生成一张"), 3)
        return
    end
    local ok, ImageViewer = pcall(require, "ui/widget/imageviewer")
    local rok, RenderImage = pcall(require, "ui/renderimage")
    if not ok or not ImageViewer or not rok or not RenderImage then
        show_toast(gettext("壁纸已保存至：") .. png_path, 4)
        return
    end
    local img
    local shown, err = pcall(function()
        img = RenderImage:renderImageFile(png_path, false)
        if not img then error("cannot decode wallpaper PNG") end
        local viewer = ImageViewer:new{
            image = img,
            image_disposable = true,
            title_text = title_text or gettext("乐队歌词壁纸预览"),
            with_title_bar = true,
            fullscreen = true,
        }
        img = nil -- ownership transferred to ImageViewer
        UIManager:show(viewer)
    end)
    if img then img:free() end
    if not shown then
        logger.warn("artistwallpaper: 预览打开失败", tostring(err))
        show_toast(gettext("无法打开图片预览，壁纸已保存至：") .. png_path, 4)
    end
end

function ArtistWallpaper:previewLatestWallpaper()
    local png = Config.get_latest_wallpaper_path()
    local saved = load_last_render_meta()
    local title = saved and saved.meta and Layout.attribution_text(saved.meta) or gettext("乐队歌词壁纸")
    self:_open_image_preview(png, title)
end

----------------------------------------------------------------------
-- Manual plugin self-update (aligned with onepage.koplugin)
----------------------------------------------------------------------

local function show_update_restart(message)
    if update_needs_restart == "restore_error" then
        UIManager:show(InfoMessage:new{
            text = gettext("旧版自动恢复失败，请通过 USB 将备份目录改回 artistwallpaper.koplugin：\n")
                .. tostring(update_recovery_path or ""),
        })
    elseif update_needs_restart == "sync_error" then
        UIManager:askForRestart(gettext("新版文件已替换，但磁盘写入未能确认。旧版备份已保留，请重启 KOReader 后检查。"))
    else
        UIManager:askForRestart(message or gettext("乐队歌词壁纸已安装新版，重启 KOReader 后生效。"))
    end
end

local function update_error_zh(status)
    if status == "missing_asset" then return gettext("正式版缺少安装 ZIP")
    elseif status == "bad_release" then return gettext("无法验证发布信息")
    elseif status == "redirect_error" then return gettext("下载跳转地址不受信任")
    elseif status == "too_large" then return gettext("更新数据超过大小上限")
    elseif status == "bad_digest" then return gettext("安装包 SHA-256 校验失败")
    elseif status == "bad_zip" then return gettext("安装包内容无效或损坏")
    elseif status == "write_error" then return gettext("无法写入更新文件")
    elseif status == "backup_pending" then return gettext("旧版备份仍在，请先确认当前版本运行正常，重启后再试。")
    elseif status == "install_error" then return gettext("替换失败，旧版已保留")
    end
    return error_to_zh(status)
end

function ArtistWallpaper:_plugin_version()
    if type(self.version) == "string" and self.version ~= "" then
        return self.version
    end
    local ok, meta = pcall(dofile, PLUGIN_DIR .. "_meta.lua")
    if ok and type(meta) == "table" and type(meta.version) == "string" then
        return meta.version
    end
    return nil
end

function ArtistWallpaper:_install_plugin_update(Update, paths, release)
    if self._stopped or update_needs_restart then return end
    if self._busy then
        show_toast(gettext("乐队歌词壁纸任务正在进行中，请稍候…"), 2)
        return
    end
    if not is_network_available() then
        show_toast(gettext("当前未连接网络，请先开启 Wi-Fi 后重试"), 3)
        return
    end
    local stage, err = Update.make_stage(paths)
    if not stage then
        show_toast(gettext("安装失败：") .. update_error_zh(err), 4)
        return
    end
    local started = self:_run_async(
        gettext("正在后台下载并校验插件更新…"),
        function()
            local Upd = dofile(PLUGIN_DIR .. "update.lua")
            local st = Upd.prepare(stage, release)
            return { ok = (st == "prepared"), status = st }
        end,
        function(res)
            local status = res.status or res.reason or "network_error"
            if status == "prepared" then
                status = Update.install(paths, stage)
                if status == "installed" or status == "restore_error" or status == "sync_error" then
                    update_needs_restart = status
                end
                if status == "restore_error" then
                    update_recovery_path = paths.backup
                end
            end
            Update.remove_stage(paths, stage)

            if status == "installed" then
                logger.info("artistwallpaper: 插件已更新到", release.version)
                show_update_restart(gettext("乐队歌词壁纸已安装 ") .. release.version .. gettext("，重启 KOReader 后生效。"))
            elseif update_needs_restart then
                show_update_restart()
            else
                logger.warn("artistwallpaper: 插件更新失败", tostring(status))
                show_toast(gettext("安装失败：") .. update_error_zh(status), 4)
            end
        end,
        UPDATE_TIMEOUT,
        function()
            Update.remove_stage(paths, stage)
        end
    )
    if not started then
        Update.remove_stage(paths, stage)
    end
end

function ArtistWallpaper:checkPluginUpdate()
    if self._stopped then return end
    if update_needs_restart then
        show_update_restart()
        return
    end
    if self._update_dialog then
        show_toast(gettext("插件更新确认窗口已打开"), 2)
        return
    end

    local loaded, Update = pcall(dofile, PLUGIN_DIR .. "update.lua")
    if not loaded or type(Update) ~= "table" then
        logger.warn("artistwallpaper: 无法加载更新模块", tostring(Update))
        show_toast(gettext("无法加载更新模块"), 3)
        return
    end
    local paths = Update.paths(self.path or PLUGIN_DIR)
    local current_version = self:_plugin_version()
    if not paths or not current_version then
        show_toast(gettext("无法确定插件的安装目录或版本"), 3)
        return
    end

    self:_run_async(
        gettext("正在检查插件更新…"),
        function()
            local Upd = dofile(PLUGIN_DIR .. "update.lua")
            local st = Upd.check(current_version)
            return { ok = true, status = st }
        end,
        function(res)
            local status = res.status or res.reason or "network_error"
            local release = Update.parse_result(status)
            if release then
                logger.info("artistwallpaper: 发现新版本", release.version, "当前", current_version)
                local text = gettext("发现乐队歌词壁纸新版本 ") .. release.version
                    .. "\n" .. gettext("当前版本 ") .. current_version
                if release.notes ~= "" then
                    text = text .. "\n\n" .. release.notes
                end
                self._update_dialog = ConfirmBox:new{
                    text = text,
                    ok_text = gettext("下载安装"),
                    ok_callback = function()
                        self._update_dialog = nil
                        self:_install_plugin_update(Update, paths, release)
                    end,
                    cancel_callback = function()
                        self._update_dialog = nil
                    end,
                }
                UIManager:show(self._update_dialog)
            elseif status == "current" then
                show_toast(gettext("乐队歌词壁纸已是最新版 v") .. current_version, 3)
            else
                logger.warn("artistwallpaper: 检查更新失败", tostring(status))
                show_toast(gettext("检查更新失败：") .. update_error_zh(status), 4)
            end
        end,
        UPDATE_TIMEOUT
    )
end

----------------------------------------------------------------------
-- Settings dialogs & diagnostics
----------------------------------------------------------------------

function ArtistWallpaper:_edit_output_dir()
    local current = Config.get_output_dir()
    local dialog
    dialog = InputDialog:new{
        title = gettext("壁纸输出路径"),
        input = current,
        input_hint = "/mnt/us/koreader/screenshots/artistwallpaper",
        buttons = {
            {
                {
                    text = gettext("取消"),
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = gettext("恢复默认"),
                    callback = function()
                        UIManager:close(dialog)
                        Config.set("output_dir", Config.DEFAULTS.output_dir)
                        if Config.get("overwrite_screensaver") then
                            self:_ensure_screensaver_settings(false)
                        end
                        show_toast(gettext("已恢复默认路径：\n") .. Config.DEFAULTS.output_dir, 3)
                    end,
                },
                {
                    text = gettext("保存"),
                    is_enter_default = true,
                    callback = function()
                        local val = (dialog:getInputText() or ""):match("^%s*(.-)%s*$") or ""
                        UIManager:close(dialog)
                        if val == "" then
                            show_toast(gettext("路径不能为空"), 2)
                            return
                        end
                        local made, merr = util.makePath(val)
                        if made == false then
                            show_toast(gettext("无法创建目录：") .. tostring(merr or val), 3)
                            return
                        end
                        Config.set("output_dir", val)
                        if Config.get("overwrite_screensaver") then
                            self:_ensure_screensaver_settings(false)
                        end
                        show_toast(gettext("壁纸输出路径已更新：\n") .. val, 3)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function ArtistWallpaper:_diagnostics_text()
    local artists = Config.list_artists()
    local saved = load_last_render_meta()
    local latest_png = Config.get_latest_wallpaper_path()
    local need_today, today_str = Config.should_auto_update_today(
        Config.get("last_auto_date"), file_exists(latest_png)
    )
    local lines = {
        gettext("当前版本：v") .. tostring(self:_plugin_version() or "unknown"),
        gettext("已添加乐队/歌手数：") .. tostring(#artists),
        gettext("输出目录：") .. Config.get_output_dir(),
        gettext("每天自动换一张：") .. (Config.get("auto_daily_update") and gettext("开") or gettext("关")),
        gettext("今日更新状态：") .. (need_today and (gettext("待更新 (") .. today_str .. ")") or (gettext("已更新 (") .. today_str .. ")")),
        gettext("自动覆盖屏保：") .. (Config.get("overwrite_screensaver") and gettext("开") or gettext("关")),
        gettext("壁纸样式：") .. label_without_hint(Config.WALLPAPER_STYLES, Config.get("style"))
            .. " / " .. label_without_hint(Config.CONTRAST_MODES, Config.get("contrast")),
        gettext("歌词行数偏好：") .. label_without_hint(Config.LYRIC_LINE_OPTIONS, Config.get("lyric_lines")),
        gettext("歌词源策略：") .. label_without_hint(Config.LYRICS_SOURCE_OPTIONS, Config.get("lyrics_source_mode")),
        gettext("默认区服：") .. tostring(Config.get("country")),
        gettext("抽取方式：") .. label_without_hint(Config.PICK_MODES, Config.get("artist_pick_mode")),
        gettext("网络状态：") .. (is_network_available() and gettext("已连接") or gettext("未连接")),
        gettext("最近状态：") .. tostring(self._last_status or "-"),
    }
    local attrs = has_lfs and lfs.attributes(latest_png)
    if attrs and attrs.mode == "file" then
        lines[#lines + 1] = gettext("当前屏保图：") .. tostring(math.floor(attrs.size / 1024)) .. " KB"
    else
        lines[#lines + 1] = gettext("当前屏保图：未生成")
    end
    if saved and saved.meta then
        lines[#lines + 1] = gettext("最近歌曲：") .. Layout.attribution_text(saved.meta)
        if saved.lyrics_source and saved.lyrics_source ~= "" then
            lines[#lines + 1] = gettext("最近歌词源：") .. tostring(saved.lyrics_source)
        end
    end
    if G_reader_settings then
        lines[#lines + 1] = gettext("KOReader 屏保类型：") .. tostring(G_reader_settings:readSetting("screensaver_type"))
        lines[#lines + 1] = gettext("KOReader 屏保目录：") .. tostring(G_reader_settings:readSetting("screensaver_dir"))
    end
    return table.concat(lines, "\n")
end

----------------------------------------------------------------------
-- Main menu construction
----------------------------------------------------------------------

function ArtistWallpaper:_build_artists_submenu()
    local artists = Config.list_artists()
    if #artists == 0 then
        return {
            {
                text = gettext("暂无已添加乐队 / 歌手（点击添加）"),
                callback = function()
                    self:showAddArtistDialog()
                end,
            },
        }
    end
    local items = {}
    for _, artist in ipairs(artists) do
        local label = artist.artist_name
        if artist.country and artist.country ~= "" then
            label = label .. " [" .. artist.country .. "]"
        end
        items[#items + 1] = {
            text = label,
            keep_menu_open = false,
            callback = function()
                self:_show_artist_actions(artist)
            end,
        }
    end
    return items
end

function ArtistWallpaper:_build_choice_submenu(options, config_key, rerender_offline)
    local items = {}
    for _, opt in ipairs(options) do
        local val, label = opt[1], opt[2]
        items[#items + 1] = {
            text = label,
            checked_func = function() return Config.get(config_key) == val end,
            callback = function()
                if Config.get(config_key) == val then return end
                Config.set(config_key, val)
                if rerender_offline and self:_rerender_latest_offline() then
                    show_toast(gettext("已切换并重绘：") .. label_without_hint(options, val), 2)
                else
                    show_toast(gettext("已切换为：") .. label_without_hint(options, val), 2)
                end
            end,
        }
    end
    return items
end

function ArtistWallpaper:addToMainMenu(menu_items)
    menu_items.artistwallpaper = {
        text = gettext("乐队歌词壁纸"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = gettext("自动配置屏保"),
                checked_func = function()
                    return Config.get("overwrite_screensaver") == true
                end,
                callback = function()
                    local enabled = not (Config.get("overwrite_screensaver") == true)
                    if enabled then
                        self:_ensure_screensaver_settings(true)
                        Config.set("overwrite_screensaver", true)
                        show_toast(gettext("已启用自动配置屏保"), 3)
                    else
                        self:_restore_screensaver_settings(true)
                        show_toast(gettext("已停用，屏保设置已恢复"), 3)
                    end
                end,
            },
            {
                text = gettext("生成一张乐队歌词壁纸"),
                callback = function()
                    self:generateWallpaper()
                end,
            },
            {
                text = gettext("添加乐队 / 歌手"),
                callback = function()
                    self:showAddArtistDialog()
                end,
            },
            {
                text = gettext("管理已添加乐队 / 歌手"),
                sub_item_table_func = function()
                    return self:_build_artists_submenu()
                end,
            },
            {
                text = gettext("预览最近生成的壁纸"),
                callback = function()
                    self:previewLatestWallpaper()
                end,
            },
            {
                text_func = function()
                    local ver = self:_plugin_version()
                    if ver and ver ~= "" then
                        return gettext("检查插件更新 (v") .. ver .. ")"
                    end
                    return gettext("检查插件更新")
                end,
                callback = function()
                    self:checkPluginUpdate()
                end,
            },
            {
                text = gettext("设置"),
                sub_item_table = {
                    {
                        text = gettext("每天自动换一张"),
                        checked_func = function()
                            return Config.get("auto_daily_update") == true
                        end,
                        callback = function()
                            local next_val = not (Config.get("auto_daily_update") == true)
                            Config.set("auto_daily_update", next_val)
                            if next_val then
                                show_toast(gettext("已开启每天自动换一张（按北京时间跨日更新）"), 3)
                                self:_check_daily_auto(0)
                            else
                                self:_cancel_auto_retry()
                                show_toast(gettext("已关闭每日自动更新，仍可手动生成"), 2)
                            end
                        end,
                    },
                    {
                        text = gettext("生成后自动预览"),
                        checked_func = function()
                            return Config.get("auto_preview") == true
                        end,
                        callback = function()
                            local next_val = not (Config.get("auto_preview") == true)
                            Config.set("auto_preview", next_val)
                            show_toast(next_val and gettext("已开启自动预览") or gettext("已关闭自动预览"), 2)
                        end,
                    },
                    {
                        text = gettext("壁纸输出路径"),
                        callback = function()
                            self:_edit_output_dir()
                        end,
                    },
                    {
                        text = gettext("歌词行数偏好"),
                        sub_item_table = self:_build_choice_submenu(Config.LYRIC_LINE_OPTIONS, "lyric_lines", false),
                    },
                    {
                        text = gettext("歌词源策略"),
                        sub_item_table = self:_build_choice_submenu(Config.LYRICS_SOURCE_OPTIONS, "lyrics_source_mode", false),
                    },
                    {
                        text = gettext("默认区服"),
                        sub_item_table = self:_build_choice_submenu(Config.SUPPORTED_COUNTRIES, "country", false),
                    },
                    {
                        text = gettext("壁纸样式"),
                        sub_item_table = self:_build_choice_submenu(Config.WALLPAPER_STYLES, "style", true),
                    },
                    {
                        text = gettext("配色对比度"),
                        sub_item_table = self:_build_choice_submenu(Config.CONTRAST_MODES, "contrast", true),
                    },
                    {
                        text = gettext("抽取方式"),
                        sub_item_table = self:_build_choice_submenu(Config.PICK_MODES, "artist_pick_mode", false),
                    },
                    {
                        text = gettext("诊断信息"),
                        callback = function()
                            UIManager:show(InfoMessage:new{
                                text = self:_diagnostics_text(),
                                timeout = 12,
                            })
                        end,
                    },
                },
            },
        },
    }
    return menu_items
end

return ArtistWallpaper
