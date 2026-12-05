--[[
Offline LuaJIT / Lua 5.1 unit test suite for artistwallpaper.koplugin.
Run with:
    luajit tests/run_tests.lua
]]

local ROOT = (debug.getinfo(1, "S").source:match("^@(.*/)") or "./") .. "../"

local passed, failed = 0, 0

local function assert_eq(actual, expected, msg)
    if actual ~= expected then
        error(string.format("%s: expected %s, got %s", msg or "assert_eq", tostring(expected), tostring(actual)), 2)
    end
end

local function assert_true(cond, msg)
    if not cond then
        error(msg or "expected true", 2)
    end
end

local function assert_false(cond, msg)
    if cond then
        error(msg or "expected false", 2)
    end
end

local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
        print("  [PASS] " .. name)
    else
        failed = failed + 1
        print("  [FAIL] " .. name .. "\n         " .. tostring(err))
    end
end

local Http   = dofile(ROOT .. "api/http.lua")
local Config = dofile(ROOT .. "config.lua")
local ITunes = dofile(ROOT .. "api/itunes.lua")
local Lyrics = dofile(ROOT .. "api/lyrics.lua")
local Layout = dofile(ROOT .. "composer/layout.lua")
local Update = dofile(ROOT .. "update.lua")

print("=== 1. Syntax checks ===")
local lua_files = {
    "_meta.lua",
    "main.lua",
    "config.lua",
    "update.lua",
    "api/http.lua",
    "api/itunes.lua",
    "api/lyrics.lua",
    "composer/layout.lua",
    "composer/wallpaper.lua",
}
for _, rel in ipairs(lua_files) do
    test("syntax: " .. rel, function()
        local chunk, err = loadfile(ROOT .. rel)
        assert_true(chunk ~= nil, "compile error: " .. tostring(err))
    end)
end

test("no plugin file calls nonexistent util.joinPath (KOReader puts joinPath on ffi/util)", function()
    for _, rel in ipairs(lua_files) do
        local f = io.open(ROOT .. rel, "rb")
        local src = f and f:read("*a") or ""
        if f then f:close() end
        assert_false(src:find("%f[%w_]util%.joinPath") ~= nil, rel .. " must not call util.joinPath")
    end
end)

test("main.lua uses gettext instead of _ so for-loop _ never shadows gettext", function()
    local f = io.open(ROOT .. "main.lua", "rb")
    local src = f and f:read("*a") or ""
    if f then f:close() end
    assert_false(src:find("local%s+_%s*=%s*require") ~= nil, "main.lua must bind gettext to `gettext`, not `_`")
    assert_false(src:find("%f[%w_]_%(") ~= nil, "main.lua must not call _(...)")
end)

test("no plugin file puts non-ASCII UTF-8 bytes inside Lua [...] pattern classes", function()
    local methods = { "find", "match", "gmatch", "gsub" }
    for _, rel in ipairs(lua_files) do
        local f = io.open(ROOT .. rel, "rb")
        local src = f and f:read("*a") or ""
        if f then f:close() end
        for _, method in ipairs(methods) do
            for _, pat in src:gmatch(":" .. method .. "%s*%((['\"])(.-)%1") do
                for cls in pat:gmatch("%[([^%]]+)%]") do
                    for i = 1, #cls do
                        assert_true(cls:byte(i) < 0x80,
                            rel .. " has non-ASCII byte in Lua pattern class [" .. cls .. "]")
                    end
                end
            end
        end
    end
end)

print("=== 2. HTTP & JSON helpers ===")
test("url_encode encodes UTF-8 Chinese and spaces", function()
    assert_eq(Http.url_encode("周杰伦"), "%E5%91%A8%E6%9D%B0%E4%BC%A6")
    assert_eq(Http.url_encode("Taylor Swift"), "Taylor%20Swift")
end)

test("host extraction and whitelist checks", function()
    assert_eq(Http.extract_host("https://is1-ssl.mzstatic.com/a/b.jpg"), "is1-ssl.mzstatic.com")
    assert_eq(Http.extract_host("https://user@evil.com/a"), nil)
    assert_true(Http.host_matches("is1-ssl.mzstatic.com", ITunes.ALLOWED_ARTWORK_HOSTS))
    assert_false(Http.host_matches("mzstatic.com.evil.example", ITunes.ALLOWED_ARTWORK_HOSTS))
end)

test("redirect resolution handles absolute and relative targets", function()
    assert_eq(Http.resolve_redirect("https://a.com/x/y", "//b.com/z"), "https://b.com/z")
    assert_eq(Http.resolve_redirect("https://a.com/x/y", "/new"), "https://a.com/new")
    assert_eq(Http.resolve_redirect("https://a.com/x/y", "https://c.com/ok"), "https://c.com/ok")
end)

test("JSON encode/decode roundtrip with UTF-8 and nested structures", function()
    local payload = {
        version = 1,
        artist = "周杰伦",
        quote = "故事的小黄花\n从出生那年就飘着",
        flag = true,
        items = { { id = 10, name = "晴天" }, { id = 20, name = "七里香" } },
    }
    local encoded = Http.json_encode(payload)
    local decoded, err = Http.json_decode(encoded)
    assert_true(decoded ~= nil, "decode failed: " .. tostring(err))
    assert_eq(decoded.artist, "周杰伦")
    assert_eq(decoded.quote, payload.quote)
    assert_eq(decoded.flag, true)
    assert_eq(#decoded.items, 2)
    assert_eq(decoded.items[2].name, "七里香")
end)

test("JSON decode handles \\uXXXX unicode escapes", function()
    local decoded = Http.json_decode('{"text":"\\u6674\\u5929"}')
    assert_eq(decoded.text, "晴天")
end)

print("=== 3. Config & artists.json persistence ===")
test("artists.json CRUD and random/round_robin picking", function()
    local tmp_path = "/tmp/test_artistwallpaper_artists_" .. tostring(os.time()) .. ".json"
    os.remove(tmp_path)

    local ok1, err1 = Config.add_artist({
        artist_name = "周杰伦",
        artist_id = 300117743,
        country = "cn",
        top_tracks = { { track_id = 1, track_name = "晴天" } },
    }, tmp_path)
    assert_true(ok1, tostring(err1))

    local dup, dup_err = Config.add_artist({ artist_name = "周杰伦", artist_id = 300117743 }, tmp_path)
    assert_false(dup)
    assert_eq(dup_err, "already_exists")

    local ok2 = Config.add_artist({ artist_name = "陈奕迅", artist_id = 472719 }, tmp_path)
    assert_true(ok2)

    local list = Config.list_artists(tmp_path)
    assert_eq(#list, 2)

    local p1 = Config.pick_artist("round_robin", tmp_path)
    local p2 = Config.pick_artist("round_robin", tmp_path)
    local p3 = Config.pick_artist("round_robin", tmp_path)
    assert_eq(p1.artist_name, "周杰伦")
    assert_eq(p2.artist_name, "陈奕迅")
    assert_eq(p3.artist_name, "周杰伦")

    local removed = Config.remove_artist("周杰伦", nil, tmp_path)
    assert_true(removed)
    assert_eq(#Config.list_artists(tmp_path), 1)
    os.remove(tmp_path)
end)

test("beijing_today_str and should_auto_update_today handle UTC+8 midnight rollover", function()
    -- 2026-12-03 15:59:59 UTC == 2026-12-03 23:59:59 Beijing time
    local before_midnight = 1796313599
    -- 2026-12-03 16:00:00 UTC == 2026-12-04 00:00:00 Beijing time
    local after_midnight = 1796313600

    assert_eq(Config.beijing_today_str(before_midnight), "20261203")
    assert_eq(Config.beijing_today_str(after_midnight), "20261204")

    local need1, d1 = Config.should_auto_update_today("20261203", true, before_midnight)
    assert_false(need1)
    assert_eq(d1, "20261203")

    local need2, d2 = Config.should_auto_update_today("20261203", true, after_midnight)
    assert_true(need2)
    assert_eq(d2, "20261204")

    -- Missing wallpaper file forces update even when date matches
    local need3 = Config.should_auto_update_today("20261203", false, before_midnight)
    assert_true(need3)
end)

print("=== 4. iTunes Search API matching & fallback ===")
test("country fallback order starts with preferred country", function()
    local o1 = ITunes.build_country_order("cn")
    assert_eq(table.concat(o1, ","), "cn,us,hk")
    local o2 = ITunes.build_country_order("us")
    assert_eq(table.concat(o2, ","), "us,cn,hk")
    local o3 = ITunes.build_country_order("jp")
    assert_eq(table.concat(o3, ","), "jp,cn,us,hk")
end)

test("artist_match_score distinguishes exact, alias, collaborator, and unrelated", function()
    assert_eq(ITunes.artist_match_score("周杰伦", "周杰伦"), 100)
    assert_true(ITunes.artist_match_score("陈奕迅", "Eason Chan (陈奕迅)") >= 90)
    assert_true(ITunes.artist_match_score("周杰伦", "周杰伦 & 费玉清") >= 70)
    assert_eq(ITunes.artist_match_score("U2", "xyzU234"), 0)
    assert_eq(ITunes.artist_match_score("周杰伦", "林俊杰"), 0)
end)

test("filter_artist_tracks removes unrelated artists, tribute/karaoke, and deduplicates to top 10", function()
    local raw = {}
    -- Unrelated homonymous / tribute track first
    raw[#raw + 1] = {
        trackId = 999, trackName = "晴天 (Karaoke)", artistName = "周杰伦 Tribute",
        artistId = 99999, collectionName = "Karaoke Hits", artworkUrl100 = "https://is1-ssl.mzstatic.com/100x100bb.jpg",
    }
    -- Real artist tracks (12 songs + 1 live duplicate)
    for i = 1, 12 do
        raw[#raw + 1] = {
            trackId = 100 + i,
            trackName = "歌曲" .. tostring(i),
            artistName = "周杰伦",
            artistId = 300117743,
            collectionName = "专辑" .. tostring(i),
            artworkUrl100 = "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg",
        }
    end
    raw[#raw + 1] = {
        trackId = 201, trackName = "歌曲1 (Live)", artistName = "周杰伦",
        artistId = 300117743, collectionName = "演唱会", artworkUrl100 = "https://is1-ssl.mzstatic.com/100x100bb.jpg",
    }

    local tracks, info = ITunes.filter_artist_tracks(raw, "周杰伦", nil, "cn")
    assert_eq(info.artist_id, 300117743)
    assert_eq(#tracks, 10)
    assert_eq(tracks[1].track_name, "歌曲1")
    for _, t in ipairs(tracks) do
        assert_true(t.track_name ~= "歌曲1 (Live)", "live duplicate should be deduplicated")
        assert_eq(t.artist_id, 300117743)
    end
end)

test("artwork_candidates expands 100x100bb to 1200, 600, and original", function()
    local c = ITunes.artwork_candidates("https://is1-ssl.mzstatic.com/image/thumb/Music/v4/100x100bb.jpg")
    assert_eq(#c, 3)
    assert_true(c[1]:find("1200x1200bb", 1, true) ~= nil)
    assert_true(c[2]:find("600x600bb", 1, true) ~= nil)
    assert_true(c[3]:find("100x100bb", 1, true) ~= nil)
end)

test("validate_artist falls back from cn to us and reports not_found cleanly", function()
    local calls = {}
    local res = ITunes.validate_artist("Taylor Swift", {
        country = "cn",
        http_get = function(url)
            calls[#calls + 1] = url
            if url:find("country=cn", 1, true) then
                return { resultCount = 0, results = {} }
            end
            return {
                resultCount = 1,
                results = {
                    {
                        trackId = 1, trackName = "Cruel Summer", artistName = "Taylor Swift",
                        artistId = 159260351, collectionName = "Lover",
                        artworkUrl100 = "https://is1-ssl.mzstatic.com/100x100bb.jpg",
                    },
                },
            }
        end,
    })
    assert_true(res.ok)
    assert_eq(res.country, "us")
    assert_true(#calls >= 2)

    local missing = ITunes.validate_artist("不存在的歌手XYZ123", {
        country = "cn",
        http_get = function() return { resultCount = 0, results = {} } end,
    })
    assert_false(missing.ok)
    assert_eq(missing.reason, "not_found")
end)

test("validate_artist resolves romanized US storefront tracks via musicArtist entity", function()
    local res = ITunes.validate_artist("赵雷", {
        country = "cn",
        http_get = function(url)
            if url:find("country=cn", 1, true) then
                return { resultCount = 0, results = {} }
            elseif url:find("entity=song", 1, true) and url:find("country=us", 1, true) then
                return {
                    resultCount = 2,
                    results = {
                        {
                            wrapperType = "track", kind = "song",
                            trackId = 1722409792, trackName = "我记得", artistName = "Lei Zhao",
                            artistId = 937112027, collectionName = "署前街少年",
                            artworkUrl100 = "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg",
                        },
                        {
                            wrapperType = "track", kind = "song",
                            trackId = 1722409913, trackName = "成都", artistName = "Lei Zhao",
                            artistId = 937112027, collectionName = "无法长大",
                            artworkUrl100 = "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg",
                        },
                    },
                }
            elseif url:find("entity=musicArtist", 1, true) and url:find("country=us", 1, true) then
                return {
                    resultCount = 1,
                    results = {
                        { wrapperType = "artist", artistType = "Artist", artistName = "赵雷", artistId = 937112027 },
                    },
                }
            end
            return { resultCount = 0, results = {} }
        end,
    })
    assert_true(res.ok)
    assert_eq(res.artist_name, "赵雷")
    assert_eq(res.artist_id, 937112027)
    assert_eq(res.country, "us")
    assert_eq(#res.tracks, 2)
    assert_eq(res.tracks[1].artist_name, "赵雷")
    assert_eq(res.tracks[1].track_name, "我记得")
end)

test("validate_artist exhausts cn musicArtist+lookup before falling back to hk Traditional Chinese", function()
    local hk_called = false
    local res = ITunes.validate_artist("声音玩具", {
        country = "cn",
        http_get = function(url)
            if url:find("country=hk", 1, true) then
                hk_called = true
                return {
                    resultCount = 1,
                    results = {
                        {
                            wrapperType = "track", kind = "song",
                            trackId = 9, trackName = "沒有人能夠比我們更接近對方", artistName = "声音玩具",
                            artistId = 1152923174, collectionName = "勞動之餘",
                            artworkUrl100 = "https://is1-ssl.mzstatic.com/100x100bb.jpg",
                        },
                    },
                }
            elseif url:find("entity=song", 1, true) and url:find("search", 1, true) and url:find("country=cn", 1, true) then
                return { resultCount = 0, results = {} }
            elseif url:find("entity=musicArtist", 1, true) and url:find("country=cn", 1, true) then
                return {
                    resultCount = 1,
                    results = {
                        { wrapperType = "artist", artistType = "Artist", artistName = "声音玩具", artistId = 1152923174 },
                    },
                }
            elseif url:find("lookup", 1, true) and url:find("id=1152923174", 1, true) and url:find("country=cn", 1, true) then
                return {
                    resultCount = 2,
                    results = {
                        { wrapperType = "artist", artistName = "声音玩具", artistId = 1152923174 },
                        {
                            wrapperType = "track", kind = "song",
                            trackId = 10, trackName = "爱玲", artistName = "声音玩具",
                            artistId = 1152923174, collectionName = "最美妙的旅行",
                            artworkUrl100 = "https://is1-ssl.mzstatic.com/100x100bb.jpg",
                        },
                    },
                }
            end
            return { resultCount = 0, results = {} }
        end,
    })
    assert_true(res.ok)
    assert_eq(res.country, "cn")
    assert_false(hk_called, "must resolve cn before ever touching hk")
    assert_eq(res.tracks[1].track_name, "爱玲")
end)

test("search_tracks short-circuits Pass 2 when all Pass 1 requests fail on network", function()
    local calls = 0
    local res, err = ITunes.search_tracks("赵雷", {
        country = "cn",
        http_get = function()
            calls = calls + 1
            return nil, "timeout"
        end,
    })
    assert_eq(res, nil)
    assert_eq(err, "timeout")
    assert_eq(calls, 3) -- cn, us, hk only; Pass 2 musicArtist must NOT run
end)

test("download_artwork falls back to 600x600bb when 1200x1200bb fails", function()
    local tmp_img = "/tmp/test_artistwallpaper_cover_" .. tostring(os.time()) .. ".jpg"
    os.remove(tmp_img)
    local tried = {}
    local ok, used_url = ITunes.download_artwork(
        "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg",
        tmp_img,
        {
            download_file = function(url, path)
                tried[#tried + 1] = url
                if url:find("1200x1200bb", 1, true) then
                    return false, "http_404"
                end
                local f = io.open(path, "wb")
                f:write("\255\216" .. string.rep("A", 600) .. "\255\217")
                f:close()
                return true, 604
            end,
        }
    )
    assert_true(ok, tostring(used_url))
    assert_eq(#tried, 2)
    assert_true(used_url:find("600x600bb", 1, true) ~= nil)
    os.remove(tmp_img)
end)

print("=== 5. Lyrics parsing, filtering, and golden-quote scoring ===")
test("parse_lyrics expands multi-timestamp lines and strips metadata/JSON credits", function()
    local raw = table.concat({
        "[ti:晴天]",
        "[ar:周杰伦]",
        '{"t":0,"c":[{"tx":"作词: "},{"tx":"周杰伦"}]}',
        "[00:05.00]作词：周杰伦",
        "[00:25.00][01:40.00]故事的小黄花",
        "[00:29.00][01:44.00]从出生那年就飘着",
    }, "\n")
    local entries, has_ts = Lyrics.parse_lyrics(raw)
    assert_true(has_ts)
    assert_eq(#entries, 5) -- 1 credit + 2x2 expanded lines
    assert_eq(entries[2].text, "故事的小黄花")
    assert_eq(entries[4].text, "故事的小黄花")
    assert_true(entries[4].time_sec > entries[2].time_sec)
end)

test("is_filtered_line removes credits, fillers, URLs, and overly long lines", function()
    assert_true(Lyrics.is_filtered_line("作词：方文山", 1))
    assert_true(Lyrics.is_filtered_line("编曲：钟兴民", 2))
    assert_true(Lyrics.is_filtered_line("和音：张三", 3)) -- '和' contains UTF-8 byte 0x8C (shared with '，')
    assert_true(Lyrics.is_filtered_line("企划：李四", 4)) -- '企' contains UTF-8 bytes 0xBC/0x81 (shared with '，'/'！')
    assert_false(Lyrics.is_filtered_line("我想说，你好：世界", 3))
    assert_true(Lyrics.is_filtered_line("晴天 - 周杰伦", 1, { track_name = "晴天", artist_name = "周杰伦" }))
    assert_true(Lyrics.is_filtered_line("啊", 10))
    assert_true(Lyrics.is_filtered_line("啦啦啦啦啦", 10))
    assert_true(Lyrics.is_filtered_line("oh oh yeah", 10))
    assert_true(Lyrics.is_filtered_line("https://example.com/lrc", 10))
    assert_true(Lyrics.is_filtered_line("这是一行特别特别特别特别特别特别特别长的中文歌词超过了二十字", 10))
    assert_false(Lyrics.is_filtered_line("刮风这天我试过握着你手", 15))
end)

test("select_best_lyrics picks repeated chorus in golden zone over verse/outro", function()
    local lrc = table.concat({
        "[00:01.00]晴天 - 周杰伦",
        "[00:03.00]词：周杰伦",
        "[00:05.00]曲：周杰伦",
        "[00:12.00]故事的小黄花",
        "[00:16.00]从出生那年就飘着",
        "[00:20.00]童年的荡秋千",
        "[00:24.00]随记忆一直晃到现在",
        "[00:55.00]刮风这天我试过握着你手",
        "[00:59.00]但偏偏雨渐渐大到我看你不见",
        "[01:04.00]还要多久我才能在你身边",
        "[01:08.00]等到放晴的那天也许我会比较好一点",
        "[01:40.00]啦啦啦啦啦",
        "[01:50.00]刮风这天我试过握着你手",
        "[01:54.00]但偏偏雨渐渐大到我看你不见",
        "[01:59.00]还要多久我才能在你身边",
        "[02:35.00]消失的下雨天我好想再淋一遍",
        "[02:55.00]嗯",
    }, "\n")

    local picked = Lyrics.select_best_lyrics(lrc, {
        preferred_lines = 3,
        deterministic = true,
        meta = { track_name = "晴天", artist_name = "周杰伦" },
    })
    assert_true(picked ~= nil)
    assert_eq(#picked.lines, 3)
    assert_eq(picked.lines[1], "刮风这天我试过握着你手")
    assert_eq(picked.lines[2], "但偏偏雨渐渐大到我看你不见")
    assert_eq(picked.lines[3], "还要多久我才能在你身边")
end)

test("resolve_source_order picks NetEase for Chinese and LRCLIB for non-Chinese in auto mode", function()
    local zh = Lyrics.resolve_source_order({ artist_name = "赵雷", track_name = "成都" }, "auto")
    assert_eq(zh[1], "netease")
    assert_eq(zh[2], "lrclib")

    local en = Lyrics.resolve_source_order({ artist_name = "Taylor Swift", track_name = "Cruel Summer" }, "auto")
    assert_eq(en[1], "lrclib")
    assert_eq(en[2], "netease")

    local force_lrc = Lyrics.resolve_source_order({ artist_name = "赵雷", track_name = "成都" }, "lrclib")
    assert_eq(force_lrc[1], "lrclib")
    assert_eq(force_lrc[2], "netease")

    local force_ne = Lyrics.resolve_source_order({ artist_name = "Taylor Swift", track_name = "Lover" }, "netease")
    assert_eq(force_ne[1], "netease")
    assert_eq(force_ne[2], "lrclib")
end)

test("fetch_from_netease probes up to 5 matched candidates and skips unrelated covers", function()
    local probed = {}
    local raw, src = Lyrics.fetch_from_netease("赵雷", "成都", {
        http_get = function(url)
            if url:find("search/get", 1, true) then
                return {
                    result = {
                        songs = {
                            { id = 1, name = "成都", artists = { { name = "赵雷" } } },
                            { id = 999, name = "成都", artists = { { name = "翻唱路人甲" } } },
                            { id = 2, name = "成都", artists = { { name = "赵雷" } } },
                            { id = 3, name = "成都 (Live)", artists = { { name = "赵雷" } } },
                            { id = 4, name = "成都 (弹唱版)", artists = { { name = "赵雷" } } },
                            { id = 5, name = "成都 (现场版)", artists = { { name = "赵雷" } } },
                        },
                    },
                }
            elseif url:find("song/lyric", 1, true) then
                local id = url:match("id=(%d+)")
                probed[#probed + 1] = id
                if id == "5" then
                    return { lrc = { lyric = "[00:30.00]和我在成都的街头走一走\n[00:35.00]直到所有的灯都熄灭了也不停留\n" } }
                end
                return { lrc = { lyric = "" } }
            end
        end,
    })
    assert_true(raw ~= nil)
    assert_eq(src, "netease")
    assert_eq(table.concat(probed, ","), "1,2,3,4,5")
end)

test("NetEase matches cross-language title via duration/transNames (旅行团乐队 Song of Lost)", function()
    local search = {
        result = { songs = {
            { id = 3326395011, name = "逝去的歌（Live）", transNames = { "Song of lost (Live)" }, duration = 346930,
              artists = { { name = "旅行团乐队" } } },
            { id = 486999662, name = "永远都会在", duration = 282000, artists = { { name = "旅行团乐队" } } },
            { id = 36199725, name = "逝去的歌", duration = 294366, artists = { { name = "旅行团乐队" } } },
        } },
    }
    local ids = Lyrics.rank_netease_song_ids(search, "旅行团乐队", "Song of Lost", 5, 294367)
    assert_eq(ids[1], 36199725, "studio version matched by duration must rank first")
    assert_eq(ids[2], 3326395011, "live version matched by transNames second")
    assert_eq(#ids, 2)

    local probed = {}
    local raw, src = Lyrics.fetch_from_netease("旅行团乐队", "Song of Lost", {
        duration_ms = 294367,
        http_get = function(url)
            if url:find("search/get", 1, true) then return search end
            probed[#probed + 1] = url:match("id=(%d+)")
            return { lrc = { lyric = "[00:05.49]像 一阵春风吹过我的侧脸\n[00:10.20]像 一场细雨落在我的鞋尖\n" } }
        end,
    })
    assert_true(raw ~= nil)
    assert_eq(src, "netease")
    assert_eq(probed[1], "36199725")
end)

test("English credit lines like 'Vocalist: X' and AI-usage notices are filtered", function()
    assert_true(Lyrics.is_filtered_line("Vocalist: Kong Cicada", 30))
    assert_true(Lyrics.is_filtered_line("String Arrangement: Oldbanana", 31))
    assert_true(Lyrics.is_filtered_line("Recording Engineer: Yang Dong", 32))
    assert_true(Lyrics.is_filtered_line("未经授权，本作品禁止用于人工智能训练", 33))
    assert_false(Lyrics.is_filtered_line("像 一阵春风吹过我的侧脸", 40))
end)

test("role words only filter credit-shaped lines, not real lyrics (弹着吉他 / 演唱会)", function()
    assert_false(Lyrics.is_filtered_line("我弹着吉他唱给你听", 20))
    assert_false(Lyrics.is_filtered_line("散场后的演唱会", 20))
    assert_false(Lyrics.is_filtered_line("旧录音机里还有你的声音", 20))
    assert_true(Lyrics.is_filtered_line("吉他 : 黄子君", 20))
    assert_true(Lyrics.is_filtered_line("制作人：旅行团乐队", 20))
    assert_true(Lyrics.is_filtered_line("版权所有 翻版必究", 20))
    assert_true(Lyrics.is_filtered_line("【版权声明：未经著作权人书面许可", 20))
    assert_true(Lyrics.is_filtered_line("混音 : 王大治@时音唱片", 20))
end)

test("LRCLIB rejects a same-titled song by an unrelated artist with wrong duration", function()
    local raw = Lyrics.pick_lrclib_entry({
        { trackName = "Song of Lost", artistName = "Love and Deepspace", duration = 61,
          syncedLyrics = "[00:02.41] Hanklidin nongsh* mun" },
    }, "旅行团乐队", "Song of Lost", 294367)
    assert_eq(raw, nil)
end)

test("fetch_and_select falls back to NetEase when LRCLIB returns empty", function()
    local res = Lyrics.fetch_and_select({
        artist_name = "周杰伦",
        track_name = "晴天",
        duration_ms = 269000,
    }, {
        preferred_lines = 2,
        source_mode = "lrclib",
        deterministic = true,
        http_get = function(url)
            if url:find("lrclib.net", 1, true) then
                return {}
            elseif url:find("search/get", 1, true) then
                return {
                    result = {
                        songs = {
                            { id = 186016, name = "晴天", artists = { { name = "周杰伦" } } },
                        },
                    },
                }
            elseif url:find("song/lyric", 1, true) then
                return {
                    lrc = {
                        lyric = "[00:30.00]从前从前有个人爱你很久\n[00:35.00]但偏偏风渐渐把距离吹得好远\n[01:20.00]从前从前有个人爱你很久\n[01:25.00]但偏偏风渐渐把距离吹得好远\n",
                    },
                }
            end
            return nil, "unexpected_url"
        end,
    })
    assert_true(res ~= nil)
    assert_eq(res.source, "netease")
    assert_eq(#res.lines, 2)
    assert_eq(res.lines[1], "从前从前有个人爱你很久")
end)

test("fetch_and_select falls back to secondary provider when primary has only credit lines", function()
    local res = Lyrics.fetch_and_select({
        artist_name = "赵雷",
        track_name = "成都",
        duration_ms = 328000,
    }, {
        preferred_lines = 2,
        source_mode = "auto",
        deterministic = true,
        http_get = function(url)
            if url:find("search/get", 1, true) then
                return {
                    result = { songs = { { id = 1001, name = "成都", artists = { { name = "赵雷" } } } } },
                }
            elseif url:find("song/lyric", 1, true) then
                return {
                    lrc = { lyric = "[00:00.00]作词：赵雷\n[00:01.00]纯音乐，请欣赏\n" },
                }
            elseif url:find("lrclib.net", 1, true) then
                return {
                    {
                        artistName = "赵雷",
                        trackName = "成都",
                        duration = 328,
                        syncedLyrics = "[00:30.00]和我在成都的街头走一走\n[00:35.00]直到所有的灯都熄灭了也不停留\n[01:30.00]和我在成都的街头走一走\n[01:35.00]直到所有的灯都熄灭了也不停留\n",
                    },
                }
            end
            return nil, "unexpected_url"
        end,
    })
    assert_true(res ~= nil)
    assert_eq(res.source, "lrclib_synced")
    assert_eq(res.lines[1], "和我在成都的街头走一走")
end)

print("=== 6. E-ink layout geometry & tone curve LUT ===")
test("layout validates across styles, contrasts, and screen sizes", function()
    local sizes = { { 1072, 1448 }, { 1264, 1680 }, { 600, 800 }, { 1448, 1072 } }
    for _, sz in ipairs(sizes) do
        for _, style in ipairs({ "card", "poster", "fullscreen" }) do
            for _, contrast in ipairs({ "high", "classic" }) do
                local L = Layout.for_screen(sz[1], sz[2], style, contrast)
                local ok, why = Layout.validate(L)
                assert_true(ok, string.format("%dx%d %s/%s: %s", sz[1], sz[2], style, contrast, tostring(why)))
            end
        end
    end
end)

test("row_inset is symmetric and zero in card middle", function()
    assert_eq(Layout.row_inset(200, 1000, 40, 40), 0)
    assert_eq(Layout.row_inset(0, 1000, 40, 40), Layout.row_inset(999, 1000, 40, 40))
    assert_true(Layout.row_inset(0, 1000, 40, 40) > Layout.row_inset(10, 1000, 40, 40))
end)

test("attribution, band, byline, calendar date, and footer format cleanly", function()
    local meta = { artist_name = "周杰伦", track_name = "晴天", collection_name = "叶惠美" }
    assert_eq(Layout.attribution_text(meta), "周杰伦 - 晴天 · 《叶惠美》")
    assert_eq(Layout.attribution_text({ artist_name = "周杰伦", track_name = "晴天", collection_name = "" }), "周杰伦 - 晴天")
    assert_eq(Layout.band_text(meta), "音乐  ·  《叶惠美》")
    assert_eq(Layout.byline_text(meta), "—— 周杰伦 · 晴天")
    local dp = Layout.date_parts({ year = 2026, month = 12, day = 3, wday = 5 })
    assert_eq(dp.day, "03")
    assert_eq(dp.month_year, "Dec 2026")
    assert_eq(dp.weekday, "THU")
    assert_eq(dp.dotted, "2026.12.03")
    assert_eq(Layout.footer_text(meta, dp), "2026.12.03  ·  周杰伦  ·  《叶惠美》")
end)

test("build_eink_lut lifts dark covers and stays monotonic", function()
    local dark_lut = Layout.build_eink_lut(45, 110)
    local normal_lut = Layout.build_eink_lut(135, 220)
    assert_true(dark_lut[0] >= 20, "dark cover black floor should be lifted")
    assert_true(dark_lut[64] > normal_lut[64], "dark cover mid-shadows should be brighter than normal LUT")
    for v = 0, 254 do
        assert_true(dark_lut[v] <= dark_lut[v + 1], "dark LUT must be monotonic")
        assert_true(normal_lut[v] <= normal_lut[v + 1], "normal LUT must be monotonic")
    end
end)

test("wallpaper module loads cleanly and falls back to default portrait resolution", function()
    local Wallpaper = dofile(ROOT .. "composer/wallpaper.lua")
    local w, h = Wallpaper.target_resolution(0, 0)
    assert_eq(w, 1072)
    assert_eq(h, 1448)
    local cw, ch = Wallpaper.target_resolution(1264, 1680)
    assert_eq(cw, 1264)
    assert_eq(ch, 1680)
    assert_false(Wallpaper.is_valid_png("/tmp/does_not_exist_artistwallpaper.png"))
end)

print("=== 7. Online self-update validation ===")
test("Update.compare_versions and paths validate semver and plugin dir", function()
    assert_eq(Update.compare_versions("0.2.0", "0.1.0"), 1)
    assert_eq(Update.compare_versions("0.1.0", "0.1.0"), 0)
    assert_eq(Update.compare_versions("0.1.0", "0.1.1"), -1)
    assert_eq(Update.compare_versions("bad", "0.1.0"), nil)

    local p = Update.paths("/mnt/us/koreader/plugins/artistwallpaper.koplugin/")
    assert_true(p ~= nil)
    assert_eq(p.live, "/mnt/us/koreader/plugins/artistwallpaper.koplugin")
    assert_eq(p.backup, "/mnt/us/koreader/plugins/artistwallpaper.koplugin.previous")
    assert_eq(p.work, "/mnt/us/koreader/plugins/artistwallpaper.koplugin.update")
    assert_eq(Update.paths("/mnt/us/koreader/plugins/other.koplugin"), nil)
end)

test("Update.safe_path blocks traversal, hidden files, and bad segments", function()
    assert_true(Update.safe_path("main.lua"))
    assert_true(Update.safe_path("api/itunes.lua"))
    assert_true(Update.safe_path("_meta.lua"))
    assert_false(Update.safe_path("../evil.lua"))
    assert_false(Update.safe_path("api/../evil.lua"))
    assert_false(Update.safe_path("/etc/passwd"))
    assert_false(Update.safe_path(".hidden"))
    assert_false(Update.safe_path("a//b.lua"))
end)

test("Update.evaluate_release and parse_result validate digest, size, URL, and prerelease", function()
    local digest = string.rep("a", 64)
    local good_release = {
        draft = false,
        prerelease = false,
        tag_name = "v0.2.0",
        body = "新增网易云顺延 5 候选与在线更新",
        assets = {
            {
                id = 123456,
                name = "artistwallpaper.koplugin-v0.2.0.zip",
                state = "uploaded",
                size = 32768,
                digest = "sha256:" .. digest,
                url = "https://api.github.com/repos/iamzhangjinpeng/artistwallpaper.koplugin/releases/assets/123456",
                browser_download_url = "https://github.com/iamzhangjinpeng/artistwallpaper.koplugin/releases/download/v0.2.0/artistwallpaper.koplugin-v0.2.0.zip",
            },
        },
    }
    local status = Update.evaluate_release(good_release, "0.1.0")
    local parsed = Update.parse_result(status)
    assert_true(parsed ~= nil)
    assert_eq(parsed.version, "0.2.0")
    assert_eq(parsed.size, 32768)
    assert_eq(parsed.digest, digest)
    assert_eq(parsed.asset_id, "123456")

    assert_eq(Update.evaluate_release(good_release, "0.2.0"), "current")
    good_release.prerelease = true
    assert_eq(Update.evaluate_release(good_release, "0.1.0"), "bad_release")
end)

print(string.format("\nSummary: %d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
