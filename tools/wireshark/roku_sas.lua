-- Roku "mobile SAS" private-listening audio (SimpleAudioV2) dissector.
--
-- Protocol reference (msdrigg/reverse-engineering (private), under roku/):
--   analysis/2026-12-01-mobile-sas-voice-watch/session/SPEC.md (control, status packets)
--   analysis/2026-12-01-mobile-sas-voice-watch/data/SPEC.md    (data packets, FEC)
--
-- One UDP flow per listener. The phone's port is ephemeral and announced in an
-- ECP-2 `set-audio-output` request (`param-audio-output` = `mobile-sas`,
-- `param-sas-port`). roku_ecp2.lua tells this dissector about that endpoint.
-- Without it, a heuristic claims datagrams that parse exactly.
--
-- All integers are little-endian. Header ids use the library's numbering:
-- bit i of presence byte k is id 7k+i (bit 7 = another byte follows). The
-- data spec's 8k+j names (10, 14, 8) are ids 9, 13, 7 here.

local p = Proto("rokusas", "Roku Mobile SAS Audio")

local data_ids = {
    [0] = "MainAudioHeader",
    [1] = "MainAudioPayload",
    [2] = "SfxAudioHeader",
    [3] = "SfxAudioPayload",
    [4] = "MainSyncHeader",
    [5] = "SfxSyncHeader",
    [9] = "GroupFecHeader",
    [13] = "DirectFecHeader",
}
local status_ids = {
    [0] = "PbLinkStatus?",
    [1] = "TSFStatus?",
    [2] = "MainAudioStatus",
    [3] = "MainAudioTiming",
    [4] = "SfxAudioStatus",
    [5] = "SfxAudioTiming",
    [6] = "FecStatus",
    [7] = "FecRetry",
}
local kinds = { [1] = "TV -> phone data", [2] = "Phone -> TV status" }

local f = {
    kind       = ProtoField.uint8("rokusas.kind", "Packet kind", base.DEC, kinds),
    version    = ProtoField.uint8("rokusas.version", "Protocol version", base.DEC),
    net_no     = ProtoField.uint32("rokusas.net_no", "Network packet no", base.DEC),
    audio_no   = ProtoField.uint32("rokusas.audio_no", "Audio packet no", base.DEC),
    ids        = ProtoField.bytes("rokusas.ids", "Header presence bitmap"),
    id         = ProtoField.uint8("rokusas.id", "Header id", base.DEC),
    tlv_len    = ProtoField.uint16("rokusas.tlv_len", "Length", base.DEC),
    unknown    = ProtoField.bytes("rokusas.unknown", "Unknown header body"),

    -- AudioHeader
    ah_ts      = ProtoField.uint64("rokusas.audio.ts", "Timestamp (48 kHz samples)", base.DEC),
    ah_stream  = ProtoField.uint32("rokusas.audio.stream_id", "Stream id", base.HEX),
    ah_units   = ProtoField.uint8("rokusas.audio.frame_units", "Frame units (x16 samples, must be 30)", base.DEC),
    ah_flags   = ProtoField.uint8("rokusas.audio.flags", "Flags", base.HEX),
    ah_f_audio = ProtoField.bool("rokusas.audio.flags.audio", "Payload is audio", 8, nil, 0x01),
    ah_f_multi = ProtoField.bool("rokusas.audio.flags.multiplane", "Multi-plane (dropped by mobile receiver)", 8, nil, 0x02),
    ah_f_sil   = ProtoField.bool("rokusas.audio.flags.silence", "Silence / discontinuity marker", 8, nil, 0x04),
    ah_f_b3    = ProtoField.bool("rokusas.audio.flags.bit3", "Bit 3 (plane 0?)", 8, nil, 0x08),
    ah_extra   = ProtoField.bytes("rokusas.audio.extra", "Extra (ignored)"),
    opus       = ProtoField.bytes("rokusas.opus", "Opus packet"),
    opus_toc   = ProtoField.uint8("rokusas.opus.toc", "Opus TOC", base.HEX),

    -- SyncHeader
    sy_entry   = ProtoField.bytes("rokusas.sync.entry", "Sync entry"),
    sy_offset  = ProtoField.int64("rokusas.sync.offset", "Offset (samples)", base.DEC),
    sy_rate    = ProtoField.int16("rokusas.sync.rate", "Rate (0.1 ppm)", base.DEC),
    sy_rx      = ProtoField.uint8("rokusas.sync.rx_id", "Receiver id", base.HEX, { [0xff] = "Broadcast" }),
    sy_unsync  = ProtoField.bool("rokusas.sync.unsynced", "Not yet synchronised"),

    -- FEC headers
    fec_fmt    = ProtoField.uint8("rokusas.fec.format", "Format", base.DEC),
    fec_offs   = ProtoField.bytes("rokusas.fec.offsets", "Offsets"),
    fec_p      = ProtoField.uint32("rokusas.fec.p", "Newest packet (P)", base.DEC),
    fec_srcs   = ProtoField.string("rokusas.fec.sources", "Source packets"),
    fec_data   = ProtoField.bytes("rokusas.fec.payload", "Coded payload"),
    fec_none   = ProtoField.bool("rokusas.fec.empty", "Empty (no FEC in this packet)"),

    -- Status
    link_mask  = ProtoField.uint64("rokusas.link.mask", "Link ack mask", base.HEX),
    link_hi    = ProtoField.uint32("rokusas.link.highest", "Link highest", base.DEC),
    link_lost  = ProtoField.uint8("rokusas.link.lost", "Link packets missing in window", base.DEC),
    aud_mask   = ProtoField.uint64("rokusas.audio_rx.mask", "Audio ack mask", base.HEX),
    aud_hi     = ProtoField.uint32("rokusas.audio_rx.highest", "Audio highest", base.DEC),
    aud_lost   = ProtoField.uint8("rokusas.audio_rx.lost", "Audio packets missing in window", base.DEC),
    missing    = ProtoField.string("rokusas.missing", "Missing"),
    keepalive  = ProtoField.bool("rokusas.keepalive", "Keepalive (no AudioStatus)"),

    as_stream  = ProtoField.uint32("rokusas.status.stream_id", "Stream id echo", base.HEX),
    as_c1      = ProtoField.uint32("rokusas.status.c1", "Counter 1 (multiples of 480; latency?)", base.DEC),
    as_c2      = ProtoField.uint16("rokusas.status.c2", "Counter 2 (underruns?)", base.DEC),
    as_c3      = ProtoField.uint16("rokusas.status.c3", "Counter 3 (concealed?)", base.DEC),
    as_c4      = ProtoField.uint16("rokusas.status.c4", "Counter 4", base.DEC),

    tm_resamp  = ProtoField.int64("rokusas.timing.resampler_offset", "Resampler offset (1/100 sample)", base.DEC),
    tm_play    = ProtoField.int64("rokusas.timing.playout_pos", "Playout position at rx (48 kHz samples)", base.DEC),
    tm_zero    = ProtoField.uint64("rokusas.timing.zero", "Zero", base.HEX),
    tm_age     = ProtoField.uint32("rokusas.timing.age", "Age of triggering packet (48 kHz samples)", base.DEC),
    tm_age_ms  = ProtoField.float("rokusas.timing.age_ms", "Age (ms)"),
    tm_ref     = ProtoField.uint32("rokusas.timing.ref_net_no", "Triggering network packet no", base.DEC),

    fs_rec     = ProtoField.uint16("rokusas.fecstat.recovered", "FEC recovered", base.DEC),
    fs_c2      = ProtoField.uint16("rokusas.fecstat.c2", "Decoder counter (+0x8c8)", base.DEC),
    fs_red     = ProtoField.uint16("rokusas.fecstat.processed", "FEC redundant/processed", base.DEC),
    fs_bad     = ProtoField.uint16("rokusas.fecstat.bad", "Bad datagrams", base.DEC),
    fs_late    = ProtoField.uint16("rokusas.fecstat.late", "Late recovered", base.DEC),

    fr_base    = ProtoField.uint32("rokusas.retry.base", "Retry base", base.DEC),
    fr_bitmap  = ProtoField.bytes("rokusas.retry.bitmap", "Retry bitmap (80 bits)"),
    fr_list    = ProtoField.string("rokusas.retry.packets", "Requested audio packets"),
    fr_count   = ProtoField.uint8("rokusas.retry.count", "Requested count", base.DEC),
}
local fl = {}
for _, v in pairs(f) do fl[#fl + 1] = v end
p.fields = fl

local ef = {
    bad      = ProtoExpert.new("rokusas.malformed", "Does not parse as a SAS data or status packet",
                   expert.group.MALFORMED, expert.severity.ERROR),
    units    = ProtoExpert.new("rokusas.bad_units", "Frame units != 30: receiver rejects the header",
                   expert.group.MALFORMED, expert.severity.WARN),
    retry    = ProtoExpert.new("rokusas.retry_request", "FEC retry request (NACK)",
                   expert.group.SEQUENCE, expert.severity.NOTE),
    loss     = ProtoExpert.new("rokusas.loss", "Receiver reports missing packets",
                   expert.group.SEQUENCE, expert.severity.CHAT),
    streamch = ProtoExpert.new("rokusas.stream_change", "Stream id changed",
                   expert.group.SEQUENCE, expert.severity.CHAT),
}
p.experts = { ef.bad, ef.units, ef.retry, ef.loss, ef.streamch }

p.prefs.ports = Pref.range("UDP ports", "", "Phone-side SAS ports to always decode (ephemeral; normally learned from ECP)", 65535)
p.prefs.heur = Pref.bool("Heuristic detection", true, "Claim UDP datagrams that parse exactly as SAS packets")
p.prefs.opus = Pref.bool("Call Opus dissector", true, "Hand audio payloads to the Opus dissector")

-- Endpoints of phone receivers learned from ECP (key "ip:port").
-- roku_ecp2.lua writes into this through the global below.
local phones = {}
local streams    -- per-flow last stream id, for change markers
local function reset()
    phones = {}
    streams = {}
end
reset()
function p.init() reset() end

rokusas_learn_phone = function(ip, port)
    phones[ip .. ":" .. port] = true
end

local opus_dissector = Dissector.get("opus")

-- Presence bitmap: returns list of ids, byte count, or nil.
local function read_ids(tvb, off)
    local ids, k = {}, 0
    while true do
        if off + k >= tvb:len() then return nil end
        local b = tvb(off + k, 1):uint()
        for i = 0, 6 do
            if (b & (1 << i)) ~= 0 then ids[#ids + 1] = 7 * k + i end
        end
        k = k + 1
        if (b & 0x80) == 0 then break end
        if k > 8 then return nil end
    end
    return ids, k
end

local function varint(tvb, off)
    if off >= tvb:len() then return nil end
    local b0 = tvb(off, 1):uint()
    if b0 < 0x80 then return b0, 1 end
    if off + 1 >= tvb:len() then return nil end
    return (b0 & 0x7f) | (tvb(off + 1, 1):uint() << 7), 2
end

-- Walk a data packet. Returns list of {id, hoff, hlen, boff, blen} or nil.
local function walk_data(tvb)
    local n = tvb:len()
    if n < 10 then return nil end
    local v = tvb(0, 1):uint()
    if v < 43 or v > 45 then return nil end
    local ids, nb = read_ids(tvb, 9)
    if not ids then return nil end
    local off = 9 + nb
    local out = {}
    for _, id in ipairs(ids) do
        local len, ll
        if id == 1 or id == 3 then
            if off + 2 > n then return nil end
            len, ll = tvb(off, 2):le_uint(), 2
        else
            len, ll = varint(tvb, off)
            if not len then return nil end
        end
        if off + ll + len > n then return nil end
        out[#out + 1] = { id = id, hoff = off, hlen = ll, boff = off + ll, blen = len }
        off = off + ll + len
    end
    if off ~= n then return nil end
    return out, nb
end

local status_len = { [2] = 14, [3] = 38, [6] = 10, [7] = 14 }

local function walk_status(tvb)
    local n = tvb:len()
    if n < 26 then return nil end
    local v = tvb(0, 1):uint()
    if v < 43 or v > 45 then return nil end
    local ids, nb = read_ids(tvb, 25)
    if not ids then return nil end
    local off = 25 + nb
    local out = {}
    for _, id in ipairs(ids) do
        if off >= n then return nil end
        local len = tvb(off, 1):uint()
        if status_len[id] and status_len[id] ~= len then return nil end
        if off + 1 + len > n then return nil end
        out[#out + 1] = { id = id, hoff = off, hlen = 1, boff = off + 1, blen = len }
        off = off + 1 + len
    end
    if off ~= n then return nil end
    return out, nb
end

-- Mask bit k <=> packet (highest-1-k) received. Returns missing list (for
-- packets > 0) and count.
local function mask_missing(tvb, off, highest)
    local miss = {}
    for byte = 0, 7 do
        local b = tvb(off + byte, 1):uint()
        for bit = 0, 7 do
            local k = byte * 8 + bit
            local pkt = highest - 1 - k
            if pkt >= 1 and (b & (1 << bit)) == 0 then miss[#miss + 1] = pkt end
        end
    end
    return miss
end

local function list_str(t, max)
    max = max or 12
    local parts = {}
    for i = 1, math.min(#t, max) do parts[#parts + 1] = tostring(t[i]) end
    local s = table.concat(parts, ",")
    if #t > max then s = s .. ",... (" .. #t .. ")" end
    return s
end

local function add_tlv_tree(tree, tvb, e, names)
    local name = names[e.id] or ("id " .. e.id)
    local st = tree:add(p, tvb(e.hoff, e.hlen + e.blen), string.format("%s (id %d, %d bytes)", name, e.id, e.blen))
    st:add(f.id, tvb(e.hoff, 0), e.id):set_generated()
    st:add(f.tlv_len, tvb(e.hoff, e.hlen), e.blen)
    return st
end

local function dissect_audio_header(st, body, flow, root)
    if body:len() < 11 then
        st:add(f.unknown, body)
        return nil
    end
    st:add_le(f.ah_ts, body:range(0, 6))
    st:add_le(f.ah_stream, body:range(6, 4))
    local ui = st:add(f.ah_units, body:range(10, 1))
    if body:range(10, 1):uint() ~= 0x1e then ui:add_proto_expert_info(ef.units) end
    local flags = 0
    if body:len() >= 12 then
        flags = body:range(11, 1):uint()
        local ft = st:add(f.ah_flags, body:range(11, 1))
        ft:add(f.ah_f_audio, body:range(11, 1))
        ft:add(f.ah_f_multi, body:range(11, 1))
        ft:add(f.ah_f_sil, body:range(11, 1))
        ft:add(f.ah_f_b3, body:range(11, 1))
    end
    if body:len() > 12 then st:add(f.ah_extra, body:range(12)) end
    return {
        ts = body:range(0, 6):le_uint64(),
        stream = body:range(6, 4):le_uint(),
        flags = flags,
    }
end

local function dissect_sync(st, body)
    local n = math.floor(body:len() / 9)
    local first
    for i = 0, n - 1 do
        local r = body:range(i * 9, 9)
        local et = st:add(f.sy_entry, r)
        local off = r:range(0, 6):le_int64()
        local unsynced = r:range(0, 6):le_uint64() == UInt64.new(0, 0x8000)
        et:add_le(f.sy_offset, r:range(0, 6), off)
        et:add_le(f.sy_rate, r:range(6, 2))
        et:add(f.sy_rx, r:range(8, 1))
        if unsynced then et:add(f.sy_unsync, r:range(0, 6), true):set_generated() end
        et:set_text(string.format("Entry %d: offset=%s rate=%d rx=0x%02x", i,
            unsynced and "unsynced" or tostring(off), r:range(6, 2):le_int(), r:range(8, 1):uint()))
        if not first then first = { unsynced = unsynced, offset = off, rate = r:range(6, 2):le_int() } end
    end
    return first
end

local function dissect_fec(st, body, has_p, audio_no, is_empty)
    if is_empty then
        st:add(f.fec_none, body, true):set_generated()
        return nil
    end
    local min = has_p and 9 or 5
    if body:len() < min then st:add(f.unknown, body) return nil end
    st:add(f.fec_fmt, body:range(0, 1))
    st:add(f.fec_offs, body:range(1, 4))
    local P
    if has_p then
        st:add_le(f.fec_p, body:range(5, 4))
        P = body:range(5, 4):le_uint()
    else
        P = audio_no
        st:add(f.fec_p, body:range(0, 0), P):set_generated()
    end
    local srcs = { P }
    local offs = {}
    for i = 1, 4 do
        local o = body:range(i, 1):uint()
        if o == 0 then break end
        srcs[#srcs + 1] = P - o
        offs[#offs + 1] = o
    end
    st:add(f.fec_srcs, body:range(1, 4), list_str(srcs)):set_generated()
    if body:len() > min then st:add(f.fec_data, body:range(min)) end
    return { fmt = body:range(0, 1):uint(), P = P, offs = offs, n = body:len() - min }
end

local function dissect_data(tvb, pinfo, root, tlvs, nb)
    root:add(f.kind, tvb(0, 0), 1):set_generated()
    root:add(f.version, tvb(0, 1))
    root:add_le(f.net_no, tvb(1, 4))
    root:add_le(f.audio_no, tvb(5, 4))
    local it = root:add(f.ids, tvb(9, nb))
    local names = {}
    for _, e in ipairs(tlvs) do names[#names + 1] = data_ids[e.id] or ("id " .. e.id) end
    it:append_text(" (" .. table.concat(names, ", ") .. ")")

    local net_no = tvb(1, 4):le_uint()
    local audio_no = tvb(5, 4):le_uint()
    local hdr, opus_len, sync, fec
    local flow = tostring(pinfo.src) .. ">" .. tostring(pinfo.dst) .. ":" .. pinfo.dst_port

    for _, e in ipairs(tlvs) do
        local st = add_tlv_tree(root, tvb, e, data_ids)
        local body = e.blen > 0 and tvb(e.boff, e.blen):tvb() or nil
        local empty = tvb(e.hoff, e.hlen)
        if e.id == 0 or e.id == 2 then
            if body then
                local h = dissect_audio_header(st, body, flow, root)
                if e.id == 0 then hdr = h end
            end
        elseif e.id == 1 or e.id == 3 then
            if body then
                st:add(f.opus, body:range())
                st:add(f.opus_toc, body:range(0, 1))
                if e.id == 1 then opus_len = e.blen end
                if p.prefs.opus and opus_dissector and e.id == 1 then
                    pcall(function() opus_dissector:call(body, pinfo, st) end)
                end
            end
        elseif e.id == 4 or e.id == 5 then
            if body then
                local s = dissect_sync(st, body)
                if e.id == 4 then sync = s end
            end
        elseif e.id == 13 then
            fec = dissect_fec(st, body and body:range() or empty, true, audio_no, e.blen == 0)
        elseif e.id == 9 then
            fec = dissect_fec(st, body and body:range() or empty, false, audio_no, e.blen == 0)
        elseif body then
            st:add(f.unknown, body:range())
        end
    end

    -- Stream change marker (first pass only computes; stored per frame).
    if hdr then
        if not pinfo.visited then
            local last = streams[flow]
            streams[flow] = hdr.stream
            streams["f" .. pinfo.number] = (last ~= nil and last ~= hdr.stream)
        end
        if streams["f" .. pinfo.number] then
            root:add_proto_expert_info(ef.streamch, string.format("Stream id changed to 0x%08x", hdr.stream))
        end
    end

    local info
    if hdr and (hdr.flags & 0x04) ~= 0 then
        info = "Silence"
    elseif hdr and opus_len then
        info = string.format("Audio Opus %dB", opus_len)
    elseif hdr then
        info = "Audio (no payload)"
    elseif fec then
        local srcs = { fec.P }
        for _, o in ipairs(fec.offs) do srcs[#srcs + 1] = fec.P - o end
        info = string.format("FEC fmt=%d over %s (%dB)", fec.fmt, list_str(srcs), fec.n)
    else
        info = "Data"
    end
    info = string.format("%s net=%d aud=%d", info, net_no, audio_no)
    if hdr then
        info = info .. string.format(" ts=%s stream=%08x", tostring(hdr.ts), hdr.stream)
    end
    if sync then
        info = info .. (sync.unsynced and " sync=unsynced" or
            string.format(" sync=%s rate=%d", tostring(sync.offset), sync.rate))
    end
    return info
end

local function dissect_status(tvb, pinfo, root, tlvs, nb)
    root:add(f.kind, tvb(0, 0), 2):set_generated()
    root:add(f.version, tvb(0, 1))
    local link_hi = tvb(9, 4):le_uint()
    local aud_hi = tvb(21, 4):le_uint()

    local lt = root:add_le(f.link_mask, tvb(1, 8))
    root:add_le(f.link_hi, tvb(9, 4))
    local lmiss = mask_missing(tvb, 1, link_hi)
    local li = root:add(f.link_lost, tvb(1, 8), #lmiss):set_generated()
    if #lmiss > 0 then li:add(f.missing, tvb(1, 8), list_str(lmiss, 64)):set_generated() end

    root:add_le(f.aud_mask, tvb(13, 8))
    root:add_le(f.aud_hi, tvb(21, 4))
    local amiss = mask_missing(tvb, 13, aud_hi)
    local ai = root:add(f.aud_lost, tvb(13, 8), #amiss):set_generated()
    if #amiss > 0 then ai:add(f.missing, tvb(13, 8), list_str(amiss, 64)):set_generated() end
    if #amiss > 0 then root:add_proto_expert_info(ef.loss, #amiss .. " audio packets missing in window") end

    local it = root:add(f.ids, tvb(25, nb))
    local names, has = {}, {}
    for _, e in ipairs(tlvs) do
        names[#names + 1] = status_ids[e.id] or ("id " .. e.id)
        has[e.id] = true
    end
    it:append_text(" (" .. (#names > 0 and table.concat(names, ", ") or "none") .. ")")
    local keepalive = not has[2]
    root:add(f.keepalive, tvb(25, nb), keepalive):set_generated()

    local extra = {}
    for _, e in ipairs(tlvs) do
        local st = add_tlv_tree(root, tvb, e, status_ids)
        local b = e.blen > 0 and tvb(e.boff, e.blen) or nil
        if not b then
            -- zero-length message
        elseif e.id == 2 and e.blen == 14 then
            st:add_le(f.as_stream, b:range(0, 4))
            st:add_le(f.as_c1, b:range(4, 4))
            st:add_le(f.as_c2, b:range(8, 2))
            st:add_le(f.as_c3, b:range(10, 2))
            st:add_le(f.as_c4, b:range(12, 2))
        elseif e.id == 3 and e.blen == 38 then
            st:add_le(f.tm_resamp, b:range(0, 6), b:range(0, 6):le_int64())
            st:add_le(f.tm_play, b:range(6, 8))
            st:add_le(f.tm_zero, b:range(14, 8))
            st:add_le(f.tm_zero, b:range(22, 8))
            st:add_le(f.tm_age, b:range(30, 4))
            st:add(f.tm_age_ms, b:range(30, 4), b:range(30, 4):le_uint() / 48.0):set_generated()
            st:add_le(f.tm_ref, b:range(34, 4))
            extra[#extra + 1] = string.format("age=%.1fms", b:range(30, 4):le_uint() / 48.0)
        elseif e.id == 6 and e.blen == 10 then
            st:add_le(f.fs_rec, b:range(0, 2))
            st:add_le(f.fs_c2, b:range(2, 2))
            st:add_le(f.fs_red, b:range(4, 2))
            st:add_le(f.fs_bad, b:range(6, 2))
            st:add_le(f.fs_late, b:range(8, 2))
        elseif e.id == 7 and e.blen == 14 then
            local base_no = b:range(0, 4):le_uint()
            st:add_le(f.fr_base, b:range(0, 4))
            st:add(f.fr_bitmap, b:range(4, 10))
            local want = {}
            for j = 0, 9 do
                local byte = b:range(4 + j, 1):uint()
                for i = 0, 7 do
                    if (byte & (1 << i)) ~= 0 then want[#want + 1] = base_no + 8 * j + i end
                end
            end
            st:add(f.fr_count, b:range(4, 10), #want):set_generated()
            st:add(f.fr_list, b:range(4, 10), list_str(want, 80)):set_generated()
            st:add_proto_expert_info(ef.retry, "Retry request for " .. list_str(want))
            extra[#extra + 1] = "NACK " .. list_str(want, 6)
        else
            st:add(f.unknown, b)
        end
    end

    local info = string.format("%s net<=%d aud<=%d", keepalive and "Keepalive" or "Status", link_hi, aud_hi)
    if #amiss > 0 then info = info .. " lost=" .. #amiss end
    if #extra > 0 then info = info .. " " .. table.concat(extra, " ") end
    return info
end

-- kind: 1 data, 2 status, nil = decide.
local function classify(tvb, pinfo)
    local src = tostring(pinfo.src) .. ":" .. pinfo.src_port
    local dst = tostring(pinfo.dst) .. ":" .. pinfo.dst_port
    local d, dnb = walk_data(tvb)
    local s, snb = walk_status(tvb)
    if phones[dst] and d then return 1, d, dnb end
    if phones[src] and s then return 2, s, snb end
    if d and not s then return 1, d, dnb end
    if s and not d then return 2, s, snb end
    if d and s then
        -- Ambiguous; the status form has no data ids 0/1/13 at byte 9.
        return 2, s, snb
    end
    return nil
end

function p.dissector(tvb, pinfo, tree)
    pinfo.cols.protocol = "RokuSAS"
    local root = tree:add(p, tvb())
    local kind, tlvs, nb = classify(tvb, pinfo)
    if not kind then
        root:add_proto_expert_info(ef.bad)
        pinfo.cols.info = "Malformed SAS datagram (" .. tvb:len() .. " bytes)"
        return tvb:len()
    end
    local info
    if kind == 1 then
        info = dissect_data(tvb, pinfo, root, tlvs, nb)
        pinfo.cols.info = "TV->Phone " .. info
    else
        info = dissect_status(tvb, pinfo, root, tlvs, nb)
        pinfo.cols.info = "Phone->TV " .. info
    end
    root:append_text(", " .. info)
    pinfo.cols.protocol = "RokuSAS"
    return tvb:len()
end

local function heuristic(tvb, pinfo, tree)
    if not p.prefs.heur then return false end
    if tvb:len() < 10 then return false end
    local v = tvb(0, 1):uint()
    if v < 43 or v > 45 then return false end
    if not classify(tvb, pinfo) then return false end
    p.dissector(tvb, pinfo, tree)
    pinfo.conversation = p
    return true
end
p:register_heuristic("udp", heuristic)

local udp_port = DissectorTable.get("udp.port")
local current_range = ""
function p.prefs_changed()
    if current_range ~= "" then udp_port:remove(current_range, p) end
    current_range = p.prefs.ports
    if current_range ~= "" then udp_port:add(current_range, p) end
end
