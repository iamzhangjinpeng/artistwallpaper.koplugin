--[[
Lyrics fetcher (language-aware NetEase / LRCLIB with automatic fallback) and
popular/golden-quote selector for artistwallpaper.koplugin.

All LRC parsing, cleaning, filtering, and scoring functions are pure Lua 5.1
and can be unit tested offline without network or KOReader.
]]

local THIS_DIR = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local Http = dofile(THIS_DIR .. "http.lua")

local Lyrics = {}

Lyrics.LRCLIB_SEARCH_URL = "https://lrclib.net/api/search"
Lyrics.LRCLIB_GET_URL = "https://lrclib.net/api/get"
Lyrics.NETEASE_SEARCH_URL = "https://music.163.com/api/search/get/web"
Lyrics.NETEASE_LYRIC_URL = "https://music.163.com/api/song/lyric"

Lyrics.ALLOWED_LRCLIB_HOSTS = { "lrclib.net" }
Lyrics.ALLOWED_NETEASE_HOSTS = { "music.163.com", "music.netease.com" }
Lyrics.NETEASE_SEARCH_LIMIT = 8
Lyrics.NETEASE_MAX_CANDIDATES = 5

Lyrics.DEFAULT_WEIGHTS = {
    repeat_weight = 3.0,
    position_weight = 2.5,
    edge_penalty = -2.0,
    length_weight = 2.0,
    emotion_weight = 1.5,
    filler_penalty = -4.0,
    structure_weight = 1.2,
    top_candidate_pool = 3,
}

----------------------------------------------------------------------
-- UTF-8 & text utilities (pure Lua 5.1)
----------------------------------------------------------------------

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("\r", ""):gsub("[%z\1-\8\11-\31\127]", " "):match("^%s*(.-)%s*$")) or ""
end

-- Iterate UTF-8 codepoints and return total char count, CJK count, and unique non-space char count.
function Lyrics.utf8_stats(s)
    if type(s) ~= "string" then return 0, 0, 0 end
    local total, cjk, unique = 0, 0, 0
    local seen = {}
    local i, len = 1, #s
    while i <= len do
        local b = s:byte(i)
        local step, cp
        if b < 0x80 then
            step, cp = 1, b
        elseif b < 0xE0 and i + 1 <= len then
            step = 2
            cp = (b - 0xC0) * 64 + (s:byte(i + 1) - 0x80)
        elseif b < 0xF0 and i + 2 <= len then
            step = 3
            cp = (b - 0xE0) * 4096 + (s:byte(i + 1) - 0x80) * 64 + (s:byte(i + 2) - 0x80)
        elseif i + 3 <= len then
            step = 4
            cp = (b - 0xF0) * 262144 + (s:byte(i + 1) - 0x80) * 4096
                + (s:byte(i + 2) - 0x80) * 64 + (s:byte(i + 3) - 0x80)
        else
            step, cp = 1, b
        end
        total = total + 1
        -- CJK Unified Ideographs + Extensions + Kana + Hangul
        if (cp >= 0x4E00 and cp <= 0x9FFF)
            or (cp >= 0x3400 and cp <= 0x4DBF)
            or (cp >= 0x3040 and cp <= 0x30FF)
            or (cp >= 0xAC00 and cp <= 0xD7AF) then
            cjk = cjk + 1
        end
        if cp > 32 then
            if not seen[cp] then
                seen[cp] = true
                unique = unique + 1
            end
        end
        i = i + step
    end
    return total, cjk, unique
end

local CJK_PUNCT_LIST = {
    "，", "。", "！", "？", "、", "；", "：", "“", "”", "‘", "’",
    "（", "）", "《", "》", "【", "】", "…", "—", "·", "～", "　",
}

function Lyrics.normalize_line(text)
    local s = trim(text):lower()
    if s == "" then return "" end
    for _, p in ipairs(CJK_PUNCT_LIST) do
        s = s:gsub(p, " ")
    end
    s = s:gsub("[%p]", " ")
    s = s:gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
    return s
end

-- Clean song title for looser search queries (strips "(Live)", "(feat. ...)", " - Remastered").
function Lyrics.clean_track_title(title)
    local s = trim(title)
    s = s:gsub("%b()", " "):gsub("%b[]", " "):gsub("（.-）", " "):gsub("【.-】", " ")
    s = s:gsub("%s+%-%s+.*$", "")
    s = (s:gsub("%s+", " "):match("^%s*(.-)%s*$")) or ""
    return s ~= "" and s or trim(title)
end

----------------------------------------------------------------------
-- LRC & plain text parser
----------------------------------------------------------------------

local function strip_inline_tags(text)
    -- Remove karaoke inline word timestamps like <00:12.34> or <1234>
    local s = text:gsub("<%d%d?:%d%d[%.:%d]*>", "")
    s = s:gsub("<%d+>", "")
    return trim(s)
end

--[[
Parse synced LRC or plain lyrics into a list of entries:
  { { text = "...", time_sec = number|nil, orig_idx = number }, ... }
Returns entries, has_timestamps
]]
function Lyrics.parse_lyrics(raw_text)
    if type(raw_text) ~= "string" or raw_text == "" then
        return {}, false
    end

    local entries = {}
    local has_timestamps = false
    local raw_idx = 0

    for line in (raw_text .. "\n"):gmatch("(.-)\n") do
        raw_idx = raw_idx + 1
        local cleaned = trim(line)
        if cleaned ~= "" then
            -- Skip NetEase JSON-formatted credit lines like {"t":0,"c":[...]}
            if cleaned:sub(1, 1) == "{" and cleaned:sub(-1) == "}" then
                -- ignored
            else
                -- Extract all leading/inline [mm:ss.xx] or [mm:ss] timestamps
                local times = {}
                local body = cleaned:gsub("%[(%d%d?):(%d%d)([%.:]?%d*)%]", function(min_s, sec_s, frac_s)
                    local m = tonumber(min_s) or 0
                    local sec = tonumber(sec_s) or 0
                    local frac = 0
                    if frac_s and #frac_s > 1 and (frac_s:sub(1, 1) == "." or frac_s:sub(1, 1) == ":") then
                        local digits = frac_s:sub(2)
                        frac = (tonumber(digits) or 0) / (10 ^ #digits)
                    end
                    times[#times + 1] = m * 60 + sec + frac
                    return ""
                end)
                -- Remove LRC metadata tags like [ti:...], [ar:...], [al:...], [by:...], [offset:...]
                body = body:gsub("^%[%a+:.-%]%s*", "")
                body = strip_inline_tags(body)
                if body ~= "" then
                    if #times > 0 then
                        has_timestamps = true
                        for _, t in ipairs(times) do
                            entries[#entries + 1] = {
                                text = body,
                                time_sec = t,
                                orig_idx = raw_idx,
                            }
                        end
                    else
                        entries[#entries + 1] = {
                            text = body,
                            time_sec = nil,
                            orig_idx = raw_idx,
                        }
                    end
                end
            end
        end
    end

    if has_timestamps then
        table.sort(entries, function(a, b)
            local ta = a.time_sec or -1
            local tb = b.time_sec or -1
            if ta ~= tb then return ta < tb end
            return a.orig_idx < b.orig_idx
        end)
    end

    return entries, has_timestamps
end

----------------------------------------------------------------------
-- Hard filtering & line scoring
----------------------------------------------------------------------

-- Chinese role words are also common in real lyrics ("弹着吉他", "录音机", "演唱会"),
-- so they only mark a credit line when followed by a separator ("作词 : 阿肆",
-- "吉他：黄子君") or when they open the line ("版权所有").
local CREDIT_ROLE_WORDS = {
    "作词", "作曲", "编曲", "制作人", "制作", "混音", "母带", "录音",
    "吉他", "贝斯", "鼓手", "键盘", "弦乐", "和声", "配唱", "监制",
    "出品", "发行", "版权", "策划", "统筹", "文案", "封面", "鸣谢",
    "原唱", "翻唱", "演唱", "人声", "合声", "后期", "总监",
}

local CREDIT_KEYWORDS = {
    "词：", "曲：", "词:", "曲:", "词/", "曲/", "编：", "编:",
    "版权声明", "未经许可", "未经授权", "人工智能", "不得翻唱", "纯音乐", "请欣赏", "qq音乐", "网易云", "酷狗",
    "vocalist:", "keyboard:", "arrangement:", "orchestra:", "engineer:",
    "mixing/mastering", "audio editing:", "string arrangement",
    "lyrics by", "lyricist", "composed by", "composer", "arranged by",
    "arranger", "produced by", "producer", "mixed by", "mastered by",
    "recorded by", "guitar:", "bass:", "drums:", "vocal:", "piano:",
    "op:", "sp:", "op/", "sp/", "lrc by", "written by",
}

local EXACT_FILLERS = {
    ["啊"] = true, ["哦"] = true, ["嗯"] = true, ["诶"] = true, ["哎"] = true,
    ["呀"] = true, ["啦"] = true, ["哈"] = true, ["呵"] = true, ["喔"] = true,
    ["噢"] = true, ["呜"] = true, ["哇"] = true, ["嘿"] = true, ["喂"] = true,
    ["哟"] = true, ["耶"] = true, ["哒"] = true, ["唔"] = true,
    ["yeah"] = true, ["oh"] = true, ["ooh"] = true, ["oooh"] = true,
    ["ah"] = true, ["aah"] = true, ["uh"] = true, ["la"] = true,
    ["na"] = true, ["da"] = true, ["ha"] = true, ["hey"] = true,
    ["woah"] = true, ["whoa"] = true, ["mm"] = true, ["mmm"] = true,
    ["hmm"] = true, ["yay"] = true, ["yo"] = true, ["eh"] = true,
    ["ay"] = true, ["ayy"] = true, ["baby"] = true, ["babe"] = true,
}

local EMOTION_IMAGERY_WORDS = {
    -- Chinese poetic / emotional keywords
    "风", "雨", "夜", "光", "梦", "爱", "心", "泪", "海", "星",
    "月", "花", "雪", "城", "路", "云", "天", "春", "夏", "秋", "冬",
    "时间", "回忆", "温柔", "孤独", "青春", "世界", "远方", "拥抱",
    "告别", "错过", "遇见", "自由", "思念", "阳光", "黄昏", "清晨",
    "永远", "瞬间", "人间", "烟火", "银河", "宇宙", "秘密", "故事",
    "倔强", "勇敢", "希望", "遗憾", "成长", "奔跑", "微笑", "等待",
    -- English poetic / emotional keywords
    "love", "night", "dream", "heart", "light", "rain", "wind", "time",
    "sky", "stars", "forever", "remember", "alone", "home", "world",
    "smile", "tears", "shadow", "sun", "moon", "ocean", "fire", "free",
    "hold", "falling", "waiting", "broken", "beautiful", "memory", "soul",
}

local function is_pure_filler_chant(norm)
    if norm == "" then return true end
    if EXACT_FILLERS[norm] then return true end

    -- Space-separated tokens (Latin or spaced CJK)
    local tokens = {}
    for w in norm:gmatch("%S+") do
        tokens[#tokens + 1] = w
    end
    if #tokens >= 2 then
        local all_filler = true
        for _, w in ipairs(tokens) do
            if not EXACT_FILLERS[w] then
                all_filler = false
                break
            end
        end
        if all_filler then return true end
    end

    -- Repeated CJK filler syllables without spaces, e.g. "啦啦啦啦", "呜呜呜", "啊啊啊"
    local stripped = norm
    local cjk_fillers = {
        "啦", "啊", "哦", "嗯", "呜", "哈", "呵", "哒", "呀", "喔", "噢", "嘿", "哟", "耶",
    }
    for _, f in ipairs(cjk_fillers) do
        stripped = stripped:gsub(f, "")
    end
    stripped = stripped:gsub("%s+", "")
    if stripped == "" then return true end

    return false
end

local function is_url_or_symbol_line(text, norm)
    local lower = text:lower()
    if lower:find("http://", 1, true) or lower:find("https://", 1, true)
        or lower:find("www.", 1, true) or lower:find(".com", 1, true) then
        return true
    end
    if norm == "" then return true end
    -- Only digits and spaces
    if norm:match("^[%d%s]+$") then return true end
    return false
end

local function is_credit_line(text, idx, meta)
    local lower = text:lower()
    for _, kw in ipairs(CREDIT_KEYWORDS) do
        if lower:find(kw, 1, true) then
            return true
        end
    end
    local has_separator = text:find("：", 1, true) or text:find(":", 1, true)
        or text:find("/", 1, true) or text:find("／", 1, true)
    for _, kw in ipairs(CREDIT_ROLE_WORDS) do
        local pos = text:find(kw, 1, true)
        if pos and (pos == 1 or has_separator) then
            return true
        end
    end
    -- Skip short "角色：xxx" or "Role: Name" credit lines in the opening section
    if idx <= 10 then
        local cn_colon = text:find("：", 1, true)
        if cn_colon and cn_colon > 1 and cn_colon <= 16 then
            local prefix = trim(text:sub(1, cn_colon - 1))
            if prefix ~= "" and not (prefix:find("%s")
                or prefix:find("，", 1, true)
                or prefix:find("。", 1, true)
                or prefix:find("！", 1, true)
                or prefix:find("？", 1, true)) then
                return true
            end
        end
        local en_prefix = text:match("^%s*([%a][%a%s%-/]+):%s*%S")
        if en_prefix and #en_prefix <= 18 then
            return true
        end
    end
    -- Skip opening "<song> - <artist>" header line common in NetEase LRC
    if idx <= 3 and meta then
        local norm = Lyrics.normalize_line(text)
        local t = Lyrics.normalize_line(meta.track_name or "")
        local a = Lyrics.normalize_line(meta.artist_name or "")
        if t ~= "" and a ~= "" and norm:find(t, 1, true) and norm:find(a, 1, true) then
            return true
        end
    end
    return false
end

function Lyrics.is_filtered_line(text, idx, meta, strict)
    if strict == nil then strict = true end
    local norm = Lyrics.normalize_line(text)
    if is_url_or_symbol_line(text, norm) then return true end
    if is_credit_line(text, idx or 99, meta) then return true end
    if is_pure_filler_chant(norm) then return true end

    local total_chars, cjk_chars = Lyrics.utf8_stats(text)
    local is_cjk = (cjk_chars >= 2) or (total_chars > 0 and cjk_chars / total_chars >= 0.3)

    if is_cjk then
        local max_cjk = strict and 20 or 32
        local min_cjk = strict and 2 or 1
        if total_chars > max_cjk or total_chars < min_cjk then
            return true
        end
    else
        local max_latin = strict and 56 or 80
        local words = 0
        for _ in norm:gmatch("%S+") do words = words + 1 end
        if total_chars > max_latin or (strict and words < 2) then
            return true
        end
    end

    return false
end

local function count_imagery_hits(text, is_cjk)
    local lower = text:lower()
    local hits = 0
    for _, kw in ipairs(EMOTION_IMAGERY_WORDS) do
        local kw_is_ascii = kw:match("^[a-z]+$") ~= nil
        if kw_is_ascii then
            if not is_cjk then
                local padded = " " .. lower .. " "
                if padded:find("[^a-z]" .. kw .. "[^a-z]") then
                    hits = hits + 1
                end
            end
        else
            if lower:find(kw, 1, true) then
                hits = hits + 1
            end
        end
        if hits >= 2 then break end
    end
    return hits
end

local function has_excessive_filler(text, norm, total_chars, unique_chars)
    local lower = norm
    local filler_patterns = { "啦啦", "呜呜", "哈哈", "哒哒", "oh oh", "na na", "la la", "yeah yeah", "da da" }
    for _, pat in ipairs(filler_patterns) do
        if lower:find(pat, 1, true) then
            return true
        end
    end
    if total_chars >= 6 and (unique_chars / total_chars) < 0.42 then
        return true
    end
    return false
end

local function merge_weights(custom)
    local w = {}
    for k, v in pairs(Lyrics.DEFAULT_WEIGHTS) do
        w[k] = v
    end
    if type(custom) == "table" then
        for k, v in pairs(custom) do
            if type(v) == "number" then w[k] = v end
        end
    end
    return w
end

--[[
Select the best 2..4 consecutive lyrics lines from raw LRC or plain text.

opts:
  preferred_lines   2, 3, 4, or "auto" (default 3)
  weights           scoring weights table (optional)
  meta              { track_name, artist_name } (optional, helps strip header line)
  deterministic     boolean (if true, always return #1 candidate; else random from Top 3)
  rng               function(min, max) for reproducible tests

Returns:
  {
    lines = { "line1", "line2", ... },
    text = "line1\nline2\n...",
    score = number,
    is_fallback = boolean,
  } or nil if no usable lyrics exist.
]]
function Lyrics.select_best_lyrics(raw_text, opts)
    opts = opts or {}
    local entries, has_timestamps = Lyrics.parse_lyrics(raw_text)
    if #entries == 0 then return nil end

    local weights = merge_weights(opts.weights)
    local meta = opts.meta

    -- Step 1: Hard filter
    local valid = {}
    local max_time = 0
    for idx, entry in ipairs(entries) do
        if entry.time_sec and entry.time_sec > max_time then
            max_time = entry.time_sec
        end
        if not Lyrics.is_filtered_line(entry.text, idx, meta, true) then
            local norm = Lyrics.normalize_line(entry.text)
            local total_chars, cjk_chars, unique_chars = Lyrics.utf8_stats(entry.text)
            local is_cjk = (cjk_chars >= 2) or (total_chars > 0 and cjk_chars / total_chars >= 0.3)
            valid[#valid + 1] = {
                text = entry.text,
                norm = norm,
                time_sec = entry.time_sec,
                orig_idx = idx,
                total_chars = total_chars,
                cjk_chars = cjk_chars,
                unique_chars = unique_chars,
                is_cjk = is_cjk,
            }
        end
    end

    -- Fallback: if strict filtering left < 2 lines, relax and take middle 2~3 lines
    if #valid < 2 then
        local relaxed = {}
        for idx, entry in ipairs(entries) do
            if not Lyrics.is_filtered_line(entry.text, idx, meta, false) then
                relaxed[#relaxed + 1] = entry.text
            end
        end
        if #relaxed == 0 then return nil end
        local count = math.min(#relaxed, 3)
        local start_idx = math.max(1, math.floor((#relaxed - count) / 2) + 1)
        local fallback_lines = {}
        for i = start_idx, math.min(#relaxed, start_idx + count - 1) do
            fallback_lines[#fallback_lines + 1] = relaxed[i]
        end
        return {
            lines = fallback_lines,
            text = table.concat(fallback_lines, "\n"),
            score = 0,
            is_fallback = true,
        }
    end

    -- Step 2: Frequency statistics (single lines and consecutive couplets)
    local line_freq = {}
    local pair_freq = {}
    for i, item in ipairs(valid) do
        line_freq[item.norm] = (line_freq[item.norm] or 0) + 1
        if i < #valid then
            local pk = item.norm .. "\0" .. valid[i + 1].norm
            pair_freq[pk] = (pair_freq[pk] or 0) + 1
        end
    end

    -- Step 3: Score each valid line
    local n_valid = #valid
    for i, item in ipairs(valid) do
        local s = 0
        local freq = line_freq[item.norm] or 1
        item.freq = freq

        -- Repetition bonus (chorus / hook)
        if freq >= 2 then
            s = s + math.min(freq - 1, 3) * weights.repeat_weight
        end

        -- Position weight
        local pos
        if has_timestamps and item.time_sec and max_time > 0 then
            pos = item.time_sec / max_time
        else
            pos = (i - 0.5) / n_valid
        end
        item.pos = pos
        if pos >= 0.25 and pos <= 0.78 then
            s = s + weights.position_weight
        elseif pos < 0.10 or pos > 0.92 then
            s = s + weights.edge_penalty
        end

        -- Length & phrasing weight
        if item.is_cjk then
            if item.total_chars >= 6 and item.total_chars <= 16 then
                s = s + weights.length_weight
            elseif (item.total_chars >= 4 and item.total_chars <= 5)
                or (item.total_chars >= 17 and item.total_chars <= 20) then
                s = s + weights.length_weight * 0.45
            else
                s = s - 1.0
            end
        else
            if item.total_chars >= 18 and item.total_chars <= 48 then
                s = s + weights.length_weight
            elseif (item.total_chars >= 10 and item.total_chars < 18)
                or (item.total_chars > 48 and item.total_chars <= 56) then
                s = s + weights.length_weight * 0.45
            end
        end

        -- Emotion / imagery bonus
        local imagery = count_imagery_hits(item.text, item.is_cjk)
        if imagery > 0 then
            s = s + imagery * 0.5 * weights.emotion_weight
        end

        -- Filler / low-diversity penalty
        if has_excessive_filler(item.text, item.norm, item.total_chars, item.unique_chars) then
            s = s + weights.filler_penalty
        end

        item.score = s
    end

    -- Step 4: Score consecutive windows of 2..4 lines
    local pref = opts.preferred_lines
    local window_sizes
    if pref == 2 or pref == 3 or pref == 4 then
        window_sizes = { math.min(pref, n_valid) }
        if n_valid < pref and n_valid >= 2 then
            window_sizes = { n_valid }
        end
    else
        window_sizes = {}
        for k = 2, math.min(4, n_valid) do
            window_sizes[#window_sizes + 1] = k
        end
    end

    local candidates = {}
    for _, k in ipairs(window_sizes) do
        for start_i = 1, n_valid - k + 1 do
            local sum_score = 0
            local min_len, max_len = math.huge, 0
            local distinct = {}
            local distinct_count = 0
            local broken_gap = false
            local couplet_repeats = 0
            local lines = {}
            local norms = {}

            for j = start_i, start_i + k - 1 do
                local item = valid[j]
                sum_score = sum_score + item.score
                lines[#lines + 1] = item.text
                norms[#norms + 1] = item.norm
                if item.total_chars < min_len then min_len = item.total_chars end
                if item.total_chars > max_len then max_len = item.total_chars end
                if not distinct[item.norm] then
                    distinct[item.norm] = true
                    distinct_count = distinct_count + 1
                end
                if j < start_i + k - 1 then
                    local next_item = valid[j + 1]
                    -- Check continuity: avoid spanning across huge instrumental solos or filtered credit gaps
                    if next_item.orig_idx - item.orig_idx > 3 then
                        broken_gap = true
                    end
                    if has_timestamps and item.time_sec and next_item.time_sec then
                        if (next_item.time_sec - item.time_sec) > 18 then
                            broken_gap = true
                        end
                    end
                    local pk = item.norm .. "\0" .. next_item.norm
                    if (pair_freq[pk] or 0) >= 2 then
                        couplet_repeats = couplet_repeats + 1
                    end
                end
            end

            local block_score = sum_score / k
            if broken_gap then
                block_score = block_score - 3.5
            end
            if couplet_repeats > 0 then
                block_score = block_score + math.min(couplet_repeats, 2) * weights.repeat_weight * 0.55
            end
            -- Balanced line lengths look cleaner on e-ink wallpapers
            local spread_limit = valid[start_i].is_cjk and 6 or 18
            if (max_len - min_len) <= spread_limit then
                block_score = block_score + weights.structure_weight
            end
            -- Penalize blocks made of identical repeated lines
            if distinct_count == 1 then
                block_score = block_score - 4.0
            elseif distinct_count < k then
                block_score = block_score - 1.2
            end
            -- Slight natural preference for 2-3 lines in "auto" mode so layout breathes nicely
            if pref == "auto" and (k == 2 or k == 3) then
                block_score = block_score + 0.3
            end

            candidates[#candidates + 1] = {
                lines = lines,
                norm_key = table.concat(norms, "\n"),
                text = table.concat(lines, "\n"),
                start_i = start_i,
                end_i = start_i + k - 1,
                score = block_score,
            }
        end
    end

    if #candidates == 0 then return nil end

    table.sort(candidates, function(a, b)
        if math.abs(a.score - b.score) > 1e-6 then
            return a.score > b.score
        end
        return a.start_i < b.start_i
    end)

    -- Deduplicate identical normalized blocks (e.g. same chorus appearing twice)
    local unique_top = {}
    local seen_blocks = {}
    local pool_limit = math.max(1, math.floor(weights.top_candidate_pool or 3))
    for _, cand in ipairs(candidates) do
        if not seen_blocks[cand.norm_key] then
            seen_blocks[cand.norm_key] = true
            unique_top[#unique_top + 1] = cand
            if #unique_top >= pool_limit then break end
        end
    end

    local chosen
    if opts.deterministic or #unique_top == 1 then
        chosen = unique_top[1]
    else
        -- Keep only candidates reasonably close to the top score so random pick never drops quality
        local best_score = unique_top[1].score
        local viable = { unique_top[1] }
        for i = 2, #unique_top do
            if best_score - unique_top[i].score <= 2.5 then
                viable[#viable + 1] = unique_top[i]
            end
        end
        local rand_fn = opts.rng or math.random
        chosen = viable[rand_fn(1, #viable)]
    end

    return {
        lines = chosen.lines,
        text = chosen.text,
        score = chosen.score,
        is_fallback = false,
    }
end

----------------------------------------------------------------------
-- LRCLIB & NetEase network fetchers
----------------------------------------------------------------------

local function match_similarity(a, b)
    local na = Lyrics.normalize_line(a)
    local nb = Lyrics.normalize_line(b)
    if na == "" or nb == "" then return 0 end
    if na == nb then return 100 end
    if na:find(nb, 1, true) or nb:find(na, 1, true) then return 70 end
    return 0
end

-- Pick the best entry from LRCLIB /api/search array.
function Lyrics.pick_lrclib_entry(results, artist_name, track_name, duration_ms)
    if type(results) ~= "table" or #results == 0 then return nil end
    local target_sec = duration_ms and duration_ms > 0 and (duration_ms / 1000) or nil
    local clean_title = Lyrics.clean_track_title(track_name)

    local best, best_score = nil, -1
    for _, item in ipairs(results) do
        if type(item) == "table" and not item.instrumental then
            local synced = type(item.syncedLyrics) == "string" and trim(item.syncedLyrics) ~= ""
            local plain = type(item.plainLyrics) == "string" and trim(item.plainLyrics) ~= ""
            if synced or plain then
                local score = 0
                local title_sim = math.max(
                    match_similarity(track_name, item.trackName or ""),
                    match_similarity(clean_title, item.trackName or "")
                )
                local artist_sim = match_similarity(artist_name, item.artistName or "")
                score = score + title_sim * 1.2 + artist_sim
                if synced then score = score + 30 end
                if target_sec and tonumber(item.duration) then
                    local diff = math.abs(tonumber(item.duration) - target_sec)
                    if diff > 30 and artist_sim == 0 then goto continue end
                    if diff <= 3 then score = score + 20
                    elseif diff <= 10 then score = score + 10
                    elseif diff > 30 then score = score - 20 end
                end
                if title_sim > 0 and score > best_score then
                    best_score = score
                    best = item
                end
                ::continue::
            end
        end
    end

    if not best then return nil end
    if type(best.syncedLyrics) == "string" and trim(best.syncedLyrics) ~= "" then
        return best.syncedLyrics, "lrclib_synced"
    end
    return best.plainLyrics, "lrclib_plain"
end

function Lyrics.fetch_from_lrclib(artist_name, track_name, opts)
    opts = opts or {}
    local http_get = opts.http_get or Http.get_json
    local timeout = opts.timeout or Http.DEFAULT_TIMEOUT
    local clean_title = Lyrics.clean_track_title(track_name)

    local queries = {
        { artist = artist_name, track = track_name },
    }
    if clean_title ~= trim(track_name) then
        queries[#queries + 1] = { artist = artist_name, track = clean_title }
    end

    for _, q in ipairs(queries) do
        local url = string.format("%s?artist_name=%s&track_name=%s",
            Lyrics.LRCLIB_SEARCH_URL,
            Http.url_encode(q.artist or ""),
            Http.url_encode(q.track or ""))
        local data, err = http_get(url, {
            timeout = timeout,
            allowed_hosts = Lyrics.ALLOWED_LRCLIB_HOSTS,
        })
        if type(data) == "table" and #data > 0 then
            local raw, source = Lyrics.pick_lrclib_entry(data, artist_name, track_name, opts.duration_ms)
            if raw then return raw, source end
        elseif err and err == "timeout" then
            -- Continue to fallback instead of burning budget
            return nil, "timeout"
        end
    end

    return nil, "not_found"
end

-- Check if a string contains Chinese Han ideographs (U+4E00..U+9FFF / U+3400..U+4DBF).
function Lyrics.has_chinese(s)
    if type(s) ~= "string" or s == "" then return false end
    local i, len = 1, #s
    while i <= len do
        local b = s:byte(i)
        if b < 0x80 then
            i = i + 1
        elseif b < 0xE0 and i + 1 <= len then
            i = i + 2
        elseif b < 0xF0 and i + 2 <= len then
            local cp = (b - 0xE0) * 4096 + (s:byte(i + 1) - 0x80) * 64 + (s:byte(i + 2) - 0x80)
            if (cp >= 0x4E00 and cp <= 0x9FFF) or (cp >= 0x3400 and cp <= 0x4DBF) then
                return true
            end
            i = i + 3
        elseif i + 3 <= len then
            i = i + 4
        else
            i = i + 1
        end
    end
    return false
end

-- Determine ordered lyrics source list based on mode ("auto" | "netease" | "lrclib").
-- In "auto" mode: Chinese tracks prefer NetEase -> LRCLIB; non-Chinese prefer LRCLIB -> NetEase.
function Lyrics.resolve_source_order(track, mode)
    mode = mode or "auto"
    if mode == "netease" then
        return { "netease", "lrclib" }
    elseif mode == "lrclib" then
        return { "lrclib", "netease" }
    end
    local is_zh = type(track) == "table" and (
        Lyrics.has_chinese(track.track_name) or Lyrics.has_chinese(track.artist_name)
    )
    if is_zh then
        return { "netease", "lrclib" }
    end
    return { "lrclib", "netease" }
end

-- Rank up to `max_count` matching NetEase song IDs from search response.
-- NetEase sometimes returns empty `lrc.lyric` for copyright-locked studio IDs
-- while a sibling edition/live ID in the same search result carries full LRC.
function Lyrics.rank_netease_song_ids(search_data, artist_name, track_name, max_count, duration_ms)
    if type(search_data) ~= "table" or type(search_data.result) ~= "table" then return {} end
    local songs = search_data.result.songs
    if type(songs) ~= "table" or #songs == 0 then return {} end

    local clean_title = Lyrics.clean_track_title(track_name)
    local has_artist_query = trim(artist_name) ~= ""
    local target_ms = tonumber(duration_ms)
    if target_ms and target_ms <= 0 then target_ms = nil end
    local scored = {}

    for idx, song in ipairs(songs) do
        if type(song) == "table" and song.id then
            local title_sim = math.max(
                match_similarity(track_name, song.name or ""),
                match_similarity(clean_title, song.name or "")
            )
            -- NetEase often stores the English / alternate title only in transNames or alias
            -- (e.g. name="逝去的歌", transNames={"Song of lost"}).
            for _, key in ipairs({ "transNames", "alias" }) do
                if type(song[key]) == "table" then
                    for _, alt in ipairs(song[key]) do
                        if type(alt) == "string" then
                            title_sim = math.max(title_sim,
                                match_similarity(track_name, alt),
                                match_similarity(clean_title, alt))
                        end
                    end
                end
            end
            local artist_sim = 0
            if type(song.artists) == "table" then
                for _, ar in ipairs(song.artists) do
                    artist_sim = math.max(artist_sim, match_similarity(artist_name, ar.name or ""))
                end
            end
            -- Cross-language titles (iTunes en vs NetEase zh): same artist and a near-identical
            -- duration (<= 2s) identifies the same studio recording.
            local song_ms = tonumber(song.duration or song.dt)
            if title_sim == 0 and target_ms and song_ms and artist_sim > 0
                and math.abs(song_ms - target_ms) <= 2000 then
                title_sim = 80
            end
            -- When artist name is known, require artist match so deeper probing (up to 5)
            -- never drifts onto unrelated covers with the same song title.
            if title_sim > 0 and (not has_artist_query or artist_sim > 0) then
                scored[#scored + 1] = {
                    id = song.id,
                    score = title_sim * 1.2 + artist_sim - idx * 2,
                    idx = idx,
                }
            end
        end
    end

    table.sort(scored, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return a.idx < b.idx
    end)

    local ids = {}
    local seen = {}
    local limit = max_count or Lyrics.NETEASE_MAX_CANDIDATES
    for _, item in ipairs(scored) do
        if not seen[item.id] then
            seen[item.id] = true
            ids[#ids + 1] = item.id
            if #ids >= limit then break end
        end
    end
    return ids
end

function Lyrics.pick_netease_song_id(search_data, artist_name, track_name, duration_ms)
    local ids = Lyrics.rank_netease_song_ids(search_data, artist_name, track_name, 1, duration_ms)
    return ids[1]
end

function Lyrics.fetch_from_netease(artist_name, track_name, opts)
    opts = opts or {}
    local http_get = opts.http_get or Http.get_json
    local timeout = opts.timeout or Http.DEFAULT_TIMEOUT
    local max_candidates = opts.max_candidates or Lyrics.NETEASE_MAX_CANDIDATES
    local clean_title = Lyrics.clean_track_title(track_name)
    local keyword = trim((artist_name or "") .. " " .. clean_title)
    if keyword == "" then return nil, "empty_query" end

    local headers = {
        ["Referer"] = "https://music.163.com/",
    }

    local search_url = string.format("%s?s=%s&type=1&limit=%d&offset=0",
        Lyrics.NETEASE_SEARCH_URL, Http.url_encode(keyword), Lyrics.NETEASE_SEARCH_LIMIT)
    local search_data, err = http_get(search_url, {
        timeout = timeout,
        allowed_hosts = Lyrics.ALLOWED_NETEASE_HOSTS,
        headers = headers,
    })
    if not search_data then
        return nil, err or "network_error"
    end

    local song_ids = Lyrics.rank_netease_song_ids(
        search_data, artist_name, track_name, max_candidates, opts.duration_ms)
    if #song_ids == 0 and trim(artist_name) ~= "" and tonumber(opts.duration_ms) then
        -- Title differs across languages: list the artist's songs and match by duration.
        local artist_url = string.format("%s?s=%s&type=1&limit=%d&offset=0",
            Lyrics.NETEASE_SEARCH_URL, Http.url_encode(trim(artist_name)), 30)
        local artist_data = http_get(artist_url, {
            timeout = timeout,
            allowed_hosts = Lyrics.ALLOWED_NETEASE_HOSTS,
            headers = headers,
        })
        if artist_data then
            song_ids = Lyrics.rank_netease_song_ids(
                artist_data, artist_name, track_name, max_candidates, opts.duration_ms)
        end
    end
    if #song_ids == 0 then
        return nil, "not_found"
    end

    local last_err = "not_found"
    for _, song_id in ipairs(song_ids) do
        local lyric_url = string.format("%s?id=%s&lv=1&kv=1&tv=-1",
            Lyrics.NETEASE_LYRIC_URL, Http.url_encode(tostring(song_id)))
        local lyric_data, lerr = http_get(lyric_url, {
            timeout = timeout,
            allowed_hosts = Lyrics.ALLOWED_NETEASE_HOSTS,
            headers = headers,
        })
        if type(lyric_data) == "table" then
            local raw = lyric_data.lrc and lyric_data.lrc.lyric
            if type(raw) ~= "string" or trim(raw) == "" then
                raw = lyric_data.klyric and lyric_data.klyric.lyric
            end
            if type(raw) == "string" and trim(raw) ~= "" then
                return raw, "netease"
            end
        elseif lerr then
            last_err = lerr
            -- Stop probing immediately on transport failure instead of stalling 5x.
            if lerr == "timeout" or lerr == "network_error" then break end
        end
    end

    return nil, last_err
end

--[[
High-level lyrics fetch + golden-line selection.
Order is controlled by opts.source_mode ("auto" | "netease" | "lrclib"):
- "auto": Chinese tracks try NetEase -> LRCLIB; non-Chinese try LRCLIB -> NetEase.
- "netease": NetEase -> LRCLIB.
- "lrclib": LRCLIB -> NetEase.
]]
function Lyrics.fetch_and_select(track, opts)
    opts = opts or {}
    if type(track) ~= "table" then return nil, "bad_track" end

    local artist_name = track.artist_name or ""
    local track_name = track.track_name or ""
    local fetch_opts = {
        timeout = opts.timeout,
        duration_ms = track.duration_ms,
        http_get = opts.http_get,
        max_candidates = opts.max_candidates,
    }

    local order = Lyrics.resolve_source_order(track, opts.source_mode)
    local last_err = "not_found"
    for _, provider in ipairs(order) do
        local raw, source
        if provider == "netease" then
            raw, source = Lyrics.fetch_from_netease(artist_name, track_name, fetch_opts)
        else
            raw, source = Lyrics.fetch_from_lrclib(artist_name, track_name, fetch_opts)
        end
        if raw then
            local selected = Lyrics.select_best_lyrics(raw, {
                preferred_lines = opts.preferred_lines,
                weights = opts.weights,
                meta = { track_name = track_name, artist_name = artist_name },
                deterministic = opts.deterministic,
                rng = opts.rng,
            })
            if selected then
                selected.source = source
                return selected
            end
            last_err = "no_usable_lines"
        elseif source then
            last_err = source
        end
    end

    return nil, last_err
end

return Lyrics
