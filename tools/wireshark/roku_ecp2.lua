-- Roku ECP-2 (`ecp-session` WebSocket on TCP 8060) dissector.
--
-- Protocol reference: msdrigg/reverse-engineering (private), roku/notes/ecp-session-protocol.md.
--
-- Registers TCP 8060 as HTTP so Wireshark follows the WebSocket upgrade, and
-- claims WebSocket messages for subprotocol "ecp-2" (and port 8060 as a
-- fallback). Each message is one JSON object:
--   request : {"request":..., "request-id":..., "param-*":...}
--   response: {"response":..., "response-id":..., "status":..., "content-data": base64}
--   notify  : {"notify":..., "timestamp":..., "param-*":...}
--
-- Extras:
--   * request/response matching by request-id, with response time
--   * base64 content-data decoded into its own tab and handed to XML/JSON
--   * JSON carried inside string params (param-events, param-intent, ...)
--     decoded into their own tabs
--   * JWT authenticate responses unmasked when the device serial is known
--     (preference, or learned from <serial-number> in device-info content)
--   * set-audio-output: teaches roku_sas.lua the phone's SAS endpoint, and
--     maps the legacy RTP "datagram" port to RTP/Opus

local p = Proto("rokuecp2", "Roku ECP-2 Session")

local kinds = { [1] = "Request", [2] = "Response", [3] = "Notify" }

local f = {
    kind      = ProtoField.uint8("rokuecp2.kind", "Message kind", base.DEC, kinds),
    request   = ProtoField.string("rokuecp2.request", "Request"),
    response  = ProtoField.string("rokuecp2.response", "Response"),
    notify    = ProtoField.string("rokuecp2.notify", "Notify"),
    req_id    = ProtoField.string("rokuecp2.request_id", "Request id"),
    resp_id   = ProtoField.string("rokuecp2.response_id", "Response id"),
    status    = ProtoField.string("rokuecp2.status", "Status"),
    status_n  = ProtoField.uint16("rokuecp2.status_code", "Status code", base.DEC),
    status_m  = ProtoField.string("rokuecp2.status_msg", "Status message"),
    timestamp = ProtoField.string("rokuecp2.timestamp", "Timestamp"),
    ctype     = ProtoField.string("rokuecp2.content_type", "Content type"),
    cdata     = ProtoField.string("rokuecp2.content_data", "Content data (base64)"),
    cdata_len = ProtoField.uint32("rokuecp2.content_len", "Decoded content length", base.DEC),
    param     = ProtoField.string("rokuecp2.param", "Param"),
    param_key = ProtoField.string("rokuecp2.param.name", "Name"),
    param_val = ProtoField.string("rokuecp2.param.value", "Value"),
    key       = ProtoField.string("rokuecp2.key", "Key"),
    other     = ProtoField.string("rokuecp2.field", "Field"),
    resp_in   = ProtoField.framenum("rokuecp2.response_in", "Response in", base.NONE, frametype.RESPONSE),
    req_in    = ProtoField.framenum("rokuecp2.request_in", "Request in", base.NONE, frametype.REQUEST),
    resp_time = ProtoField.relative_time("rokuecp2.time", "Response time"),

    -- authentication
    challenge = ProtoField.bytes("rokuecp2.auth.challenge", "Challenge (decoded)"),
    methods   = ProtoField.string("rokuecp2.auth.methods", "Methods"),
    auth_kind = ProtoField.string("rokuecp2.auth.method", "Auth method"),
    jwt_mask  = ProtoField.bytes("rokuecp2.auth.jwt_masked", "Masked JWT"),
    jwt       = ProtoField.string("rokuecp2.auth.jwt", "JWT (unmasked)"),
    jwt_hdr   = ProtoField.string("rokuecp2.auth.jwt.header", "JWT header"),
    jwt_body  = ProtoField.string("rokuecp2.auth.jwt.payload", "JWT payload"),
    jwt_ser   = ProtoField.string("rokuecp2.auth.serial", "Serial used to unmask"),
    chal_in   = ProtoField.framenum("rokuecp2.auth.challenge_in", "Challenge in", base.NONE, frametype.REQUEST),

    -- voice / mic
    ev_names  = ProtoField.string("rokuecp2.voice.events", "Voice event names"),
    mic_bytes = ProtoField.uint32("rokuecp2.mic.bytes", "PCM bytes", base.DEC),
    mic_ms    = ProtoField.float("rokuecp2.mic.duration_ms", "Duration (ms, 16 kHz s16 mono)"),
    sas_ep    = ProtoField.string("rokuecp2.sas.endpoint", "SAS receiver endpoint"),
}
local fl = {}
for _, v in pairs(f) do fl[#fl + 1] = v end
p.fields = fl

local ef = {
    bad_json  = ProtoExpert.new("rokuecp2.bad_json", "Not a JSON object",
                    expert.group.MALFORMED, expert.severity.WARN),
    err       = ProtoExpert.new("rokuecp2.error_status", "Non-2xx status",
                    expert.group.RESPONSE_CODE, expert.severity.WARN),
    auth_fail = ProtoExpert.new("rokuecp2.auth_failed", "Authentication rejected",
                    expert.group.SECURITY, expert.severity.WARN),
    jwt_nokey = ProtoExpert.new("rokuecp2.jwt_no_serial", "JWT is masked with the device serial; set the serial preference or capture a device-info query",
                    expert.group.UNDECODED, expert.severity.NOTE),
    jwt_bad   = ProtoExpert.new("rokuecp2.jwt_unmask_failed", "Unmasked JWT does not look like a JWT (wrong serial or challenge?)",
                    expert.group.UNDECODED, expert.severity.WARN),
    no_resp   = ProtoExpert.new("rokuecp2.no_response", "No response seen",
                    expert.group.SEQUENCE, expert.severity.NOTE),
}
p.experts = { ef.bad_json, ef.err, ef.auth_fail, ef.jwt_nokey, ef.jwt_bad, ef.no_resp }

p.prefs.port   = Pref.uint("TCP port", 8060, "ECP HTTP/WebSocket port")
p.prefs.serial = Pref.string("Device serial", "", "Device serial (ESN) used to unmask JWT auth responses. Learned automatically from device-info content when present.")
p.prefs.json   = Pref.bool("Show JSON tree", true, "Also hand each message to the JSON dissector")

----------------------------------------------------------------------------
-- Minimal JSON parser (objects, arrays, strings, numbers, literals).
----------------------------------------------------------------------------
local json = {}
do
    local function skip(s, i)
        local _, e = s:find("^[ \t\r\n]*", i)
        return e + 1
    end
    local esc = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
    local parse
    local function str(s, i)
        local out, j = {}, i + 1
        while true do
            local c = s:sub(j, j)
            if c == "" then error("unterminated string") end
            if c == '"' then return table.concat(out), j + 1 end
            if c == "\\" then
                local n = s:sub(j + 1, j + 1)
                if n == "u" then
                    local cp = tonumber(s:sub(j + 2, j + 5), 16) or 63
                    if cp >= 0xD800 and cp <= 0xDBFF and s:sub(j + 6, j + 7) == "\\u" then
                        local lo = tonumber(s:sub(j + 8, j + 11), 16) or 0
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                        j = j + 6
                    end
                    out[#out + 1] = utf8.char(cp)
                    j = j + 6
                else
                    out[#out + 1] = esc[n] or n
                    j = j + 2
                end
            else
                local e = s:find('["\\]', j) or (#s + 1)
                out[#out + 1] = s:sub(j, e - 1)
                j = e
            end
        end
    end
    parse = function(s, i)
        i = skip(s, i)
        local c = s:sub(i, i)
        if c == "{" then
            local obj, keys = {}, {}
            i = skip(s, i + 1)
            if s:sub(i, i) == "}" then return setmetatable(obj, { __keys = keys }), i + 1 end
            while true do
                if s:sub(i, i) ~= '"' then error("expected key") end
                local k
                k, i = str(s, i)
                i = skip(s, i)
                if s:sub(i, i) ~= ":" then error("expected :") end
                local v
                v, i = parse(s, i + 1)
                obj[k] = v
                keys[#keys + 1] = k
                i = skip(s, i)
                local d = s:sub(i, i)
                if d == "}" then return setmetatable(obj, { __keys = keys }), i + 1 end
                if d ~= "," then error("expected , or }") end
                i = skip(s, i + 1)
            end
        elseif c == "[" then
            local arr = {}
            i = skip(s, i + 1)
            if s:sub(i, i) == "]" then return arr, i + 1 end
            while true do
                local v
                v, i = parse(s, i)
                arr[#arr + 1] = v
                i = skip(s, i)
                local d = s:sub(i, i)
                if d == "]" then return arr, i + 1 end
                if d ~= "," then error("expected , or ]") end
                i = i + 1
            end
        elseif c == '"' then
            return str(s, i)
        elseif s:find("^true", i) then return true, i + 4
        elseif s:find("^false", i) then return false, i + 5
        elseif s:find("^null", i) then return json.null, i + 4
        else
            local num = s:match("^-?%d+%.?%d*[eE]?[-+]?%d*", i)
            if not num or num == "" then error("unexpected '" .. c .. "'") end
            return tonumber(num), i + #num
        end
    end
    json.null = setmetatable({}, { __tostring = function() return "null" end })
    function json.decode(s)
        local ok, v = pcall(function()
            local v, i = parse(s, 1)
            return v
        end)
        if ok then return v end
        return nil, v
    end
    function json.keys(obj)
        local mt = getmetatable(obj)
        return mt and mt.__keys or {}
    end
    function json.short(v)
        if type(v) == "table" then
            if v == json.null then return "null" end
            local mt = getmetatable(v)
            if mt and mt.__keys then return "{...}" end
            local parts = {}
            for i = 1, math.min(#v, 8) do parts[#parts + 1] = json.short(v[i]) end
            if #v > 8 then parts[#parts + 1] = "..." end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        return tostring(v)
    end
end

----------------------------------------------------------------------------
-- State
----------------------------------------------------------------------------
local reqs        -- [stream|id] = { frame, time, name }
local resp_for    -- [request frame] = response frame
local req_for     -- [response frame] = { frame, time }
local challenges  -- [stream] = { b64, frame }
local chal_at     -- [frame] = { b64, frame }   challenge in effect for a request
local serials     -- [device ip] = serial (learned)

local function reset()
    reqs, resp_for, req_for, challenges, chal_at, serials = {}, {}, {}, {}, {}, {}
end
reset()
function p.init() reset() end

local tcp_stream_f = Field.new("tcp.stream")

local json_dissector = Dissector.get("json")
local xml_dissector = Dissector.get("xml")

local function raw_tvb(raw, name)
    return ByteArray.new(raw, true):tvb(name)
end

local function b64decode(s)
    if not s or s == "" then return nil end
    local ok, r = pcall(function()
        return ByteArray.new(s, true):base64_decode():raw()
    end)
    if ok then return r end
    return nil
end

local function b64url_decode(s)
    s = s:gsub("-", "+"):gsub("_", "/")
    local pad = #s % 4
    if pad > 0 then s = s .. string.rep("=", 4 - pad) end
    return b64decode(s)
end

local function show_sub(pinfo, tree, raw, name, kind)
    local t = raw_tvb(raw, name)
    local d = (kind == "xml") and xml_dissector or json_dissector
    if d then pcall(function() d:call(t, pinfo, tree) end) end
    return t
end

-- Params whose string value is itself JSON.
local json_params = {
    ["param-events"] = "Voice events",
    ["param-intent"] = "Intent",
    ["param-client-info"] = "Client info",
}

local function learn_serial(pinfo, raw)
    local s = raw:match("<serial%-number>%s*([^<%s]+)%s*</serial%-number>")
        or raw:match('"serial%-number"%s*:%s*"([^"]+)"')
    if s then serials[tostring(pinfo.src)] = s end
end

local function device_ip(pinfo, kind)
    -- Requests go to the device; responses and notifies come from it.
    if kind == 1 then return tostring(pinfo.dst) end
    return tostring(pinfo.src)
end

local function unmask_jwt(tree, pinfo, raw_masked, item_range, chal, dev)
    local serial = p.prefs.serial
    if serial == "" then serial = serials[dev] or "" end
    if serial == "" or not chal then
        tree:add_proto_expert_info(ef.jwt_nokey)
        return nil
    end
    local cb = b64decode(chal.b64)
    if not cb or #cb == 0 then return nil end
    local out = {}
    for i = 1, #raw_masked do
        local m = raw_masked:byte(i)
        local s = serial:byte((i - 1) % #serial + 1)
        local c = cb:byte((i - 1) % #cb + 1)
        out[i] = string.char(m ~ s ~ c)
    end
    local tok = table.concat(out)
    tree:add(f.jwt_ser, item_range, serial):set_generated()
    if not tok:match("^[%w%-_]+%.[%w%-_]+%.[%w%-_]*$") then
        tree:add_proto_expert_info(ef.jwt_bad)
        return nil
    end
    local jt = tree:add(f.jwt, item_range, tok):set_generated()
    local h, b = tok:match("^([^.]+)%.([^.]+)%.")
    local hj = h and b64url_decode(h)
    local bj = b and b64url_decode(b)
    if hj then jt:add(f.jwt_hdr, item_range, hj):set_generated() end
    if bj then
        jt:add(f.jwt_body, item_range, bj):set_generated()
        show_sub(pinfo, jt, bj, "JWT payload", "json")
    end
    return tok
end

local function handle_set_audio_output(tree, pinfo, obj, range)
    local mode = obj["param-audio-output"]
    if mode == "mobile-sas" then
        local ip, port = obj["param-sas-ip-address"], tonumber(obj["param-sas-port"])
        if ip and port then
            tree:add(f.sas_ep, range, ip .. ":" .. port):set_generated()
            if rokusas_learn_phone then rokusas_learn_phone(ip, port) end
        end
    elseif mode == "datagram" then
        -- devname "ip:rtcpPort:960:97"; RTP itself goes to 6970 (notes).
        local dev = obj["param-devname"] or ""
        local pt = tonumber(dev:match(":%d+:%d+:(%d+)$") or "97")
        local rtp = Dissector.get("rtp")
        local opus = Dissector.get("opus")
        if rtp then DissectorTable.get("udp.port"):add(6970, rtp) end
        if opus and pt then
            pcall(function() DissectorTable.get("rtp.pt"):add(pt, opus) end)
        end
        tree:add(f.sas_ep, range, "datagram RTP on UDP 6970, PT " .. tostring(pt)):set_generated()
    end
end

function p.dissector(tvb, pinfo, tree)
    local len = tvb:len()
    if len == 0 then return 0 end
    local text = tvb:raw()
    local obj, err = json.decode(text)

    local root = tree:add(p, tvb())
    if p.prefs.json and json_dissector then
        pcall(function() json_dissector:call(tvb, pinfo, tree) end)
    end
    pinfo.cols.protocol = "ECP-2"

    if type(obj) ~= "table" or getmetatable(obj) == nil then
        if err then
            root:add_proto_expert_info(ef.bad_json, "Not a JSON object: " .. tostring(err))
        else
            root:add_proto_expert_info(ef.bad_json)
        end
        local prev = pinfo.private["rokuecp2_info"]
        local s = "ECP-2 non-JSON " .. len .. " bytes"
        pinfo.cols.info:clear_fence()
        pinfo.cols.info = prev and (prev .. " | " .. s) or s
        return len
    end

    local range = tvb()
    local stream = tcp_stream_f()
    stream = stream and tostring(stream.value) or "?"

    local kind, name, id
    if obj.request then kind, name, id = 1, obj.request, obj["request-id"]
    elseif obj.response then kind, name, id = 2, obj.response, obj["response-id"]
    elseif obj.notify then kind, name = 3, obj.notify
    end
    if kind then root:add(f.kind, range, kind):set_generated() end
    local dev = device_ip(pinfo, kind)
    local info = {}
    local extra_info

    -- Core fields first, then everything else in wire order.
    local core = { "request", "response", "notify", "request-id", "response-id",
                   "status", "status-msg", "timestamp", "content-type", "content-data" }
    local ordered, is_core = {}, {}
    for _, k in ipairs(core) do
        is_core[k] = true
        if obj[k] ~= nil then ordered[#ordered + 1] = k end
    end
    for _, k in ipairs(json.keys(obj)) do
        if not is_core[k] then ordered[#ordered + 1] = k end
    end

    for _, k in ipairs(ordered) do
        local v = obj[k]
        local vs = type(v) == "string" and v or json.short(v)
        if k == "request" then root:add(f.request, range, vs)
        elseif k == "response" then root:add(f.response, range, vs)
        elseif k == "notify" then root:add(f.notify, range, vs)
        elseif k == "request-id" then root:add(f.req_id, range, vs)
        elseif k == "response-id" then root:add(f.resp_id, range, vs)
        elseif k == "status" then
            local si = root:add(f.status, range, vs)
            local code = tonumber(vs)
            if code then
                root:add(f.status_n, range, code):set_generated()
                if code < 200 or code >= 300 then si:add_proto_expert_info(ef.err) end
                if code == 601 or code == 401 then si:add_proto_expert_info(ef.auth_fail) end
            end
        elseif k == "status-msg" then root:add(f.status_m, range, vs)
        elseif k == "timestamp" then root:add(f.timestamp, range, vs)
        elseif k == "content-type" then root:add(f.ctype, range, vs)
        elseif k == "content-data" then
            local ci = root:add(f.cdata, range, vs)
            local raw = b64decode(vs)
            if raw then
                ci:add(f.cdata_len, range, #raw):set_generated()
                learn_serial(pinfo, raw)
                local ct = (obj["content-type"] or ""):lower()
                local looks_xml = raw:match("^%s*<")
                show_sub(pinfo, ci, raw, "Content", (ct:find("xml") or looks_xml) and "xml" or "json")
            end
        elseif k:sub(1, 6) == "param-" then
            local pi = root:add(f.param, range, k .. " = " .. vs)
            pi:add(f.param_key, range, k)
            pi:add(f.param_val, range, vs)
            if k == "param-key" then root:add(f.key, range, vs):set_generated() end
            if json_params[k] and type(v) == "string" then
                show_sub(pinfo, pi, v, json_params[k], "json")
                if k == "param-events" then
                    local evs = json.decode(v)
                    if type(evs) == "table" then
                        local names = {}
                        for _, e in ipairs(evs) do
                            if type(e) == "table" and e.name then
                                local nm = e.name
                                local params = e.parameters
                                local intent = type(params) == "table" and type(params.intent) == "table" and params.intent.intent
                                if intent then nm = nm .. "(" .. intent .. ")" end
                                names[#names + 1] = nm
                            end
                        end
                        local s = table.concat(names, ",")
                        pi:add(f.ev_names, range, s):set_generated()
                        extra_info = s
                    end
                end
            end
            if k == "param-audio-data" and type(v) == "string" then
                local raw = b64decode(v)
                if raw then
                    pi:add(f.mic_bytes, range, #raw):set_generated()
                    pi:add(f.mic_ms, range, #raw / 32.0):set_generated()
                end
            end
            if k == "param-challenge" and type(v) == "string" then
                local raw = b64decode(v)
                if raw then pi:add(f.challenge, raw_tvb(raw, "Challenge")()):set_generated() end
            end
            if k == "param-methods" then root:add(f.methods, range, vs):set_generated() end
        else
            root:add(f.other, range, k .. " = " .. vs)
        end
    end

    -- Authentication.
    if kind == 3 and name == "authenticate" and obj["param-challenge"] then
        if not pinfo.visited then
            challenges[stream] = { b64 = obj["param-challenge"], frame = pinfo.number }
        end
    end
    if kind == 1 and name == "authenticate" then
        if not pinfo.visited then chal_at[pinfo.number] = challenges[stream] end
        local chal = chal_at[pinfo.number]
        if chal then root:add(f.chal_in, range, chal.frame):set_generated() end
        local resp = obj["param-response"]
        if type(resp) == "string" then
            local masked = resp:match("^JWT:(.*)$")
            if masked then
                root:add(f.auth_kind, range, "jwt"):set_generated()
                local raw = b64decode(masked)
                if raw then
                    root:add(f.jwt_mask, raw_tvb(raw, "Masked JWT")()):set_generated()
                    unmask_jwt(root, pinfo, raw, range, chal, dev)
                end
                extra_info = "jwt"
            else
                root:add(f.auth_kind, range, "client-id"):set_generated()
                extra_info = "client-id"
            end
        end
    end

    if kind == 1 and name == "set-audio-output" then
        handle_set_audio_output(root, pinfo, obj, range)
        extra_info = obj["param-audio-output"]
    end

    -- Request / response matching.
    if id and kind == 1 then
        local key = stream .. "|" .. id
        if not pinfo.visited then reqs[key] = { frame = pinfo.number, time = pinfo.abs_ts, name = name } end
        local r = resp_for[pinfo.number]
        if r then
            root:add(f.resp_in, range, r):set_generated()
        elseif pinfo.visited then
            root:add_proto_expert_info(ef.no_resp)
        end
    elseif id and kind == 2 then
        local key = stream .. "|" .. id
        if not pinfo.visited then
            local r = reqs[key]
            if r and not resp_for[r.frame] then
                resp_for[r.frame] = pinfo.number
                req_for[pinfo.number] = r
            end
        end
        local r = req_for[pinfo.number]
        if r then
            root:add(f.req_in, range, r.frame):set_generated()
            local dt = pinfo.abs_ts - r.time
            local secs = math.floor(dt)
            root:add(f.resp_time, range, NSTime.new(secs, math.floor((dt - secs) * 1e9 + 0.5))):set_generated()
        end
    end

    -- Info column.
    if kind == 1 then
        info[#info + 1] = "Request " .. tostring(name)
        if id then info[#info + 1] = "#" .. id end
        if obj["param-key"] then info[#info + 1] = obj["param-key"] end
        if obj["param-channel-id"] then info[#info + 1] = "ch=" .. obj["param-channel-id"] end
        if obj["param-text"] then info[#info + 1] = string.format("%q", obj["param-text"]) end
        if obj["param-status"] then info[#info + 1] = obj["param-status"] end
    elseif kind == 2 then
        info[#info + 1] = "Response " .. tostring(name)
        if id then info[#info + 1] = "#" .. id end
        if obj.status then info[#info + 1] = obj.status end
        if obj["status-msg"] and obj["status-msg"] ~= "OK" then info[#info + 1] = obj["status-msg"] end
    elseif kind == 3 then
        info[#info + 1] = "Notify " .. tostring(name)
        for _, k in ipairs({ "param-media-player-state", "param-channel-id", "param-recording-id", "param-textedit-id" }) do
            if obj[k] then info[#info + 1] = k:sub(7) .. "=" .. obj[k] end
        end
    else
        info[#info + 1] = "ECP-2 message"
    end
    if extra_info then info[#info + 1] = "[" .. extra_info .. "]" end
    local s = table.concat(info, " ")
    -- Several messages can share one TCP segment. pinfo.private lives for
    -- one dissection of this frame, so it accumulates exactly once per pass.
    local prev = pinfo.private["rokuecp2_info"]
    local full = prev and (prev .. " | " .. s) or s
    pinfo.private["rokuecp2_info"] = full
    pinfo.cols.info:clear_fence()
    pinfo.cols.info = full
    pinfo.cols.protocol = "ECP-2"
    root:append_text(", " .. s)
    return len
end

-- WebSocket subprotocol and port fallback.
pcall(function() DissectorTable.get("ws.protocol"):add("ecp-2", p) end)
local ws_port = DissectorTable.get("ws.port")
local tcp_port = DissectorTable.get("tcp.port")
local http = Dissector.get("http-over-tcp")
local registered = p.prefs.port
ws_port:add(registered, p)
tcp_port:add(registered, http)

function p.prefs_changed()
    if registered ~= p.prefs.port then
        ws_port:remove(registered, p)
        tcp_port:remove(registered, http)
        registered = p.prefs.port
        ws_port:add(registered, p)
        tcp_port:add(registered, http)
    end
end
