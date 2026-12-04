--[[
iTunes Search API client for artistwallpaper.koplugin.

Provides:
- Artist validation against iTunes Search API (with country fallback: cn/us/hk).
- Artist name matching & homonymous/tribute filtering.
- Top 10 popular track extraction & deduplication.
- High-resolution album artwork URL expansion (1200x1200bb -> 600x600bb -> 100x100bb)
  and validated downloading.

All parsing/filtering functions are pure Lua 5.1 and unit-tested offline.
]]

local THIS_DIR = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local Http = dofile(THIS_DIR .. "http.lua")

local ITunes = {}

ITunes.SEARCH_ENDPOINT = "https://itunes.apple.com/search"
ITunes.LOOKUP_ENDPOINT = "https://itunes.apple.com/lookup"
ITunes.DEFAULT_LIMIT = 20
ITunes.TOP_TRACK_COUNT = 10
ITunes.ALLOWED_API_HOSTS = { "itunes.apple.com" }
ITunes.ALLOWED_ARTWORK_HOSTS = { ".mzstatic.com", "mzstatic.com", ".apple.com" }

local PNG_SIGNATURE = "\137PNG\r\n\26\n"
local PNG_END = "\0\0\0\0IEND\174\66\96\130"

----------------------------------------------------------------------
-- String normalization & artist matching
----------------------------------------------------------------------

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("[%z\1-\31\127]", " "):gsub("\227\128\128", " "):match("^%s*(.-)%s*$")) or ""
end

local function collapse_spaces(s)
    return (trim(s):gsub("%s+", " "))
end

function ITunes.normalize_name(name)
    local s = collapse_spaces(name)
    if s == "" then return "" end
    s = s:lower()
    -- Normalize common fullwidth parentheses to ASCII for alias matching
    s = s:gsub("（", "("):gsub("）", ")")
    return s
end

-- Extract main name and any parenthetical alias, e.g. "Eason Chan (陈奕迅)"
local function split_aliases(norm_name)
    local variants = { norm_name }
    local main_part = collapse_spaces((norm_name:gsub("%b()", " ")))
    if main_part ~= "" and main_part ~= norm_name then
        variants[#variants + 1] = main_part
    end
    for inside in norm_name:gmatch("%(([^()]+)%)") do
        local cleaned = collapse_spaces(inside)
        if cleaned ~= "" then
            variants[#variants + 1] = cleaned
        end
    end
    return variants
end

local function is_ascii_only(s)
    return s:match("^[%z\1-\127]*$") ~= nil
end

-- Check if `needle` appears as a clean token/word in `haystack`.
local function ascii_word_contains(haystack, needle)
    local escaped = needle:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
    local padded = " " .. haystack .. " "
    return padded:find("[^%w]" .. escaped .. "[^%w]") ~= nil
end

local function split_collaborators(norm_name)
    local s = norm_name
    s = s:gsub("、", "|"):gsub("＆", "|"):gsub("×", "|")
    s = s:gsub("%s+feat%.?%s+", "|"):gsub("%s+ft%.?%s+", "|"):gsub("%s+with%s+", "|")
    s = s:gsub("%s*[&,/]%s*", "|")
    local parts = {}
    for token in s:gmatch("[^|]+") do
        local c = collapse_spaces(token)
        if c ~= "" then
            parts[#parts + 1] = c
        end
    end
    return parts
end

-- Returns a match score in [0..100] indicating how well `candidate` matches `query`.
function ITunes.artist_match_score(query, candidate)
    local nq = ITunes.normalize_name(query)
    local nc = ITunes.normalize_name(candidate)
    if nq == "" or nc == "" then return 0 end

    if nc == nq then return 100 end

    -- Check alias variants like "Jay Chou (周杰伦)" or "周杰伦 (Jay Chou)"
    local cand_variants = split_aliases(nc)
    for _, v in ipairs(cand_variants) do
        if v == nq then return 90 end
    end

    -- Check collaborator tokens (e.g. "周杰伦 & 费玉清")
    for _, token in ipairs(split_collaborators(nc)) do
        if token == nq then return 75 end
        for _, v in ipairs(split_aliases(token)) do
            if v == nq then return 72 end
        end
    end

    -- Substring fallback with safety guards to avoid unrelated homonymous matches
    if is_ascii_only(nq) then
        if #nq >= 2 and ascii_word_contains(nc, nq) then
            return 55
        end
    else
        -- UTF-8 non-ASCII (e.g. Chinese/Japanese/Korean): require >= 2 chars (~6 bytes)
        -- to avoid matching arbitrary single-character coincidences.
        if #nq >= 6 and nc:find(nq, 1, true) then
            return 55
        end
    end

    return 0
end

local function is_non_original_track(track_name, collection_name)
    local combined = (tostring(track_name or "") .. " " .. tostring(collection_name or "")):lower()
    local bad_keywords = {
        "karaoke", "tribute", "instrumental", "accompaniment",
        "伴奏", "纯音乐", "卡拉ok", "消音", "翻唱", "cover version",
        "originally performed by", "in the style of",
    }
    for _, kw in ipairs(bad_keywords) do
        if combined:find(kw, 1, true) then
            return true
        end
    end
    return false
end

local function is_live_or_remix(track_name)
    local s = tostring(track_name or ""):lower()
    return s:find("live", 1, true) ~= nil
        or s:find("remix", 1, true) ~= nil
        or s:find("现场", 1, true) ~= nil
        or s:find("演唱会", 1, true) ~= nil
end

-- Core track name for deduplicating album vs compilation vs live versions.
function ITunes.core_track_key(track_name)
    local s = ITunes.normalize_name(track_name)
    -- Remove parenthetical/bracketed suffixes like "(Live)", "(Remastered 2020)", "[feat. X]"
    s = s:gsub("%b()", " "):gsub("%b[]", " "):gsub("【.-】", " ")
    -- Remove trailing " - Live", " - Single", " - Remastered..."
    s = s:gsub("%s+%-%s+.*$", "")
    s = collapse_spaces(s)
    return s ~= "" and s or ITunes.normalize_name(track_name)
end

----------------------------------------------------------------------
-- Country fallback & URL helpers
----------------------------------------------------------------------

function ITunes.build_country_order(preferred)
    local p = type(preferred) == "string" and preferred:lower():match("^%s*(%a%a)%s*$") or "cn"
    local order = { p }
    local seen = { [p] = true }
    for _, fallback in ipairs({ "cn", "us", "hk" }) do
        if not seen[fallback] then
            order[#order + 1] = fallback
            seen[fallback] = true
        end
    end
    return order
end

function ITunes.build_search_url(query, country, limit, entity)
    local q = Http.url_encode(trim(query))
    local c = Http.url_encode(country or "cn")
    local l = tonumber(limit) or ITunes.DEFAULT_LIMIT
    local e = Http.url_encode(entity or "song")
    return string.format("%s?term=%s&entity=%s&country=%s&limit=%d",
        ITunes.SEARCH_ENDPOINT, q, e, c, l)
end

function ITunes.build_lookup_url(artist_id, country, limit)
    local id = Http.url_encode(tostring(artist_id))
    local c = Http.url_encode(country or "cn")
    local l = tonumber(limit) or ITunes.DEFAULT_LIMIT
    return string.format("%s?id=%s&entity=song&country=%s&limit=%d&sort=popular",
        ITunes.LOOKUP_ENDPOINT, id, c, l)
end

-- Resolve authoritative artistId(s) via entity=musicArtist.
-- Handles cross-region romanization (e.g. querying "赵雷" on US storefront
-- returns musicArtist artistName="赵雷", artistId=937112027 even though songs
-- list artistName="Lei Zhao"), while still rejecting fake/unrelated artists.
function ITunes.match_artist_entities(results, query)
    if type(results) ~= "table" then return {} end
    local matched = {}
    local seen = {}
    for _, item in ipairs(results) do
        if type(item) == "table"
            and (item.wrapperType == "artist" or item.artistType == "Artist")
            and item.artistId and type(item.artistName) == "string" then
            local score = ITunes.artist_match_score(query, item.artistName)
            local aid = tonumber(item.artistId)
            if score >= 72 and aid and not seen[aid] then
                seen[aid] = true
                matched[#matched + 1] = {
                    artist_id = aid,
                    artist_name = trim(item.artistName),
                    score = score,
                }
            end
        end
    end
    table.sort(matched, function(a, b) return a.score > b.score end)
    return matched
end

----------------------------------------------------------------------
-- Filtering & Top 10 track extraction
----------------------------------------------------------------------

local function normalize_track(raw, country)
    return {
        track_id = tonumber(raw.trackId) or 0,
        track_name = trim(raw.trackName),
        artist_name = trim(raw.artistName),
        artist_id = tonumber(raw.artistId),
        collection_name = trim(raw.collectionName),
        artwork_url_100 = trim(raw.artworkUrl100 or raw.artworkUrl60),
        duration_ms = tonumber(raw.trackTimeMillis) or 0,
        country = country or "",
    }
end

--[[
Filter iTunes `results` for `query` (and optionally `expected_artist_id`).
Returns:
  tracks (up to ITunes.TOP_TRACK_COUNT),
  matched_artist_info { artist_name, artist_id } or nil
]]
function ITunes.filter_artist_tracks(results, query, expected_artist_id, country)
    if type(results) ~= "table" or #results == 0 then
        return {}, nil
    end

    local candidates = {}
    for idx, item in ipairs(results) do
        if type(item) == "table"
            and type(item.trackName) == "string" and trim(item.trackName) ~= ""
            and type(item.artistName) == "string" and trim(item.artistName) ~= ""
            and (item.wrapperType == nil or item.wrapperType == "track")
            and (item.kind == nil or item.kind == "song") then
            local aid = tonumber(item.artistId)
            local match_score = ITunes.artist_match_score(query, item.artistName)
            if expected_artist_id and aid and aid == tonumber(expected_artist_id) then
                match_score = math.max(match_score, 100)
            end
            if match_score > 0 then
                candidates[#candidates + 1] = {
                    raw = item,
                    idx = idx,
                    artist_id = aid,
                    match_score = match_score,
                    non_original = is_non_original_track(item.trackName, item.collectionName),
                    live_or_remix = is_live_or_remix(item.trackName),
                }
            end
        end
    end

    if #candidates == 0 then
        return {}, nil
    end

    -- Group by artist_id (or normalized artist_name if no artistId) to exclude unrelated homonymous artists
    local groups = {}
    local group_list = {}
    for _, c in ipairs(candidates) do
        local gkey = c.artist_id and ("id:" .. tostring(c.artist_id))
            or ("name:" .. ITunes.normalize_name(c.raw.artistName))
        local g = groups[gkey]
        if not g then
            g = {
                key = gkey,
                artist_id = c.artist_id,
                best_match = c.match_score,
                original_count = 0,
                total_count = 0,
                first_idx = c.idx,
                canonical_name = trim(c.raw.artistName),
                items = {},
            }
            groups[gkey] = g
            group_list[#group_list + 1] = g
        end
        g.total_count = g.total_count + 1
        if not c.non_original then
            g.original_count = g.original_count + 1
        end
        if c.match_score > g.best_match then
            g.best_match = c.match_score
            g.canonical_name = trim(c.raw.artistName)
        end
        g.items[#g.items + 1] = c
    end

    -- Choose the primary artist group:
    -- 1. If expected_artist_id matched, pick that group.
    -- 2. Otherwise prefer higher match tier, non-original exclusion, and track count.
    table.sort(group_list, function(a, b)
        if expected_artist_id then
            local ae = (a.artist_id == tonumber(expected_artist_id))
            local be = (b.artist_id == tonumber(expected_artist_id))
            if ae ~= be then return ae end
        end
        local a_has_orig = a.original_count > 0
        local b_has_orig = b.original_count > 0
        if a_has_orig ~= b_has_orig then return a_has_orig end
        if a.best_match ~= b.best_match then return a.best_match > b.best_match end
        if a.original_count ~= b.original_count then return a.original_count > b.original_count end
        if a.total_count ~= b.total_count then return a.total_count > b.total_count end
        return a.first_idx < b.first_idx
    end)

    local primary = group_list[1]
    -- Also include secondary items that share the exact same canonical artist_id or exact match score >= 90
    -- when the primary artist appears as primary collaborator (but keep primary artist's own tracks first).
    local selected_items = {}
    for _, item in ipairs(primary.items) do
        selected_items[#selected_items + 1] = item
    end
    if #selected_items < ITunes.TOP_TRACK_COUNT then
        for i = 2, #group_list do
            local g = group_list[i]
            -- Allow collaboration tracks where the artist name contains exact match and is original
            if g.best_match >= 72 and g.original_count > 0
                and (not primary.artist_id or not g.artist_id or g.best_match >= 90) then
                for _, item in ipairs(g.items) do
                    if not item.non_original then
                        selected_items[#selected_items + 1] = item
                    end
                end
            end
        end
    end

    -- Prefer original studio tracks over karaoke/tribute/live while preserving iTunes popularity order
    table.sort(selected_items, function(a, b)
        if a.non_original ~= b.non_original then return not a.non_original end
        if a.live_or_remix ~= b.live_or_remix then return not a.live_or_remix end
        local a_art = (trim(a.raw.artworkUrl100) ~= "")
        local b_art = (trim(b.raw.artworkUrl100) ~= "")
        if a_art ~= b_art then return a_art end
        return a.idx < b.idx
    end)

    -- Deduplicate by core track name and take Top 10
    local tracks = {}
    local seen_keys = {}
    for _, item in ipairs(selected_items) do
        local key = ITunes.core_track_key(item.raw.trackName)
        if not seen_keys[key] then
            seen_keys[key] = true
            tracks[#tracks + 1] = normalize_track(item.raw, country)
            if #tracks >= ITunes.TOP_TRACK_COUNT then break end
        end
    end

    local artist_info = {
        artist_name = primary.canonical_name,
        artist_id = primary.artist_id,
        country = country or "",
    }
    return tracks, artist_info
end

----------------------------------------------------------------------
-- Artwork HD URL expansion & validation
----------------------------------------------------------------------

function ITunes.artwork_candidates(artwork_url_100)
    local raw = trim(artwork_url_100)
    if raw == "" or not raw:match("^https?://") then return {} end

    local list = {}
    local seen = {}
    local function add(u)
        if u and u ~= "" and not seen[u] then
            seen[u] = true
            list[#list + 1] = u
        end
    end

    if raw:find("100x100bb", 1, true) then
        add((raw:gsub("100x100bb", "1200x1200bb", 1)))
        add((raw:gsub("100x100bb", "600x600bb", 1)))
    elseif raw:match("%d+x%d+bb") then
        add((raw:gsub("%d+x%d+bb", "1200x1200bb", 1)))
        add((raw:gsub("%d+x%d+bb", "600x600bb", 1)))
    end
    add(raw)
    return list
end

function ITunes.is_valid_image_file(path)
    local f = io.open(path, "rb")
    if not f then return false end
    local head = f:read(8)
    local size = f:seek("end")
    if not head or not size or size < Http.MIN_IMAGE_BYTES then
        f:close()
        return false
    end
    -- JPEG
    if head:sub(1, 2) == "\255\216" then
        f:seek("end", -2)
        local tail = f:read(2)
        f:close()
        return tail == "\255\217"
    end
    -- PNG
    if head == PNG_SIGNATURE and size >= 45 then
        f:seek("end", -12)
        local tail = f:read(12)
        f:close()
        return tail == PNG_END
    end
    f:close()
    return false
end

----------------------------------------------------------------------
-- Random track selection
----------------------------------------------------------------------

function ITunes.pick_random_track(tracks, exclude_track_id, rng)
    if type(tracks) ~= "table" or #tracks == 0 then return nil end
    local cap = math.min(#tracks, ITunes.TOP_TRACK_COUNT)
    local pool = {}
    for i = 1, cap do
        if not exclude_track_id or tracks[i].track_id ~= exclude_track_id then
            pool[#pool + 1] = tracks[i]
        end
    end
    if #pool == 0 then
        pool[1] = tracks[1]
    end
    local rand_fn = rng or math.random
    local idx = rand_fn(1, #pool)
    return pool[idx]
end

----------------------------------------------------------------------
-- Network operations
----------------------------------------------------------------------

function ITunes.search_tracks(query, opts)
    opts = opts or {}
    local clean_query = trim(query)
    if clean_query == "" then
        return nil, "empty_query"
    end

    local countries = opts.countries or ITunes.build_country_order(opts.country)
    local limit = opts.limit or ITunes.DEFAULT_LIMIT
    local expected_artist_id = opts.artist_id
    local http_get = opts.http_get or Http.get_json
    local timeout = opts.timeout or Http.DEFAULT_TIMEOUT

    local any_responded = false
    local last_err = nil

    local function finalize_result(tracks, display_artist, artist_id, country)
        if not is_ascii_only(clean_query) and is_ascii_only(display_artist) then
            display_artist = clean_query
        end
        for _, tr in ipairs(tracks) do
            if not is_ascii_only(display_artist) and is_ascii_only(tr.artist_name) then
                tr.artist_name = display_artist
            end
        end
        return {
            tracks = tracks,
            artist_name = display_artist,
            artist_id = artist_id,
            country = country,
        }
    end

    local function fetch_json(url)
        local data, err = http_get(url, {
            timeout = timeout,
            allowed_hosts = ITunes.ALLOWED_API_HOSTS,
        })
        if type(data) == "table" and type(data.results) == "table" then
            any_responded = true
            return data.results, nil
        end
        if err then last_err = err end
        return nil, err
    end

    -- Priority strategy designed from real iTunes storefront behavior:
    -- 1. /search?entity=song returns true Apple Music popularity ranking, whereas
    --    /lookup?id=...&entity=song returns album/recent order (often missing hit songs).
    -- 2. For Mainland Chinese bands/artists (e.g. 声音玩具, 赵雷, 万能青年旅店),
    --    `cn` /search?entity=song often returns 0, while `us` /search?entity=song
    --    returns the exact Simplified Chinese Top 10 sorted by real popularity
    --    (with only artistName romanized, which we match via musicArtist artistId
    --    and restore to the Chinese artist name).
    -- 3. `hk` returns Traditional Chinese titles (hurting NetEase lyrics matching),
    --    so `hk` is kept strictly as a last resort after both `cn` and `us`.

    -- Separate preferred storefronts (non-hk first, hk last)
    local primary_countries = {}
    local fallback_countries = {}
    for _, c in ipairs(countries) do
        if c == "hk" and countries[1] ~= "hk" then
            fallback_countries[#fallback_countries + 1] = c
        else
            primary_countries[#primary_countries + 1] = c
        end
    end

    local cached_search = {}
    local best_partial = nil

    -- Stage 1: Direct popularity-ranked /search?entity=song on primary storefronts (cn, us)
    local primary_responded = false
    for _, country in ipairs(primary_countries) do
        local results = fetch_json(ITunes.build_search_url(clean_query, country, math.max(limit, 25), "song"))
        if results then
            primary_responded = true
            cached_search[country] = results
            local tracks, artist_info = ITunes.filter_artist_tracks(
                results, clean_query, expected_artist_id, country
            )
            if #tracks >= 5 then
                return finalize_result(tracks, artist_info.artist_name, artist_info.artist_id, country)
            elseif #tracks > 0 and (not best_partial or #tracks > #best_partial.tracks) then
                best_partial = finalize_result(tracks, artist_info.artist_name, artist_info.artist_id, country)
            end
        end
    end

    -- Short-circuit if every primary storefront failed at the transport layer
    if not primary_responded and #fallback_countries == 0 then
        return nil, last_err or "network_error"
    end

    -- Stage 2: Resolve authoritative artistId via musicArtist (on cn/us), then:
    --   2a. First re-filter already-fetched popularity-ranked /search results (e.g. `us`
    --       romanized "Soundtoy" / "Lei Zhao" -> Simplified Chinese Top 10 hits!).
    --   2b. Otherwise call /lookup on `cn` first (Simplified Chinese catalog), then `us`.
    if primary_responded then
        local entities = {}
        if expected_artist_id then
            entities[1] = { artist_id = tonumber(expected_artist_id), artist_name = clean_query }
        else
            for _, country in ipairs(primary_countries) do
                if cached_search[country] ~= nil then
                    local ares = fetch_json(ITunes.build_search_url(clean_query, country, 5, "musicArtist"))
                    if ares then
                        local matched = ITunes.match_artist_entities(ares, clean_query)
                        if #matched > 0 then
                            entities = matched
                            break
                        end
                    end
                end
            end
        end

        for idx = 1, math.min(2, #entities) do
            local ent = entities[idx]

            -- 2a: Re-match against already-fetched popularity-ranked search results (cn then us)
            for _, country in ipairs(primary_countries) do
                local sres = cached_search[country]
                if sres and #sres > 0 then
                    local tracks = ITunes.filter_artist_tracks(sres, clean_query, ent.artist_id, country)
                    if #tracks >= 5 then
                        return finalize_result(tracks, ent.artist_name, ent.artist_id, country)
                    elseif #tracks > 0 and (not best_partial or #tracks > #best_partial.tracks) then
                        best_partial = finalize_result(tracks, ent.artist_name, ent.artist_id, country)
                    end
                end
            end

            -- 2b: Lookup by artistId on cn first (Simplified Chinese), then us
            for _, country in ipairs(primary_countries) do
                if cached_search[country] ~= nil then
                    local lres = fetch_json(ITunes.build_lookup_url(ent.artist_id, country, math.max(limit, 25)))
                    if lres then
                        local tracks = ITunes.filter_artist_tracks(lres, clean_query, ent.artist_id, country)
                        if #tracks >= 5 then
                            return finalize_result(tracks, ent.artist_name, ent.artist_id, country)
                        elseif #tracks > 0 and (not best_partial or #tracks > #best_partial.tracks) then
                            best_partial = finalize_result(tracks, ent.artist_name, ent.artist_id, country)
                        end
                    end
                end
            end
        end
    end

    if best_partial then
        return best_partial
    end

    -- Stage 3: Last-resort fallback storefronts (e.g. hk) only if cn & us yielded 0 tracks
    for _, country in ipairs(fallback_countries) do
        local sres = fetch_json(ITunes.build_search_url(clean_query, country, limit, "song"))
        if sres then
            local tracks, artist_info = ITunes.filter_artist_tracks(sres, clean_query, expected_artist_id, country)
            if #tracks > 0 then
                return finalize_result(tracks, artist_info.artist_name, artist_info.artist_id, country)
            end
            local ares = fetch_json(ITunes.build_search_url(clean_query, country, 5, "musicArtist"))
            if ares then
                local entities = ITunes.match_artist_entities(ares, clean_query)
                for idx = 1, math.min(2, #entities) do
                    local ent = entities[idx]
                    local lres = fetch_json(ITunes.build_lookup_url(ent.artist_id, country, math.max(limit, 25)))
                    if lres then
                        local ltracks = ITunes.filter_artist_tracks(lres, clean_query, ent.artist_id, country)
                        if #ltracks > 0 then
                            return finalize_result(ltracks, ent.artist_name, ent.artist_id, country)
                        end
                    end
                end
            end
        end
    end

    if any_responded then
        return nil, "not_found"
    end
    return nil, last_err or "network_error"
end

function ITunes.validate_artist(artist_name, opts)
    local res, err = ITunes.search_tracks(artist_name, opts)
    if not res then
        return { ok = false, reason = err or "not_found" }
    end
    return {
        ok = true,
        artist_name = res.artist_name,
        artist_id = res.artist_id,
        country = res.country,
        tracks = res.tracks,
        track_count = #res.tracks,
    }
end

function ITunes.download_artwork(artwork_url_100, target_path, opts)
    opts = opts or {}
    local candidates = ITunes.artwork_candidates(artwork_url_100)
    if #candidates == 0 then
        return false, "no_artwork_url"
    end

    local downloader = opts.download_file or Http.download_file
    local tmp = target_path .. ".tmp"
    local last_err = "download_failed"

    for _, url in ipairs(candidates) do
        os.remove(tmp)
        local ok, err = downloader(url, tmp, {
            timeout = opts.timeout or Http.DEFAULT_TIMEOUT,
            allowed_hosts = ITunes.ALLOWED_ARTWORK_HOSTS,
            accept = "image/jpeg,image/png,*/*",
        })
        if ok and ITunes.is_valid_image_file(tmp) then
            local renamed, rerr = os.rename(tmp, target_path)
            if renamed then
                return true, url
            end
            os.remove(tmp)
            return false, rerr or "rename_error"
        end
        os.remove(tmp)
        last_err = err or "invalid_file"
    end

    return false, last_err
end

return ITunes
