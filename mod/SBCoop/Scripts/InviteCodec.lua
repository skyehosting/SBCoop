-- Invite and reply codes as bytes (spec 1.2.0 section 1): Crockford Base32 (0-9 A-Z without I L O U,
-- most significant bit first, groups of 6 joined by "-"), CRC-16/CCITT-FALSE stored big-endian.
--   invite "SBJ1-" + 24 bytes: [0] 0x11, [1..4] public IPv4, [5..6] port, [7..10] LAN IPv4,
--          [11..12] port, [13] flags, [14..21] token, [22..23] CRC over 0..21
--   reply  "SBA1-" + 20 bytes: [0] 0x12, the same endpoints and flags, [14..17] tag, [18..19] CRC
-- The DLL makes and checks every code. The mod decodes one only to read the host's flags and to move
-- a saved invite to the host endpoint that actually answered; the DLL reads that result again
-- (SBNet_ReadCode) before it is kept. Pure Lua; tests build fake codes with it.
local InviteCodec = {}

local ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
local VALUE = {}
for i = 1, #ALPHABET do
    local c = ALPHABET:sub(i, i)
    VALUE[c], VALUE[c:lower()] = i - 1, i - 1
end
VALUE.O, VALUE.o, VALUE.I, VALUE.i, VALUE.L, VALUE.l = 0, 0, 1, 1, 1, 1

local KINDS = {
    invite = { prefix = "SBJ1", kindByte = 0x11, size = 24, chars = 39 },
    reply = { prefix = "SBA1", kindByte = 0x12, size = 20, chars = 32 },
}

function InviteCodec.crc16(bytes)
    local crc = 0xFFFF
    for i = 1, #bytes do
        crc = crc ~ (bytes:byte(i) << 8)
        for _ = 1, 8 do
            crc = (crc & 0x8000) ~= 0 and (((crc << 1) ~ 0x1021) & 0xFFFF) or ((crc << 1) & 0xFFFF)
        end
    end
    return crc
end

function InviteCodec.toBase32(bytes)
    local out, acc, bits = {}, 0, 0
    for i = 1, #bytes do
        acc, bits = (acc << 8) | bytes:byte(i), bits + 8
        while bits >= 5 do
            bits = bits - 5
            local v = (acc >> bits) & 31
            out[#out + 1] = ALPHABET:sub(v + 1, v + 1)
        end
        acc = acc & ((1 << bits) - 1)
    end
    if bits > 0 then
        local v = (acc << (5 - bits)) & 31
        out[#out + 1] = ALPHABET:sub(v + 1, v + 1)
    end
    return table.concat(out)
end

-- -> exactly `size` bytes, or nil (a character outside the alphabet, a wrong length, stray bits).
function InviteCodec.fromBase32(chars, size)
    if #chars ~= (size * 8 + 4) // 5 then return nil end
    local out, acc, bits = {}, 0, 0
    for i = 1, #chars do
        local v = VALUE[chars:sub(i, i)]
        if not v then return nil end
        acc, bits = (acc << 5) | v, bits + 5
        if bits >= 8 then
            bits = bits - 8
            out[#out + 1] = string.char((acc >> bits) & 0xFF)
            acc = acc & ((1 << bits) - 1)
        end
    end
    if #out ~= size or acc ~= 0 then return nil end
    return table.concat(out)
end

local function grouped(chars)
    local groups = {}
    for i = 1, #chars, 6 do groups[#groups + 1] = chars:sub(i, i + 5) end
    return table.concat(groups, "-")
end

-- Seals a payload (without its CRC) into a code of `kind`.
local function seal(kind, body)
    local crc = InviteCodec.crc16(body)
    return KINDS[kind].prefix .. "-" .. grouped(InviteCodec.toBase32(body .. string.char(crc >> 8, crc & 0xFF)))
end

local function ip(bytes, at)
    return string.format("%d.%d.%d.%d", bytes:byte(at, at + 3))
end

local function port(bytes, at)
    return bytes:byte(at) * 256 + bytes:byte(at + 1)
end

-- Reads a code. -> { kind, version, bytes, public, lan, flags, token|tag } or nil, error
-- (mistyped, newer_version, wrong_kind: the DLL's words), `want` = "invite"/"reply"/nil.
function InviteCodec.decode(code, want)
    local text = tostring(code or ""):upper():gsub("[%s%-]", "")
    if #text > 96 then return nil, "mistyped" end
    local letter, version = text:sub(1, 4):gsub("O", "0"):gsub("[IL]", "1"):match("^SB([JA])(%d)$")
    if not letter then return nil, "mistyped" end
    local kind = letter == "J" and "invite" or "reply"
    if want and kind ~= want then return nil, "wrong_kind" end
    if tonumber(version) > 1 then return nil, "newer_version" end
    if tonumber(version) == 0 then return nil, "mistyped" end
    local spec = KINDS[kind]
    local bytes = InviteCodec.fromBase32(text:sub(5), spec.size)
    if not bytes then return nil, "mistyped" end
    if InviteCodec.crc16(bytes:sub(1, spec.size - 2)) ~= port(bytes, spec.size - 1) then return nil, "mistyped" end
    local other = kind == "invite" and KINDS.reply.kindByte or KINDS.invite.kindByte
    if bytes:byte(1) == other then return nil, "wrong_kind" end
    if bytes:byte(1) ~= spec.kindByte or (bytes:byte(14) & 0xC0) ~= 0 then return nil, "newer_version" end
    local fields = { kind = kind, version = 1, bytes = bytes, flags = bytes:byte(14),
        public = { ip = ip(bytes, 2), port = port(bytes, 6) }, lan = { ip = ip(bytes, 8), port = port(bytes, 12) } }
    if not InviteCodec.usableOrNone(fields.public) or not InviteCodec.usableOrNone(fields.lan)
        or (fields.public.ip == "0.0.0.0" and fields.lan.ip == "0.0.0.0") then
        return nil, "bad_address"
    end
    if kind == "invite" then fields.token = bytes:sub(15, 22) else fields.tag = bytes:sub(15, 18) end
    return fields
end

-- An endpoint of a code: none (0.0.0.0:0), or an IPv4 below the multicast range, not 0.x.x.x, with
-- a port (the DLL's own check is stricter; this one only keeps junk out of what the mod saves).
function InviteCodec.usableOrNone(e)
    if e.ip == "0.0.0.0" then return e.port == 0 end
    local first = tonumber(e.ip:match("^(%d+)%."))
    return first ~= nil and first ~= 0 and first < 224 and e.port ~= 0
end

local function ipBytes(text)
    local a, b, c, d = tostring(text or ""):match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
    if not (a and b and c and d) or a > 255 or b > 255 or c > 255 or d > 255 then return nil end
    return string.char(a, b, c, d)
end

local function portBytes(p)
    p = math.tointeger(p)
    if not p or p < 0 or p > 65535 then return nil end
    return string.char(p >> 8, p & 0xFF)
end

-- "a.b.c.d:port" -> ip, port (IPv4 only, as codes are); nil for anything else.
function InviteCodec.splitEndpoint(text)
    local host, p = tostring(text or ""):match("^(%d+%.%d+%.%d+%.%d+):(%d%d?%d?%d?%d?)$")
    p = tonumber(p)
    if not host or not ipBytes(host) or not p or p < 1 or p > 65535 then return nil end
    return host, math.tointeger(p)
end

-- Builds a code from fields { public = {ip, port}, lan = {ip, port}, flags, token (8 bytes) | tag (4 bytes) }.
function InviteCodec.encode(kind, f)
    local spec = KINDS[kind]
    local parts = { string.char(spec.kindByte), ipBytes(f.public.ip), portBytes(f.public.port), ipBytes(f.lan.ip),
        portBytes(f.lan.port), string.char((f.flags or 0) & 0xFF) }
    for i = 2, 5 do if parts[i] == nil then return nil end end
    local secret = kind == "invite" and f.token or f.tag
    if type(secret) ~= "string" or #secret ~= (kind == "invite" and 8 or 4) then return nil end
    return seal(kind, table.concat(parts) .. secret)
end

-- The invite `code` with its public or LAN endpoint (`which`) set to "ip:port"; the token and the
-- rest stay. -> the new code (the same when nothing changed), or nil when it cannot be read.
function InviteCodec.withEndpoint(code, endpoint, which)
    local f = InviteCodec.decode(code, "invite")
    local host, p = InviteCodec.splitEndpoint(endpoint)
    if not f or not host or (which ~= "public" and which ~= "lan") then return nil end
    f[which] = { ip = host, port = p }
    return InviteCodec.encode("invite", f)
end

return InviteCodec
