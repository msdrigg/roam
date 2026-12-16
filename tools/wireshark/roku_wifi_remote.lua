-- Roku Wi-Fi remote link (UDP 7700) dissector.
--
-- Protocol reference: msdrigg/reverse-engineering (private), roku/notes/
-- wifi-remote-udp-7700.md and udp7700-native-audit.md. Layout was read from Roku OS 9.4 and checked
-- live against 16.0.4; fields marked "(static)" below were never seen on the
-- wire and come from the 9.4 binary only.
--
-- Header (18 bytes, big-endian, both directions):
--   u16 length | 6 MAC | u16 type | u32 seq | u8 b14 | u8 b15 | u8 cipher | u8 b17
--
-- Device listens on 172.29.243.225:7700 (Wi-Fi Direct address) and replies to
-- the remote's port 7700 from an ephemeral port, so match on either port.

local p = Proto("rokuwr", "Roku Wi-Fi Remote (UDP 7700)")

local msg_types = {
    -- remote -> device
    [0x0001] = "Version",
    [0x0002] = "Stats",
    [0x0003] = "Signal",
    [0x0004] = "Key",
    [0x0005] = "Headphone jack",
    [0x0006] = "Battery",
    [0x0007] = "Awake",
    [0x000a] = "Reset",
    [0x000b] = "Wake word info",
    [0x000c] = "Time",
    [0x000d] = "Log lines",
    [0x000f] = "Charger",
    [0x0010] = "Power model",
    [0x0011] = "Keep awake",
    [0x0012] = "Accelerometer",
    [0x3001] = "Microphone audio",
    -- device -> remote
    [0x1000] = "Ack",
    [0x1001] = "Request report",
    [0x1005] = "Host MAC",
    [0x1006] = "Microphone command",
    [0x100b] = "Set time",
    [0x100c] = "Unknown 0x100c",
    [0x1012] = "Play find-remote sound",
    [0x1013] = "Clear find-remote flag",
    [0x1015] = "Host version",
}

-- Home and Search are live; the rest come from the 9.4 key table matched
-- against BrightScript key numbering (inferred).
local key_codes = {
    [0x00] = "Release",
    [0x04] = "Play",
    [0x06] = "Rewind",
    [0x07] = "Down",
    [0x08] = "Back",
    [0x0f] = "Left",
    [0x15] = "Right",
    [0x16] = "Select",
    [0x18] = "Up",
    [0x20] = "Info",
    [0x21] = "Home",
    [0x23] = "Instant Replay",
    [0x25] = "Fast Forward",
    [0x40] = "Search (hold for voice)",
}

local mic_cmds = {
    [0] = "Stop",
    [1] = "Start",
    [3] = "Wake-word AGC (3, static)",
    [4] = "Wake-word AGC (4, static)",
    [5] = "Push-to-talk gain (static)",
}

local cipher_vals = { [0] = "Clear", [1] = "AES-128-ECB (static)" }
local battery_src = { [2] = "Battery" }

local f = {
    length    = ProtoField.uint16("rokuwr.length", "Length", base.DEC),
    mac       = ProtoField.ether("rokuwr.mac", "Remote MAC"),
    mtype     = ProtoField.uint16("rokuwr.type", "Type", base.HEX, msg_types),
    seq       = ProtoField.uint32("rokuwr.seq", "Sequence", base.DEC),
    b14       = ProtoField.uint8("rokuwr.b14", "Byte 14", base.HEX, nil, nil,
                    "0 from the remote, 1 from the device (live); meaning unknown"),
    b15       = ProtoField.uint8("rokuwr.b15", "Byte 15", base.HEX),
    cipher    = ProtoField.uint8("rokuwr.cipher", "Cipher selector", base.DEC, cipher_vals),
    b17       = ProtoField.uint8("rokuwr.b17", "Byte 17", base.HEX),
    dir       = ProtoField.string("rokuwr.direction", "Direction"),
    payload   = ProtoField.bytes("rokuwr.payload", "Payload"),
    ack_in    = ProtoField.framenum("rokuwr.ack_in", "Acked in", base.NONE, frametype.ACK),
    ack_of    = ProtoField.framenum("rokuwr.ack_of", "Ack of", base.NONE, frametype.REQUEST),
    ack_of_ty = ProtoField.uint16("rokuwr.ack_of_type", "Acked message type", base.HEX, msg_types),

    -- 0x0001 version
    v_fw      = ProtoField.string("rokuwr.version.firmware", "Firmware string"),
    v_fwnum   = ProtoField.string("rokuwr.version.fw_number", "Firmware version (after last '.')"),
    v_serial  = ProtoField.string("rokuwr.version.serial", "Serial"),
    v_chip    = ProtoField.uint32("rokuwr.version.chip_id", "Chip id", base.HEX, nil, nil,
                    "Feeds the AES key when cipher selector is 1 (static)"),
    v_part    = ProtoField.uint8("rokuwr.version.part", "Part number", base.DEC),
    v_mac     = ProtoField.ether("rokuwr.version.mac", "MAC"),
    v_feat    = ProtoField.uint32("rokuwr.version.features", "Feature bits", base.HEX),
    v_feat_hp = ProtoField.bool("rokuwr.version.features.headphone", "Headphone jack messages (static)", 32, nil, 0x00000002),
    v_feat_vc = ProtoField.bool("rokuwr.version.features.voice", "Voice capture", 32, nil, 0x00000004),
    v_feat_sw = ProtoField.bool("rokuwr.version.features.swap_search_replay", "Swap Search / Instant Replay (static)", 32, nil, 0x00000800),
    v_feat_hf = ProtoField.bool("rokuwr.version.features.hands_free", "Hands-free microphone (static)", 32, nil, 0x00040000),
    v_tail    = ProtoField.uint32("rokuwr.version.tail", "Tail value", base.HEX),
    v_v2s1    = ProtoField.string("rokuwr.version.v2_str1", "V2 string 1"),
    v_v2s2    = ProtoField.string("rokuwr.version.v2_str2", "V2 string 2"),
    v_v2s3    = ProtoField.string("rokuwr.version.v2_str3", "V2 string 3"),
    v_v2rev   = ProtoField.uint8("rokuwr.version.v2_rev", "V2 revision", base.DEC),
    v_form    = ProtoField.string("rokuwr.version.form", "Form"),

    missed    = ProtoField.uint32("rokuwr.stats.missed_acks", "Missed acks", base.DEC),
    rssi      = ProtoField.int32("rokuwr.signal.rssi", "RSSI (dB)", base.DEC),
    key_flags = ProtoField.uint8("rokuwr.key.flags", "Flags", base.HEX),
    key_rep   = ProtoField.bool("rokuwr.key.repeat", "Repeat", 8, nil, 0x80),
    key_code  = ProtoField.uint8("rokuwr.key.code", "Key code", base.HEX, key_codes),
    key_pad   = ProtoField.bytes("rokuwr.key.pad", "Padding"),
    hp_state  = ProtoField.uint8("rokuwr.headphone.state", "State", base.DEC),
    hp_flags  = ProtoField.uint8("rokuwr.headphone.flags", "Flags", base.HEX),
    bat_src   = ProtoField.uint16("rokuwr.battery.source", "Source", base.DEC, battery_src),
    bat_unk   = ProtoField.uint16("rokuwr.battery.unknown", "Unknown", base.DEC),
    bat_mv    = ProtoField.uint16("rokuwr.battery.mv", "Millivolts", base.DEC),
    awake_ms  = ProtoField.uint16("rokuwr.awake.duration", "Duration (ms)", base.DEC),
    awake_fl  = ProtoField.uint8("rokuwr.awake.flags", "Flags", base.HEX),
    ww_raw    = ProtoField.bytes("rokuwr.wakeword", "Wake word info (52 bytes, layout unknown)"),
    time_ms   = ProtoField.uint64("rokuwr.time.ms", "Milliseconds since epoch", base.DEC),
    time_abs  = ProtoField.absolute_time("rokuwr.time.abs", "Time", base.UTC),
    log_count = ProtoField.uint8("rokuwr.log.count", "Record count", base.DEC),
    log_pad   = ProtoField.bytes("rokuwr.log.unused", "Unused"),
    log_sev   = ProtoField.uint8("rokuwr.log.severity", "Severity/type", base.DEC),
    log_text  = ProtoField.stringz("rokuwr.log.text", "Text"),
    keepawake = ProtoField.uint8("rokuwr.keep_awake.state", "State", base.DEC),
    accel_x   = ProtoField.int16("rokuwr.accel.x", "X", base.DEC),
    accel_y   = ProtoField.int16("rokuwr.accel.y", "Y", base.DEC),
    accel_z   = ProtoField.int16("rokuwr.accel.z", "Z", base.DEC),
    audio     = ProtoField.bytes("rokuwr.audio", "PCM (16 kHz s16le mono)"),
    audio_ms  = ProtoField.float("rokuwr.audio.duration_ms", "Duration (ms)"),
    audio_pk  = ProtoField.uint16("rokuwr.audio.peak", "Peak |sample|", base.DEC),

    req_type  = ProtoField.uint16("rokuwr.request.type", "Report wanted", base.HEX, msg_types),
    host_mac  = ProtoField.ether("rokuwr.host_mac", "Device Wi-Fi MAC"),
    host_mb   = ProtoField.uint8("rokuwr.host_mac.extra", "Extra byte", base.HEX),
    mic_cmd   = ProtoField.uint8("rokuwr.mic.cmd", "Command", base.DEC, mic_cmds),
    mic_a     = ProtoField.uint8("rokuwr.mic.a", "Arg a", base.DEC),
    mic_b     = ProtoField.uint8("rokuwr.mic.b", "Arg b", base.DEC),
    mic_pad   = ProtoField.uint8("rokuwr.mic.pad", "Pad", base.DEC),
    settime_z = ProtoField.uint32("rokuwr.set_time.extra", "Extra (seen 0)", base.HEX),
    host_ver  = ProtoField.string("rokuwr.host_version", "Host build"),
}
local fl = {}
for _, v in pairs(f) do fl[#fl + 1] = v end
p.fields = fl

local ef = {
    short    = ProtoExpert.new("rokuwr.short", "Datagram shorter than the 18-byte header",
                   expert.group.MALFORMED, expert.severity.ERROR),
    len_big  = ProtoExpert.new("rokuwr.len_big", "Length field exceeds datagram (device would reject)",
                   expert.group.MALFORMED, expert.severity.WARN),
    len_diff = ProtoExpert.new("rokuwr.len_diff", "Length field differs from datagram size (device parses the whole datagram anyway)",
                   expert.group.PROTOCOL, expert.severity.NOTE),
    pl_short = ProtoExpert.new("rokuwr.payload_short", "Payload shorter than the handler reads (9.4 reads past the payload)",
                   expert.group.MALFORMED, expert.severity.WARN),
    pl_extra = ProtoExpert.new("rokuwr.payload_extra", "Trailing bytes after the known layout",
                   expert.group.PROTOCOL, expert.severity.NOTE),
    nonterm  = ProtoExpert.new("rokuwr.unterminated", "String field not NUL-terminated within its field",
                   expert.group.PROTOCOL, expert.severity.WARN),
    cipher   = ProtoExpert.new("rokuwr.cipher_unsupported", "Cipher selector other than 0/1: 9.4 calls EVP_DecryptUpdate on a null context",
                   expert.group.SECURITY, expert.severity.WARN),
    no_ack   = ProtoExpert.new("rokuwr.no_ack", "No ack seen for this message",
                   expert.group.SEQUENCE, expert.severity.NOTE),
}
p.experts = { ef.short, ef.len_big, ef.len_diff, ef.pl_short, ef.pl_extra, ef.nonterm, ef.cipher, ef.no_ack }

p.prefs.port = Pref.uint("UDP port", 7700, "Wi-Fi remote UDP port")

-- Ack correlation. Device acks carry the sequence of the remote message.
-- Keyed by remote MAC + seq; the remote's messages carry their MAC, acks carry
-- zero MAC, so the ack is matched to the remote by IP address instead.
local requests   -- [ip|seq] = { frame, type }
local acks       -- [frame of request] = ack frame
local ack_target -- [ack frame] = { frame, type }

local function reset()
    requests, acks, ack_target = {}, {}, {}
end
reset()
function p.init() reset() end

-- Messages the device does not ack.
local unacked = { [0x3001] = true, [0x000d] = true, [0x000a] = true }

local function need(tree, payload, n)
    if payload:len() < n then
        tree:add_proto_expert_info(ef.pl_short,
            string.format("Payload is %d bytes, handler reads %d", payload:len(), n))
        return false
    end
    if payload:len() > n then
        tree:add_proto_expert_info(ef.pl_extra,
            string.format("%d trailing bytes", payload:len() - n))
    end
    return true
end

-- Fixed-width NUL-padded string. Returns the text.
local function fixed_string(tree, field, tvb, off, len)
    -- TvbRange:stringz() is not bounded by the range, so cut at NUL here.
    local r = tvb:range(off, len)
    local raw = r:raw()
    local nul = raw:find("\0", 1, true)
    local s = nul and raw:sub(1, nul - 1) or raw
    local item = tree:add(field, r, s)
    if not nul then item:add_proto_expert_info(ef.nonterm) end
    return s
end

local handlers = {}

handlers[0x0001] = function(t, pl, info)
    local n = pl:len()
    if n < 0x68 then
        need(t, pl, 0x68)
        return info .. " (short)"
    end
    t:add(f.v_form, pl:range(0, 0), n >= 0x90 and "V2 (>=144 bytes)" or "V1 (104 bytes)")
    local fw = fixed_string(t, f.v_fw, pl, 0x00, 32)
    local num = fw:match("%.([^%.]*)$")
    if num then t:add(f.v_fwnum, pl:range(0, 32), num):set_generated() end
    local serial = fixed_string(t, f.v_serial, pl, 0x20, 16)
    t:add(f.v_chip, pl:range(0x30, 4))
    t:add(f.v_part, pl:range(0x34, 1))
    t:add(f.v_mac, pl:range(0x38, 6))
    local ft = t:add(f.v_feat, pl:range(0x48, 4))
    ft:add(f.v_feat_hp, pl:range(0x48, 4))
    ft:add(f.v_feat_vc, pl:range(0x48, 4))
    ft:add(f.v_feat_sw, pl:range(0x48, 4))
    ft:add(f.v_feat_hf, pl:range(0x48, 4))
    for i = 0, 3 do t:add(f.v_tail, pl:range(0x58 + 4 * i, 4)) end
    if n >= 0x90 then
        fixed_string(t, f.v_v2s1, pl, 0x68, 16)
        fixed_string(t, f.v_v2s2, pl, 0x78, 16)
        fixed_string(t, f.v_v2s3, pl, 0x88, 4)
        t:add(f.v_v2rev, pl:range(0x8c, 1))
    end
    local feat = pl:range(0x48, 4):uint()
    return string.format("%s fw=%s serial=%q features=0x%x%s", info, fw, serial, feat,
        (feat & 4) ~= 0 and " (voice)" or "")
end

handlers[0x0002] = function(t, pl, info)
    if not need(t, pl, 4) then return info end
    t:add(f.missed, pl:range(0, 4))
    return info .. " missed=" .. pl:range(0, 4):uint()
end

handlers[0x0003] = function(t, pl, info)
    if not need(t, pl, 4) then return info end
    t:add(f.rssi, pl:range(0, 4))
    return info .. " rssi=" .. pl:range(0, 4):int() .. "dB"
end

handlers[0x0004] = function(t, pl, info)
    if not need(t, pl, 4) then return info end
    local fr = t:add(f.key_flags, pl:range(0, 1))
    fr:add(f.key_rep, pl:range(0, 1))
    t:add(f.key_code, pl:range(1, 1))
    t:add(f.key_pad, pl:range(2, 2))
    local code = pl:range(1, 1):uint()
    local name = key_codes[code] or string.format("0x%02x", code)
    local rep = (pl:range(0, 1):uint() & 0x80) ~= 0 and " (repeat)" or ""
    return info .. " " .. name .. rep
end

handlers[0x0005] = function(t, pl, info)
    if not need(t, pl, 2) then return info end
    t:add(f.hp_state, pl:range(0, 1))
    t:add(f.hp_flags, pl:range(1, 1))
    return info .. " state=" .. pl:range(0, 1):uint()
end

handlers[0x0006] = function(t, pl, info)
    if not need(t, pl, 6) then return info end
    t:add(f.bat_src, pl:range(0, 2))
    t:add(f.bat_unk, pl:range(2, 2))
    t:add(f.bat_mv, pl:range(4, 2))
    return info .. " " .. pl:range(4, 2):uint() .. "mV"
end

handlers[0x0007] = function(t, pl, info)
    if not need(t, pl, 3) then return info end
    t:add(f.awake_ms, pl:range(0, 2))
    t:add(f.awake_fl, pl:range(2, 1))
    return info .. " " .. pl:range(0, 2):uint() .. "ms"
end

handlers[0x000b] = function(t, pl, info)
    if not need(t, pl, 52) then return info end
    t:add(f.ww_raw, pl:range(0, 52))
    return info
end

local function add_time(t, r)
    t:add(f.time_ms, r)
    local ms = r:uint64()
    local secs = (ms / 1000):tonumber()
    local nsecs = (ms % 1000):tonumber() * 1000000
    t:add(f.time_abs, r, NSTime.new(secs, nsecs)):set_generated()
end

handlers[0x000c] = function(t, pl, info)
    if not need(t, pl, 8) then return info end
    add_time(t, pl:range(0, 8))
    return info
end

handlers[0x000d] = function(t, pl, info)
    if pl:len() < 4 then need(t, pl, 4) return info end
    t:add(f.log_count, pl:range(0, 1))
    t:add(f.log_pad, pl:range(1, 3))
    local count = pl:range(0, 1):uint()
    local off = 4
    for i = 1, count do
        if off >= pl:len() then
            t:add_proto_expert_info(ef.pl_short, "Fewer records than the count says")
            break
        end
        local rest = pl:range(off + 1)
        local s = rest:stringz()
        local slen = math.min(#s + 1, rest:len())
        local rt = t:add(p, pl:range(off, 1 + slen), "Record " .. i .. ": " .. s)
        rt:add(f.log_sev, pl:range(off, 1))
        local item = rt:add(f.log_text, pl:range(off + 1, slen))
        if #s + 1 > rest:len() then item:add_proto_expert_info(ef.nonterm) end
        off = off + 1 + slen
    end
    return info .. " count=" .. count
end

handlers[0x0011] = function(t, pl, info)
    if not need(t, pl, 1) then return info end
    t:add(f.keepawake, pl:range(0, 1))
    return info
end

handlers[0x0012] = function(t, pl, info)
    if not need(t, pl, 6) then return info end
    t:add(f.accel_x, pl:range(0, 2))
    t:add(f.accel_y, pl:range(2, 2))
    t:add(f.accel_z, pl:range(4, 2))
    return info
end

handlers[0x3001] = function(t, pl, info, cipher)
    local n = pl:len()
    t:add(f.audio, pl:range())
    t:add(f.audio_ms, pl:range(0, 0), n / 32.0):set_generated()
    if cipher == 0 and n >= 2 then
        local peak = 0
        for i = 0, n - 2, 2 do
            local v = pl:range(i, 2):le_int()
            if v < 0 then v = -v end
            if v > peak then peak = v end
        end
        t:add(f.audio_pk, pl:range(0, 0), math.min(peak, 65535)):set_generated()
    end
    return string.format("%s %d bytes (%.0f ms)", info, n, n / 32.0)
end

-- device -> remote

handlers[0x1001] = function(t, pl, info)
    if not need(t, pl, 2) then return info end
    t:add(f.req_type, pl:range(0, 2))
    local want = pl:range(0, 2):uint()
    return info .. " " .. (msg_types[want] or string.format("0x%04x", want))
end

handlers[0x1005] = function(t, pl, info)
    if not need(t, pl, 7) then
        if pl:len() >= 6 then t:add(f.host_mac, pl:range(0, 6)) end
        return info
    end
    t:add(f.host_mac, pl:range(0, 6))
    t:add(f.host_mb, pl:range(6, 1))
    return info .. " " .. tostring(pl:range(0, 6):ether())
end

handlers[0x1006] = function(t, pl, info)
    if not need(t, pl, 4) then return info end
    t:add(f.mic_cmd, pl:range(0, 1))
    t:add(f.mic_a, pl:range(1, 1))
    t:add(f.mic_b, pl:range(2, 1))
    t:add(f.mic_pad, pl:range(3, 1))
    local c = pl:range(0, 1):uint()
    return info .. " " .. (mic_cmds[c] or ("cmd " .. c))
end

handlers[0x100b] = function(t, pl, info)
    if pl:len() < 8 then need(t, pl, 12) return info end
    add_time(t, pl:range(0, 8))
    if pl:len() >= 12 then t:add(f.settime_z, pl:range(8, 4)) end
    if pl:len() ~= 12 then need(t, pl, 12) end
    return info
end

handlers[0x1015] = function(t, pl, info)
    local n = math.min(pl:len(), 32)
    if n == 0 then return info end
    local s = fixed_string(t, f.host_ver, pl, 0, n)
    return info .. " " .. s
end

function p.dissector(tvb, pinfo, tree)
    local len = tvb:len()
    pinfo.cols.protocol = "RokuWR"
    local root = tree:add(p, tvb())
    if len < 18 then
        root:add_proto_expert_info(ef.short)
        pinfo.cols.info = "Short datagram (" .. len .. " bytes, ignored by device)"
        return len
    end

    local declared = tvb(0, 2):uint()
    local mtype = tvb(8, 2):uint()
    local seq = tvb(10, 4):uint()
    local cipher = tvb(16, 1):uint()
    local from_device = mtype >= 0x1000 and mtype < 0x3000

    local lt = root:add(f.length, tvb(0, 2))
    if declared > len then
        lt:add_proto_expert_info(ef.len_big)
    elseif declared ~= len then
        lt:add_proto_expert_info(ef.len_diff)
    end
    local mi = root:add(f.mac, tvb(2, 6))
    if from_device then mi:append_text(" (zero in device messages)") end
    root:add(f.mtype, tvb(8, 2))
    root:add(f.seq, tvb(10, 4))
    root:add(f.b14, tvb(14, 1))
    root:add(f.b15, tvb(15, 1))
    local ci = root:add(f.cipher, tvb(16, 1))
    if mtype == 0x3001 and cipher > 1 then ci:add_proto_expert_info(ef.cipher) end
    root:add(f.b17, tvb(17, 1))
    root:add(f.dir, tvb(8, 2), from_device and "Device -> remote" or "Remote -> device"):set_generated()

    local name = msg_types[mtype] or string.format("Unknown 0x%04x", mtype)
    local info = name
    local h = handlers[mtype]
    if len > 18 then
        local pt = root:add(f.payload, tvb(18))
        if h then
            info = h(pt, tvb(18):tvb(), info, cipher)
        end
    elseif h then
        -- Header-only message for a type that has a payload. 9.4 reads its
        -- fixed layout anyway (udp7700-native-audit.md, finding 1).
        root:add_proto_expert_info(ef.pl_short, "Header-only " .. (msg_types[mtype] or "message") ..
            ": no payload, but the handler reads one")
        info = info .. " (no payload)"
    end

    -- Ack tracking.
    local peer = from_device and tostring(pinfo.dst) or tostring(pinfo.src)
    local key = peer .. "|" .. seq
    if not pinfo.visited then
        if mtype == 0x1000 then
            local r = requests[key]
            if r and not acks[r.frame] then
                acks[r.frame] = pinfo.number
                ack_target[pinfo.number] = r
            end
        elseif not from_device and not unacked[mtype] then
            requests[key] = { frame = pinfo.number, type = mtype }
        end
    end
    if mtype == 0x1000 then
        local r = ack_target[pinfo.number]
        if r then
            root:add(f.ack_of, tvb(10, 4), r.frame):set_generated()
            root:add(f.ack_of_ty, tvb(10, 4), r.type):set_generated()
            info = info .. " of " .. (msg_types[r.type] or string.format("0x%04x", r.type))
        end
    elseif not from_device and not unacked[mtype] then
        local a = acks[pinfo.number]
        if a then
            root:add(f.ack_in, tvb(10, 4), a):set_generated()
        elseif pinfo.visited then
            root:add_proto_expert_info(ef.no_ack)
        end
    end

    local mac = from_device and "" or (" " .. tostring(tvb(2, 6):ether()))
    pinfo.cols.info = string.format("%s %s seq=%d%s", from_device and "TV->Remote" or "Remote->TV",
        info, seq, mac)
    root:append_text(", " .. info)
    return len
end

local udp_port = DissectorTable.get("udp.port")
local registered_port = p.prefs.port
udp_port:add(registered_port, p)

function p.prefs_changed()
    if registered_port ~= p.prefs.port then
        udp_port:remove(registered_port, p)
        registered_port = p.prefs.port
        udp_port:add(registered_port, p)
    end
end
