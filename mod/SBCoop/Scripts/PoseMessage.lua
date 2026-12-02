-- The pose blob carried by P messages (docs/BLOBS.md). Pure Lua.
--   "1;<seq>;<lx>,<ly>,<lz>;<qx>,<qy>,<qz>,<qw>;<sx>,<sy>,<sz>;<track>=<text>;...[;c]"
-- The transform is the world transform of the sender's body mesh; each track text comes from
-- SBPose_Encode and is opaque here. A last field "c" (since 1.2.15): the sender is in one of the game's cutscenes,
-- so receivers hide them (older receivers skip a field that is no track).
local PoseMessage = {
    MAX_BYTES = 192 * 1024, -- the relays' pose limit
    MAX_TRACK = 7,
    MAX_COORD = 2e7,        -- cm: far beyond any map
}

-- A plain decimal ("-12.5"), as encode() writes: no exponents, hex, inf or nan.
local function decimal(text)
    if type(text) ~= "string" or not text:match("^%-?%d+%.?%d*$") then return nil end
    return tonumber(text)
end

local FORMATS = {} -- (1.2.28) "%.<places>f" built once per precision, not on every number

-- The bytes 1.2.27 made with gsub("(%..-)0+$", "%1"):gsub("%.$", ""): trailing zeros after the point go, then a
-- point left last. (1.2.28) Done by looking at the last bytes: encode() runs every frame for 10 numbers, and the two
-- gsub calls made pattern work and short strings each time; most numbers end in a nonzero digit and are kept as they are.
local function num(v, places)
    local format = FORMATS[places]
    if not format then
        format = "%." .. places .. "f"
        FORMATS[places] = format
    end
    local s = string.format(format, v or 0)
    local e = #s
    local last = s:byte(e)
    if last == 48 or last == 46 then -- "0" or "."
        local dot = s:find(".", 1, true)
        if dot then
            while e > dot and s:byte(e) == 48 do e = e - 1 end
            if e == dot then e = dot - 1 end
            s = s:sub(1, e)
        end
    end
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

---@param msg { seq: integer, location: table, rotation: table, scale: table, tracks: table<integer, string>, cutscene: boolean|nil,
---             seated: boolean|nil }  seated (1.2.24): resting in a chair ("s"; older decoders skip fields they do not know)
---@param prefix string|nil  (1.2.28) put in front, in the same string: encode(msg, "P|") is exactly
---                          Protocol.pose(encode(msg)) without copying every track text twice more on the way
function PoseMessage.encode(msg, prefix)
    local l, q, s = msg.location, msg.rotation, msg.scale or { X = 1, Y = 1, Z = 1 }
    -- (1.2.28) One concat of every piece, a track text being a piece of its own: 1.2.27 copied each text into
    -- "<id>=<text>", copied it again joining the fields, and Protocol.pose copied it a third time.
    local parts = {
        (prefix or "") .. "1;" .. tostring(msg.seq or 0)
            .. ";" .. num(l.X, 2) .. "," .. num(l.Y, 2) .. "," .. num(l.Z, 2)
            .. ";" .. num(q.X, 5) .. "," .. num(q.Y, 5) .. "," .. num(q.Z, 5) .. "," .. num(q.W, 5)
            .. ";" .. num(s.X, 3) .. "," .. num(s.Y, 3) .. "," .. num(s.Z, 3),
    }
    local ids = {}
    for id in pairs(msg.tracks or {}) do ids[#ids + 1] = id end
    table.sort(ids)
    for _, id in ipairs(ids) do
        parts[#parts + 1] = ";" .. tostring(id) .. "="
        parts[#parts + 1] = msg.tracks[id]
    end
    if msg.cutscene then parts[#parts + 1] = ";c" end
    if msg.seated then parts[#parts + 1] = ";s" end
    return table.concat(parts)
end

local find, byte, sub = string.find, string.byte, string.sub
local EQUALS, ZERO, MAX_DIGIT, C, S = 61, 48, 48 + PoseMessage.MAX_TRACK, 99, 115 -- "=", "0", "7", "c", "s"

-- Decodes a pose blob: the whole of `blob`, or (1.2.28) the part from byte `from` on, so a caller holding the relay's
-- "P|<id>|<blob>" message needs no copy of it. Same checks and the same result as 1.2.27, which split the blob into a
-- table of field copies first: (1.2.28) the fields are now found in place and only the five short header fields and
-- each kept track text are copied (a received pose was copied about five times, every frame, from every player).
---@param from integer|nil  first byte of the blob in `blob` (1)
---@param trusted boolean|nil  (1.2.28) the track texts go straight to SBPose_Decode, which accepts only K/D, digits,
---       one ':' and base64url digits and changes nothing when it refuses a text: the per-character [%w%-_:] check is
---       then left to it (it was most of the cost). A text holding a NUL is still dropped here (the DLL binding might
---       read only up to it). Without it (the mirror, tests) every text is checked here as before.
function PoseMessage.decode(blob, from, trusted)
    if type(blob) ~= "string" then return nil, "not a string" end
    from = from or 1
    local last = #blob
    if last - from + 1 > PoseMessage.MAX_BYTES then return nil, "too large" end
    -- the first five fields: the version, seq, location, rotation and scale
    local s1 = find(blob, ";", from, true)
    local s2 = s1 and find(blob, ";", s1 + 1, true)
    local s3 = s2 and find(blob, ";", s2 + 1, true)
    local s4 = s3 and find(blob, ";", s3 + 1, true)
    if not s4 or s1 ~= from + 1 or byte(blob, from) ~= 49 then return nil, "unknown pose version" end -- "1;"
    local s5 = find(blob, ";", s4 + 1, true)
    local field2 = sub(blob, s1 + 1, s2 - 1)
    local seq = field2:match("^%d+$") and tonumber(field2)
    local location = triple(sub(blob, s2 + 1, s3 - 1), -PoseMessage.MAX_COORD, PoseMessage.MAX_COORD)
    local qx, qy, qz, qw = sub(blob, s3 + 1, s4 - 1):match("^([^,]+),([^,]+),([^,]+),([^,]+)$")
    local scale = triple(sub(blob, s4 + 1, (s5 or last + 1) - 1), 0.01, 100)
    qx, qy, qz, qw = decimal(qx), decimal(qy), decimal(qz), decimal(qw)
    if not (seq and location and scale and qx and qy and qz and qw) then return nil, "bad transform" end
    local len2 = qx * qx + qy * qy + qz * qz + qw * qw
    if len2 < 0.5 or len2 > 1.5 then return nil, "bad rotation" end
    -- the rest: "<track>=<text>" (a later one for the same track wins), "c" and "s"; anything else is skipped
    local tracks, cutscene, seated = {}, false, false
    local start = s5 and s5 + 1
    while start do
        local stop = find(blob, ";", start, true)
        local e = (stop or last + 1) - 1 -- the field is blob[start..e]
        if e == start then
            local b = byte(blob, start)
            if b == C then cutscene = true elseif b == S then seated = true end
        elseif e > start + 1 and byte(blob, start + 1) == EQUALS then
            local d = byte(blob, start)
            if d >= ZERO and d <= MAX_DIGIT then
                if trusted then
                    local text = sub(blob, start + 2, e)
                    if not find(text, "\0", 1, true) then tracks[d - ZERO] = text end
                else
                    -- the 1.2.27 check "^(%d)=([%w%-_:]+)$", in place: ';' is outside the class, so the run stops
                    -- at the field's end at the latest
                    local _, runEnd = find(blob, "^[%w%-_:]*", start + 2)
                    if runEnd == e then tracks[d - ZERO] = sub(blob, start + 2, e) end
                end
            end
        end
        start = stop and stop + 1
    end
    return {
        seq = seq,
        location = location,
        rotation = { X = qx, Y = qy, Z = qz, W = qw },
        scale = scale,
        tracks = tracks,
        cutscene = cutscene,
        seated = seated,
    }
end

return PoseMessage
