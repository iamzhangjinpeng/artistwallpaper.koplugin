--[[
HTTP & JSON helper for artistwallpaper.koplugin.

Pure Lua 5.1 / LuaJIT compatible:
- Uses KOReader's dkjson / rapidjson when available, with a pure-Lua RFC 8259
  JSON encoder/decoder fallback for offline unit tests.
- Uses LuaSocket / LuaSec (socket.http / ssl.https) with explicit timeouts via
  socketutil, bounded response sizes, and controlled redirect following.
]]

local Http = {}

Http.USER_AGENT = "artistwallpaper.koplugin/0.1.0 (KOReader; +https://github.com/iamzhangjinpeng/artistwallpaper.koplugin)"
Http.DEFAULT_TIMEOUT = 15
Http.MAX_JSON_BYTES = 1024 * 1024 -- 1 MB
Http.MAX_IMAGE_BYTES = 8 * 1024 * 1024 -- 8 MB
Http.MIN_IMAGE_BYTES = 512
Http.MAX_REDIRECTS = 3

----------------------------------------------------------------------
-- URL encoding & host helpers
----------------------------------------------------------------------

function Http.url_encode(str)
    if str == nil then return "" end
    local s = tostring(str)
    return (s:gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

function Http.extract_host(url)
    if type(url) ~= "string" then return nil end
    local host = url:match("^https?://([^/?#]+)")
    if not host then return nil end
    if host:find("@", 1, true) then return nil end
    host = host:lower():gsub(":%d+$", "")
    if host == "" then return nil end
    return host
end

function Http.host_matches(host, allowed_patterns)
    if type(host) ~= "string" or host == "" then return false end
    if not allowed_patterns then return true end
    for _, pattern in ipairs(allowed_patterns) do
        if pattern:sub(1, 1) == "." then
            local suffix = pattern
            if #host > #suffix and host:sub(-#suffix) == suffix then
                return true
            end
        elseif host == pattern then
            return true
        end
    end
    return false
end

function Http.resolve_redirect(base_url, location)
    if type(location) ~= "string" or location == "" then return nil end
    location = location:match("^%s*(.-)%s*$")
    if location:match("^https?://") then
        return location
    elseif location:match("^//") then
        local scheme = base_url:match("^(https?:)") or "https:"
        return scheme .. location
    elseif location:match("^/") then
        local origin = base_url:match("^(https?://[^/?#]+)")
        return origin and (origin .. location) or nil
    end
    return nil
end

----------------------------------------------------------------------
-- UTF-8 helper (for pure-Lua JSON fallback)
----------------------------------------------------------------------

local function codepoint_to_utf8(cp)
    if cp <= 0x7F then
        return string.char(cp)
    elseif cp <= 0x7FF then
        return string.char(
            0xC0 + math.floor(cp / 0x40),
            0x80 + (cp % 0x40)
        )
    elseif cp <= 0xFFFF then
        return string.char(
            0xE0 + math.floor(cp / 0x1000),
            0x80 + (math.floor(cp / 0x40) % 0x40),
            0x80 + (cp % 0x40)
        )
    elseif cp <= 0x10FFFF then
        return string.char(
            0xF0 + math.floor(cp / 0x40000),
            0x80 + (math.floor(cp / 0x1000) % 0x40),
            0x80 + (math.floor(cp / 0x40) % 0x40),
            0x80 + (cp % 0x40)
        )
    end
    return ""
end

----------------------------------------------------------------------
-- JSON encode / decode (dkjson -> rapidjson -> pure-Lua fallback)
----------------------------------------------------------------------

local function json_escape_str(value)
    local escaped = tostring(value):gsub('[%z\1-\31\\"]', function(char)
        if char == '"' then return '\\"' end
        if char == "\\" then return "\\\\" end
        if char == "\b" then return "\\b" end
        if char == "\f" then return "\\f" end
        if char == "\n" then return "\\n" end
        if char == "\r" then return "\\r" end
        if char == "\t" then return "\\t" end
        return string.format("\\u%04x", char:byte())
    end)
    return '"' .. escaped .. '"'
end

local function is_array(tbl)
    local count = 0
    local max_idx = 0
    for k in pairs(tbl) do
        if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
            return false, 0
        end
        count = count + 1
        if k > max_idx then max_idx = k end
    end
    if count == 0 then return true, 0 end
    return max_idx == count, count
end

local function fallback_encode(val, seen)
    local t = type(val)
    if val == nil then
        return "null"
    elseif t == "boolean" then
        return val and "true" or "false"
    elseif t == "number" then
        if val ~= val or val == math.huge or val == -math.huge then
            return "null"
        end
        if math.floor(val) == val and math.abs(val) < 9007199254740992 then
            return string.format("%.0f", val)
        end
        return tostring(val)
    elseif t == "string" then
        return json_escape_str(val)
    elseif t == "table" then
        seen = seen or {}
        if seen[val] then error("circular reference in json_encode") end
        seen[val] = true
        local arr, n = is_array(val)
        local parts = {}
        if arr and (n > 0 or val.__is_array) then
            for i = 1, n do
                parts[i] = fallback_encode(val[i], seen)
            end
            seen[val] = nil
            return "[" .. table.concat(parts, ",") .. "]"
        else
            local keys = {}
            for k in pairs(val) do
                if type(k) == "string" and k ~= "__is_array" then
                    keys[#keys + 1] = k
                end
            end
            table.sort(keys)
            for _, k in ipairs(keys) do
                parts[#parts + 1] = json_escape_str(k) .. ":" .. fallback_encode(val[k], seen)
            end
            seen[val] = nil
            return "{" .. table.concat(parts, ",") .. "}"
        end
    end
    return "null"
end

local function fallback_decode(str)
    if type(str) ~= "string" then return nil, "not a string" end
    local pos = 1
    local len = #str

    local function skip_ws()
        while pos <= len do
            local b = str:byte(pos)
            if b == 32 or b == 9 or b == 10 or b == 13 then
                pos = pos + 1
            else
                break
            end
        end
    end

    local parse_value

    local function parse_string()
        pos = pos + 1 -- skip opening quote
        local chunks = {}
        while pos <= len do
            local c = str:sub(pos, pos)
            if c == '"' then
                pos = pos + 1
                return table.concat(chunks)
            elseif c == "\\" then
                pos = pos + 1
                local esc = str:sub(pos, pos)
                pos = pos + 1
                if esc == '"' or esc == "\\" or esc == "/" then
                    chunks[#chunks + 1] = esc
                elseif esc == "b" then chunks[#chunks + 1] = "\b"
                elseif esc == "f" then chunks[#chunks + 1] = "\f"
                elseif esc == "n" then chunks[#chunks + 1] = "\n"
                elseif esc == "r" then chunks[#chunks + 1] = "\r"
                elseif esc == "t" then chunks[#chunks + 1] = "\t"
                elseif esc == "u" then
                    local hex = str:sub(pos, pos + 3)
                    if not hex:match("^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]$") then
                        error("invalid unicode escape")
                    end
                    local cp = tonumber(hex, 16)
                    pos = pos + 4
                    if cp >= 0xD800 and cp <= 0xDBFF and str:sub(pos, pos + 1) == "\\u" then
                        local hex2 = str:sub(pos + 2, pos + 5)
                        local low = tonumber(hex2, 16)
                        if low and low >= 0xDC00 and low <= 0xDFFF then
                            cp = 0x10000 + (cp - 0xD800) * 0x400 + (low - 0xDC00)
                            pos = pos + 6
                        end
                    end
                    chunks[#chunks + 1] = codepoint_to_utf8(cp)
                else
                    error("invalid escape: " .. tostring(esc))
                end
            else
                local next_special = str:find('["\\]', pos)
                if not next_special then error("unterminated string") end
                chunks[#chunks + 1] = str:sub(pos, next_special - 1)
                pos = next_special
            end
        end
        error("unterminated string")
    end

    local function parse_number()
        local num_str = str:match("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos)
        if not num_str or num_str == "" then error("invalid number") end
        local n = tonumber(num_str)
        if not n then error("invalid number: " .. num_str) end
        pos = pos + #num_str
        return n
    end

    local function parse_array()
        pos = pos + 1 -- skip '['
        local arr = {}
        skip_ws()
        if str:sub(pos, pos) == "]" then
            pos = pos + 1
            return arr
        end
        while true do
            skip_ws()
            arr[#arr + 1] = parse_value()
            skip_ws()
            local ch = str:sub(pos, pos)
            if ch == "]" then
                pos = pos + 1
                return arr
            elseif ch == "," then
                pos = pos + 1
            else
                error("expected ',' or ']' in array")
            end
        end
    end

    local function parse_object()
        pos = pos + 1 -- skip '{'
        local obj = {}
        skip_ws()
        if str:sub(pos, pos) == "}" then
            pos = pos + 1
            return obj
        end
        while true do
            skip_ws()
            if str:sub(pos, pos) ~= '"' then error("expected string key") end
            local key = parse_string()
            skip_ws()
            if str:sub(pos, pos) ~= ":" then error("expected ':'") end
            pos = pos + 1
            skip_ws()
            obj[key] = parse_value()
            skip_ws()
            local ch = str:sub(pos, pos)
            if ch == "}" then
                pos = pos + 1
                return obj
            elseif ch == "," then
                pos = pos + 1
            else
                error("expected ',' or '}' in object")
            end
        end
    end

    parse_value = function()
        skip_ws()
        local ch = str:sub(pos, pos)
        if ch == '"' then return parse_string()
        elseif ch == "{" then return parse_object()
        elseif ch == "[" then return parse_array()
        elseif ch == "t" and str:sub(pos, pos + 3) == "true" then pos = pos + 4; return true
        elseif ch == "f" and str:sub(pos, pos + 4) == "false" then pos = pos + 5; return false
        elseif ch == "n" and str:sub(pos, pos + 3) == "null" then pos = pos + 4; return nil
        elseif ch == "-" or (ch >= "0" and ch <= "9") then return parse_number()
        else error("unexpected token at " .. pos) end
    end

    local ok, res = pcall(function()
        skip_ws()
        local v = parse_value()
        skip_ws()
        if pos <= len then error("trailing characters") end
        return v
    end)
    if not ok then return nil, tostring(res) end
    return res
end

function Http.json_encode(value)
    local ok, dkjson = pcall(require, "dkjson")
    if ok and dkjson and dkjson.encode then
        local encoded_ok, out = pcall(dkjson.encode, value)
        if encoded_ok and type(out) == "string" then return out end
    end
    local rok, rapidjson = pcall(require, "rapidjson")
    if rok and rapidjson and rapidjson.encode then
        local encoded_ok, out = pcall(rapidjson.encode, value)
        if encoded_ok and type(out) == "string" then return out end
    end
    local fok, out = pcall(fallback_encode, value)
    if fok then return out end
    return nil, tostring(out)
end

function Http.json_decode(body)
    if type(body) ~= "string" or body == "" then
        return nil, "empty_body"
    end
    local ok, dkjson = pcall(require, "dkjson")
    if ok and dkjson and dkjson.decode then
        local parsed, val, _, err = pcall(dkjson.decode, body)
        if parsed and val ~= nil and not err then return val end
    end
    local rok, rapidjson = pcall(require, "rapidjson")
    if rok and rapidjson and rapidjson.decode then
        local parsed, val = pcall(rapidjson.decode, body)
        if parsed and val ~= nil then return val end
    end
    return fallback_decode(body)
end

----------------------------------------------------------------------
-- Network transport (LuaSocket / LuaSec)
----------------------------------------------------------------------

local function raw_request(url, opts, sink)
    local is_https = url:match("^https:") ~= nil
    local mod_ok, mod = pcall(require, is_https and "ssl.https" or "socket.http")
    if not mod_ok or not mod then
        return nil, "network_error"
    end
    local sock_ok, socketutil = pcall(require, "socketutil")
    local timeout = (opts and opts.timeout) or Http.DEFAULT_TIMEOUT
    if sock_ok and socketutil and socketutil.set_timeout then
        -- socketutil:set_timeout expects self explicitly (see onepage.koplugin).
        pcall(socketutil.set_timeout, socketutil, timeout, timeout * 3)
    end

    local headers = {
        ["User-Agent"] = (opts and opts.user_agent) or Http.USER_AGENT,
        ["Accept"] = (opts and opts.accept) or "application/json, text/plain, */*",
        ["Accept-Encoding"] = "identity",
    }
    if opts and type(opts.headers) == "table" then
        for k, v in pairs(opts.headers) do
            headers[k] = v
        end
    end

    local called, result, code, resp_headers = pcall(mod.request, {
        url = url,
        method = (opts and opts.method) or "GET",
        headers = headers,
        sink = sink,
        redirect = false,
    })

    if sock_ok and socketutil and socketutil.reset_timeout then
        pcall(socketutil.reset_timeout, socketutil)
    end

    if not called then
        return nil, "network_error"
    end
    if not result then
        if code == "timeout" then return nil, "timeout" end
        return nil, "network_error"
    end
    return true, code, resp_headers
end

function Http.get_text(url, opts)
    opts = opts or {}
    local max_bytes = opts.max_bytes or Http.MAX_JSON_BYTES
    local max_redirects = opts.max_redirects or Http.MAX_REDIRECTS
    local allowed_hosts = opts.allowed_hosts
    local current_url = url

    for hop = 0, max_redirects do
        local host = Http.extract_host(current_url)
        if not host or not Http.host_matches(host, allowed_hosts) then
            return nil, "invalid_host"
        end
        local chunks, received, too_large = {}, 0, false
        local ok, code, resp_headers = raw_request(current_url, opts, function(chunk)
            if not chunk then return 1 end
            received = received + #chunk
            if received > max_bytes then
                too_large = true
                return nil, "size_limit"
            end
            chunks[#chunks + 1] = chunk
            return 1
        end)
        if too_large then return nil, "too_large" end
        if not ok then return nil, code end
        if code == 200 then
            return table.concat(chunks), 200, resp_headers
        end
        if (code == 301 or code == 302 or code == 303 or code == 307 or code == 308) and hop < max_redirects then
            local loc = resp_headers and (resp_headers.location or resp_headers.Location)
            local next_url = Http.resolve_redirect(current_url, loc)
            if not next_url or next_url == current_url then
                return nil, "redirect_error"
            end
            current_url = next_url
        else
            return nil, "http_" .. tostring(code or "unknown")
        end
    end
    return nil, "redirect_error"
end

function Http.get_json(url, opts)
    local body, err = Http.get_text(url, opts)
    if not body then return nil, err end
    local data, decode_err = Http.json_decode(body)
    if not data then
        return nil, "decode:" .. tostring(decode_err or "invalid")
    end
    return data
end

function Http.download_file(url, target_path, opts)
    opts = opts or {}
    local max_bytes = opts.max_bytes or Http.MAX_IMAGE_BYTES
    local min_bytes = opts.min_bytes or Http.MIN_IMAGE_BYTES
    local max_redirects = opts.max_redirects or Http.MAX_REDIRECTS
    local allowed_hosts = opts.allowed_hosts
    local current_url = url

    for hop = 0, max_redirects do
        local host = Http.extract_host(current_url)
        if not host or not Http.host_matches(host, allowed_hosts) then
            return false, "invalid_host"
        end
        local file = io.open(target_path, "wb")
        if not file then return false, "open_error" end

        local received, too_large, write_err = 0, false, nil
        local function sink(chunk, chunk_err)
            if chunk_err then
                write_err = tostring(chunk_err)
                return nil, write_err
            end
            if chunk then
                received = received + #chunk
                if received > max_bytes then
                    too_large = true
                    return nil, "size_limit"
                end
                local wok, wrote = pcall(file.write, file, chunk)
                if not wok or not wrote then
                    write_err = tostring(wrote)
                    return nil, write_err
                end
            end
            return 1
        end

        local req_opts = {
            timeout = opts.timeout or Http.DEFAULT_TIMEOUT,
            accept = opts.accept or "image/jpeg,image/png,*/*",
            user_agent = opts.user_agent,
            headers = opts.headers,
        }
        local ok, code, resp_headers = raw_request(current_url, req_opts, sink)
        local closed = file:close()

        if too_large then
            os.remove(target_path)
            return false, "file_too_large"
        end
        if write_err or not closed then
            os.remove(target_path)
            return false, "write_error"
        end
        if ok and code == 200 then
            if received < min_bytes then
                os.remove(target_path)
                return false, "invalid_file"
            end
            return true, received
        end
        os.remove(target_path)
        if ok and (code == 301 or code == 302 or code == 303 or code == 307 or code == 308) and hop < max_redirects then
            local loc = resp_headers and (resp_headers.location or resp_headers.Location)
            local next_url = Http.resolve_redirect(current_url, loc)
            if not next_url or next_url == current_url then
                return false, "redirect_error"
            end
            current_url = next_url
        else
            return false, ok and ("http_" .. tostring(code or "unknown")) or (code or "network_error")
        end
    end
    os.remove(target_path)
    return false, "redirect_error"
end

return Http
