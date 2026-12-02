-- 1.2.28 hitch pass: tests for the pose group (each test fails against 1.2.27 and passes with the fix).
-- Items 4 (received poses: copies and garbage) and 16 (sent poses: copies). Every change must keep the bytes and the
-- decoded values exactly as 1.2.27 made them, so the 1.2.27 code is kept here as the reference and compared against.
local PoseMessage = require("PoseMessage")
local Protocol = require("Protocol")

-- ---- the 1.2.27 reference (copied verbatim) -----------------------------------------------------------------------
local Old = {}
do
    local MAX_BYTES, MAX_TRACK, MAX_COORD = 192 * 1024, 7, 2e7
    local function decimal(text)
        if type(text) ~= "string" or not text:match("^%-?%d+%.?%d*$") then return nil end
        return tonumber(text)
    end
    local function num(v, places)
        local s = string.format("%." .. places .. "f", v or 0)
        s = s:gsub("(%..-)0+$", "%1"):gsub("%.$", "")
        if s == "-0" then s = "0" end
        return s
    end
    local function triple(text, lo, hi)
        local a, b, c = text:match("^([^,]+),([^,]+),([^,]+)$")
        a, b, c = decimal(a), decimal(b), decimal(c)
        if not (a and b and c) then return nil end
        for _, v in ipairs({ a, b, c }) do
            if v < lo or v > hi then return nil end
        end
        return { X = a, Y = b, Z = c }
    end
    function Old.encode(msg)
        local l, q, s = msg.location, msg.rotation, msg.scale or { X = 1, Y = 1, Z = 1 }
        local parts = {
            "1",
            tostring(msg.seq or 0),
            num(l.X, 2) .. "," .. num(l.Y, 2) .. "," .. num(l.Z, 2),
            num(q.X, 5) .. "," .. num(q.Y, 5) .. "," .. num(q.Z, 5) .. "," .. num(q.W, 5),
            num(s.X, 3) .. "," .. num(s.Y, 3) .. "," .. num(s.Z, 3),
        }
        local ids = {}
        for id in pairs(msg.tracks or {}) do ids[#ids + 1] = id end
        table.sort(ids)
        for _, id in ipairs(ids) do parts[#parts + 1] = tostring(id) .. "=" .. msg.tracks[id] end
        if msg.cutscene then parts[#parts + 1] = "c" end
        if msg.seated then parts[#parts + 1] = "s" end
        return table.concat(parts, ";")
    end
    function Old.decode(blob)
        if type(blob) ~= "string" then return nil, "not a string" end
        if #blob > MAX_BYTES then return nil, "too large" end
        local fields = {}
        for field in (blob .. ";"):gmatch("([^;]*);") do fields[#fields + 1] = field end
        if fields[1] ~= "1" or #fields < 5 then return nil, "unknown pose version" end
        local seq = fields[2]:match("^%d+$") and tonumber(fields[2])
        local location = triple(fields[3], -MAX_COORD, MAX_COORD)
        local qx, qy, qz, qw = fields[4]:match("^([^,]+),([^,]+),([^,]+),([^,]+)$")
        local scale = triple(fields[5], 0.01, 100)
        qx, qy, qz, qw = decimal(qx), decimal(qy), decimal(qz), decimal(qw)
        if not (seq and location and scale and qx and qy and qz and qw) then return nil, "bad transform" end
        local len2 = qx * qx + qy * qy + qz * qz + qw * qw
        if len2 < 0.5 or len2 > 1.5 then return nil, "bad rotation" end
        local tracks, cutscene, seated = {}, false, false
        for i = 6, #fields do
            local id, text = fields[i]:match("^(%d)=([%w%-_:]+)$")
            id = tonumber(id)
            if id and id <= MAX_TRACK then tracks[id] = text end
            if fields[i] == "c" then cutscene = true end
            if fields[i] == "s" then seated = true end
        end
        return { seq = seq, location = location, rotation = { X = qx, Y = qy, Z = qz, W = qw }, scale = scale,
            tracks = tracks, cutscene = cutscene, seated = seated }
    end
    local function clean(text, limit)
        text = tostring(text or ""):gsub("[^\32-\126]", ""):gsub("|", ""):gsub("^%s+", ""):gsub("%s+$", "")
        if #text > limit then text = text:sub(1, limit) end
        return text
    end
    function Old.parse(message)
        if type(message) ~= "string" or message == "" then return nil end
        local kind = message:sub(1, 1)
        local rest = message:sub(3)
        if kind == "K" then return "K", {} end
        if message:sub(2, 2) ~= "|" then return nil end
        if kind == "W" then
            local id, proto, motd = rest:match("^(%d+)|(%d+)|?(.*)$")
            if not id then return nil end
            return "W", { id = tonumber(id), proto = tonumber(proto), motd = motd }
        elseif kind == "E" then
            return "E", { reason = rest }
        elseif kind == "Q" then
            return "Q", { reason = clean(rest, 64) }
        elseif kind == "J" then
            local id, name = rest:match("^(%d+)|(.*)$")
            if not id then return nil end
            return "J", { id = tonumber(id), name = name }
        elseif kind == "X" then
            local id = rest:match("^(%d+)$")
            if not id then return nil end
            return "X", { id = tonumber(id) }
        elseif kind == "M" then
            local room, count = rest:match("^([^|]*)|(%d+)$")
            if not room then return nil end
            return "M", { room = clean(room, 64), count = tonumber(count) }
        elseif kind == "V" then
            local id, level, name = rest:match("^(%d+)|([^|]*)|(.*)$")
            if not id then return nil end
            return "V", { id = tonumber(id), level = level, name = name }
        elseif kind == "G" then
            local id = rest:match("^(%d+)$")
            if not id then return nil end
            return "G", { id = tonumber(id) }
        elseif kind == "A" or kind == "P" or kind == "S" then
            local id, blob = rest:match("^(%d+)|(.*)$")
            if not id then return nil end
            return kind, { id = tonumber(id), blob = blob }
        end
        return nil
    end
end

-- ---- helpers -------------------------------------------------------------------------------------------------------
-- Same value, same Lua subtype (integer vs float), same NaN-ness; tables compared key by key.
local function same(a, b, path)
    path = path or "value"
    if type(a) ~= type(b) then error(path .. ": " .. type(a) .. " vs " .. type(b), 0) end
    if type(a) == "table" then
        for k, v in pairs(a) do same(v, b[k], path .. "." .. tostring(k)) end
        for k in pairs(b) do
            if a[k] == nil then error(path .. "." .. tostring(k) .. ": missing on the left", 0) end
        end
    elseif type(a) == "number" then
        if math.type(a) ~= math.type(b) then error(path .. ": " .. math.type(a) .. " vs " .. math.type(b), 0) end
        if not (a == b or (a ~= a and b ~= b)) then error(path .. ": " .. tostring(a) .. " vs " .. tostring(b), 0) end
    elseif a ~= b then
        error(path .. ": " .. string.format("%q", tostring(a):sub(1, 200)) .. " vs " .. string.format("%q", tostring(b):sub(1, 200)), 0)
    end
end

local function both(f, ...) return table.pack(f(...)) end

-- eq for long strings: says where they first differ instead of printing both.
local function sameText(a, b, what)
    if a == b then return end
    if type(a) ~= "string" or type(b) ~= "string" then error(what .. ": " .. type(a) .. " vs " .. type(b), 2) end
    local i = 1
    while a:byte(i) == b:byte(i) do i = i + 1 end
    error(("%s: lengths %d and %d, first difference at byte %d: %q vs %q"):format(what, #a, #b, i, a:sub(i, i + 20),
        b:sub(i, i + 20)), 2)
end

-- A deterministic random source (does not touch math.random's state).
local function rng(seed)
    local s = seed
    return function(lo, hi)
        s = (s * 1103515245 + 12345) % 2147483648
        return lo + (s >> 8) % (hi - lo + 1) -- the low bits of this generator repeat quickly
    end
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
local function trackText(r, bytes)
    local out = { r(0, 1) == 0 and "K" or "D", tostring(r(1, 200)), ":" }
    for i = 1, bytes do
        local k = r(1, 64)
        out[#out + 1] = B64:sub(k, k)
    end
    return table.concat(out)
end

local function sampleMsg(r, trackBytes)
    local tracks = {}
    for id = 0, r(0, 3) do tracks[id] = trackText(r, trackBytes or r(0, 40)) end
    local w = r(500, 1000) / 1000
    return {
        seq = r(0, 100000),
        location = { X = r(-2000000, 2000000) / 7, Y = r(-50000, 50000) / 3, Z = r(-100, 100) / 1000 },
        rotation = { X = 0, Y = 0, Z = math.sqrt(1 - w * w), W = w },
        scale = { X = r(1, 2000) / 1000, Y = 1, Z = r(500, 1500) / 1000 },
        tracks = tracks,
        cutscene = r(0, 3) == 0 or nil,
        seated = r(0, 3) == 0 or nil,
    }
end

-- Bytes allocated by fn (KB), with the collector stopped so nothing is freed in between.
local function allocated(fn)
    collectgarbage("collect")
    collectgarbage("stop")
    local before = collectgarbage("count")
    fn()
    local used = collectgarbage("count") - before
    collectgarbage("restart")
    return used * 1024
end

local function bigMessage()
    local r = rng(7)
    return { seq = 9001, location = { X = 1234.567, Y = -5, Z = 0.001 }, rotation = { X = 0, Y = 0, Z = 0.7071, W = 0.7071 },
        scale = { X = 1, Y = 1, Z = 1 }, tracks = { [0] = trackText(r, 4600), [1] = trackText(r, 1200) }, seated = true }
end

-- ---- item 4: received poses --------------------------------------------------------------------------------------
local EDGE_BLOBS = {
    "", "1", "1;", "1;2;3;4", "1;1;0,0,0;0,0,0,1;1,1,1", "1;1;0,0,0;0,0,0,1;1,1,1;", ";;;;", "1;;;;", "2;1;0,0,0;0,0,0,1;1,1,1",
    "1;x;0,0,0;0,0,0,1;1,1,1", "11;1;0,0,0;0,0,0,1;1,1,1", " 1;1;0,0,0;0,0,0,1;1,1,1",
    "1;1;0,0,0;0,0,0,1;1,1,1;0=bad text!", "1;1;0,0,0;0,0,0,1;1,1,1;c;s;9=abc;8=x;0=;0=a b;00=ab;0==a;c ;cs;S;C",
    "1;1;0,0,0;0,0,0,1;1,1,1;0=K1:AA;0=K2:BB;0=bad!", "1;1;0,0,0;0,0,0,1;1,1,1;7=x;1=y;3=z-_:9",
    "1;99999999999999999999;0,0,0;0,0,0,1;1,1,1", "1;1;0,0,0;0,0,0,0.5;1,1,1", "1;1;0,0,0;0,0,0,2;1,1,1",
    "1;1;20000001,0,0;0,0,0,1;1,1,1", "1;1;0,0,0;0,0,0,1;0.001,1,1", "1;1;0,0;0,0,0,1;1,1,1", "1;1;0,0,0,0;0,0,0,1;1,1,1",
    "1;1;-0.,1.,-2.5;0,0,0,1;1,1,1", "1;1;0,0,0;0,0,0,1;1,1,1;0=a\0b", "1;1;0,0,0;0,0,0,1;1,1,1;\0", "1;1\0;0,0,0;0,0,0,1;1,1,1",
    "1;1;0x10,0,0;0,0,0,1;1,1,1", "1;1;1e3,0,0;0,0,0,1;1,1,1", "1;1;0,0,0;0,0,0,1;1,1,1;;;c;;s;;",
    "1;1;0,0,0;0,0,0,1;1,1,1;5=" .. string.rep("A", 300) .. ";c",
}

test("decode gives the same result as 1.2.27 for edge cases and mutated messages (item 4)", function()
    for i, blob in ipairs(EDGE_BLOBS) do
        same(both(PoseMessage.decode, blob), both(Old.decode, blob), "edge " .. i)
    end
    same(both(PoseMessage.decode, 42), both(Old.decode, 42), "a number")
    same(both(PoseMessage.decode, nil), both(Old.decode, nil), "nil")
    local tooBig = "1;1;0,0,0;0,0,0,1;1,1,1;0=" .. string.rep("A", PoseMessage.MAX_BYTES)
    same(both(PoseMessage.decode, tooBig), both(Old.decode, tooBig), "too large")
    local justFits = "1;1;0,0,0;0,0,0,1;1,1,1;0=" .. string.rep("A", PoseMessage.MAX_BYTES - 26)
    eq(#justFits, PoseMessage.MAX_BYTES)
    same(both(PoseMessage.decode, justFits), both(Old.decode, justFits), "just fits")
    local r = rng(12345)
    local junk = { ";", ",", ".", "-", "=", "c", "s", "0", "1", "7", "8", "9", "x", " ", "\0", "!", ":", "_", "e", "|" }
    for n = 1, 3000 do
        local blob = Old.encode(sampleMsg(r))
        for _ = 1, r(0, 3) do
            local at, how = r(1, #blob + 1), r(0, 3)
            local j = junk[r(1, #junk)]
            if how == 0 then blob = blob:sub(1, at - 1) .. j .. blob:sub(at + 1)
            elseif how == 1 then blob = blob:sub(1, at - 1) .. j .. blob:sub(at)
            elseif how == 2 then blob = blob:sub(1, at - 1) .. blob:sub(at + 1)
            else blob = blob:sub(1, at) end
        end
        same(both(PoseMessage.decode, blob), both(Old.decode, blob), "mutation " .. n .. " " .. string.format("%q", blob))
    end
end)

test("decode reads a blob in place from an offset with the same result (item 4)", function()
    local r = rng(99)
    for n = 1, 200 do
        local blob = Old.encode(sampleMsg(r))
        local message = "P|" .. n .. "|" .. blob
        same(both(PoseMessage.decode, message, #message - #blob + 1), both(Old.decode, blob), "offset " .. n)
    end
    for i, blob in ipairs(EDGE_BLOBS) do
        same(both(PoseMessage.decode, "P|3|" .. blob, 5), both(Old.decode, blob), "edge at offset " .. i)
    end
    -- MAX_BYTES counts the blob only, not what comes before the offset
    local justFits = "1;1;0,0,0;0,0,0,1;1,1,1;0=" .. string.rep("A", PoseMessage.MAX_BYTES - 26)
    truthy(PoseMessage.decode("P|12345|" .. justFits, 9), "the prefix does not count")
    falsy(PoseMessage.decode("P|12345|" .. justFits .. "A", 9), "one byte over")
end)

test("decoding a received pose makes about one copy of its tracks, not five (item 4)", function()
    local blob = Old.encode(bigMessage())
    local msg
    local bytes = allocated(function() msg = PoseMessage.decode(blob) end)
    same(msg, Old.decode(blob))
    truthy(bytes < #blob * 1.5, ("decode allocated %d bytes for a %d byte blob"):format(bytes, #blob))
end)

test("parsing a P, A or S message copies its blob once and keeps every field as 1.2.27 (item 4)", function()
    local blob = Old.encode(bigMessage())
    local message = "P|12|" .. blob
    local kind, f
    local bytes = allocated(function() kind, f = Protocol.parse(message) end)
    eq(kind, "P"); eq(f.id, 12); sameText(f.blob, blob, "the blob")
    truthy(bytes < #blob * 1.5, ("parse allocated %d bytes for a %d byte blob"):format(bytes, #blob))
    local cases = { "P|12|x", "P||x", "P|1a|x", "P|12", "P|12|", "P|", "P|0012|a|b", "A|3|b|c", "S|-1|x", "S|7|",
        "P|99999999999999999999|x", "P|1 |x", "P| 1|x", "A|", "A", "P", "Px12|x", "P|\0|x", "P|5|\0;|", "W|7|1|hello",
        "J|3|Lily", "X|3", "V|4|E04|Lily", "G|4", "E|relay full", "Q|bye", "M|room|3", "K", "K|x", "Z|1|x", "",
        "P|12|1;2;a|b", "A|12|" .. blob }
    for _, m in ipairs(cases) do same(both(Protocol.parse, m), both(Old.parse, m), string.format("%q", m)) end
end)

test("a trusted decode leaves the track alphabet to the DLL but still drops NUL bytes and keeps the last good text", function()
    -- trusted (RemotePlayers' own path once it opts in): SBPose_Decode rejects every byte [%w%-_:] would, so the
    -- per-character scan is skipped; a NUL could cut the text at the binding's string boundary, so it is still refused.
    local base = "1;1;0,0,0;0,0,0,1;1,1,1;"
    local msg = assert(PoseMessage.decode(base .. "0=K1:AB;1=a b!", nil, true))
    eq(msg.tracks[0], "K1:AB"); eq(msg.tracks[1], "a b!")
    msg = assert(PoseMessage.decode(base .. "0=K1:AB;0=K2:\0junk;2=;9=x", nil, true))
    eq(msg.tracks[0], "K1:AB", "a text with a NUL is dropped: the earlier good one stays"); eq(msg.tracks[2], nil)
    eq(msg.tracks[9], nil)
    -- an untrusted decode (the mirror, tests) is unchanged
    eq(next(assert(PoseMessage.decode(base .. "1=a b!")).tracks), nil)
    -- on a good message the trusted result is the untrusted one, field for field
    local r = rng(4242)
    for n = 1, 300 do
        local blob = Old.encode(sampleMsg(r))
        same(both(PoseMessage.decode, blob, 1, true), both(Old.decode, blob), "trusted " .. n)
    end
end)

-- ---- item 16: sent poses -----------------------------------------------------------------------------------------
test("encode with a prefix gives exactly Protocol.pose(encode(msg)); without one exactly 1.2.27's blob (item 16)", function()
    local r = rng(2026)
    local function check(msg, what)
        local old = Old.encode(msg)
        sameText(PoseMessage.encode(msg), old, what)
        sameText(PoseMessage.encode(msg, "P|"), Protocol.pose(old), what .. " with the prefix")
    end
    check(bigMessage(), "big")
    check({ seq = 3, location = { X = 0, Y = 0, Z = 0 }, rotation = { X = 0, Y = 0, Z = 0, W = 1 }, tracks = {}, cutscene = true },
        "cutscene heartbeat (no tracks, no scale)")
    check({ seq = 3, location = { X = 0, Y = 0, Z = 0 }, rotation = { X = 0, Y = 0, Z = 0, W = 1 } }, "no tracks table")
    check({ seq = 1.0, location = { X = -0.001, Y = -0.0, Z = 0 / 0 }, rotation = { X = 1 / 0, Y = -1 / 0, Z = -0.000001,
        W = 1e300 }, scale = { X = 100.0, Y = 0.0001, Z = -12.5 }, tracks = { [2] = 17, [0] = "" }, seated = true,
        cutscene = true }, "odd numbers")
    for n = 1, 2000 do check(sampleMsg(r), "random " .. n) end
    -- number formatting itself, value by value (every float encode() writes goes through it)
    local values = { 0, -0.0, 1, -1, 0.5, -0.5, 0.1, 1e-9, -1e-9, 123456789.125, -2e7, 2e7, 0.004999, 0.005, -0.005,
        99.9999, 1 / 0, -1 / 0, 0 / 0, 1e300, -1e300, 2 ^ 63, math.mininteger, math.maxinteger }
    for i = 1, 3000 do values[#values + 1] = (r(0, 2 ^ 30) - 2 ^ 29) / (10 ^ r(0, 9)) end
    for i, v in ipairs(values) do
        local msg = { location = { X = v, Y = v, Z = v }, rotation = { X = v, Y = v, Z = v, W = v }, scale = { X = v, Y = v, Z = v } }
        sameText(PoseMessage.encode(msg), Old.encode(msg), "value " .. i .. " " .. tostring(v))
    end
end)

test("encoding a pose for the wire makes one copy of its tracks, not three (item 16)", function()
    local msg = bigMessage()
    local wire
    local bytes = allocated(function() wire = PoseMessage.encode(msg, "P|") end)
    sameText(wire, Protocol.pose(Old.encode(msg)), "the wire message")
    truthy(bytes < #wire * 1.5, ("encode allocated %d bytes for a %d byte message"):format(bytes, #wire))
end)
