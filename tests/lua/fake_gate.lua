-- The fake in-game host's admission and router (spec 1.2.0 sections 2 and 3), for fake_net: who may
-- join, the host events the Lua reads (M, U, F, T), the invite it makes and the replies it accepts.
-- A joiner by code gets in only after coop_accept of its reply (a 60 s burst toward its public
-- endpoint) or as a remembered friend (a knock toward its stored endpoint), or from the same LAN.
-- Kind 0 (connect <ip>) gets in from the host's own LAN, in open admission, or for the host's own
-- loopback client; anyone else gets the invite-codes REFUSE and one T per IP.
local CodeText = require("CodeText")
local InviteCodec = require("InviteCodec")

local FakeGate = {}
FakeGate.__index = FakeGate

local STUN_MS = 300
local BURST_MS = 60000

-- 8 bytes from 16 hex digits.
function FakeGate.bytes(hex)
    return (hex:gsub("%x%x", function(h) return string.char(tonumber(h, 16)) end))
end

-- The fake's stand-in for the reply tag (the DLL uses HMAC-SHA256): FNV-1a over token, "SBA1", body.
function FakeGate.tag(tokenBytes, body14)
    local h = 0x811C9DC5
    for _, s in ipairs({ tokenBytes, "SBA1", body14 }) do
        for i = 1, #s do h = ((h ~ s:byte(i)) * 0x01000193) & 0xFFFFFFFF end
    end
    return string.char(h >> 24, (h >> 16) & 0xFF, (h >> 8) & 0xFF, h & 0xFF)
end

local function net24(ip) return tostring(ip or ""):match("^(%d+%.%d+%.%d+)%.%d+$") end

-- o: { api, relay, port, hostName, place = { lan, public, publicPort, flags, stun }, token (hex), admission, trusted, now }
function FakeGate.new(o)
    return setmetatable({ api = o.api, relay = o.relay, port = o.port, hostName = o.hostName, place = o.place,
        token = o.token, admission = o.admission or "invite", trusted = o.trusted or "", startedAt = o.now,
        events = {}, accepted = {}, allowed = {}, tried = {}, mapped = false, unmapped = false, closing = false,
        accepts = 0, oneWay = false }, FakeGate)
end

function FakeGate:publicEndpoint() return self.place.public .. ":" .. (self.place.publicPort or self.port) end
function FakeGate:lanEndpoint() return self.place.lan .. ":" .. self.port end

function FakeGate:sameLan(ip)
    return ip ~= "127.0.0.1" and net24(ip) ~= nil and net24(ip) == net24(self.place.lan)
end

function FakeGate:_trusted(ip)
    for range in tostring(self.trusted):gmatch("[^,]+") do
        local base, bits = range:match("^(%d+%.%d+%.%d+%.%d+)/(%d+)$")
        if base and tonumber(bits) == 8 and ip:match("^(%d+)%.") == base:match("^(%d+)%.") then return true end
    end
    return false
end

-- The next host event; the STUN answer (M, or U without STUN) comes 300 ms after the start.
function FakeGate:poll(now)
    if not self.mapped and not self.unmapped and now - self.startedAt >= (self.place.stunDelay or STUN_MS) then
        if self.place.stun then
            self.mapped = true
            self.events[#self.events + 1] = string.format("M|%d|%s|stun1.fake:3478,stun2.fake:3478", self.place.flags,
                self:publicEndpoint())
        else
            self.unmapped = true
            self.events[#self.events + 1] = "U|no answer from 2 STUN servers"
        end
    end
    return table.remove(self.events, 1)
end

function FakeGate:flags() return self.mapped and self.place.flags or 8 end

-- The invite for the current mapping (LAN only until M).
function FakeGate:invite()
    local public = self.mapped and { ip = self.place.public, port = self.place.publicPort or self.port } or { ip = "0.0.0.0", port = 0 }
    return InviteCodec.encode("invite", { public = public, lan = { ip = self.place.lan, port = self.port },
        flags = self:flags(), token = FakeGate.bytes(self.token) })
end

-- Kind 0 from `source` (an IP). -> "ok" | "invite_only" | "closing"
function FakeGate:admitAddress(source, own)
    if self.closing then return "closing" end
    if own or self.admission == "open" or self:sameLan(source) or self:_trusted(source) then return "ok" end
    if not self.tried[source] then
        self.tried[source] = true
        self.events[#self.events + 1] = "T|" .. CodeText.maskIps(source)
    end
    return "invite_only"
end

-- A CONNECT by code. d: { token (hex), playerId, public, flags, viaLan }. -> "ok" | "punch" (the
-- host's packets reach the joiner, not the reverse) | "silent" | "closing"
function FakeGate:admitCode(d, now)
    if self.closing then return "closing" end
    if d.token ~= self.token then return "silent" end -- a bad tag: no answer at all
    if d.viaLan then return "ok" end
    local burst = self.accepted[d.public]
    local open = (burst and burst > now) or (d.playerId ~= nil and self.allowed[d.playerId] == d.public)
    if not open then return "silent" end
    if self.oneWay then return "punch" end
    if (self.place.flags >> 4) & 3 == 3 and (d.flags & 3) == 2 then return "punch" end -- APDF host, EDM joiner
    return "ok"
end

-- coop_accept. -> ok, message (the masked target or a typed error)
function FakeGate:accept(code, now)
    local f, err = InviteCodec.decode(code, "reply")
    if not f then return false, err end
    if f.tag ~= FakeGate.tag(FakeGate.bytes(self.token), f.bytes:sub(1, 14)) then return false, "tag_mismatch" end
    local target = f.public.ip ~= "0.0.0.0" and f.public or f.lan
    if target.ip == "0.0.0.0" or target.port == 0 then return false, "bad_address" end
    if target.ip .. ":" .. target.port == self:publicEndpoint() then return false, "that is your own address" end
    self.accepted[target.ip .. ":" .. target.port] = now + BURST_MS
    self.accepts = self.accepts + 1
    return true, "letting " .. CodeText.maskIps(target.ip) .. " through for 60 s"
end

function FakeGate:allow(record)
    local id, pub = tostring(record):match("^(%x+)|([^|]*)|")
    if not id then return false end
    self.allowed[id] = pub
    return true
end

function FakeGate:forget(id)
    local n = 0
    for key in pairs(self.allowed) do
        if id == "all" or key == id then
            self.allowed[key] = nil
            n = n + 1
        end
    end
    return n
end

-- A joiner said hello: F for a player id that is not the host's own client; it stays knocked.
function FakeGate:greeted(c)
    if c.ownClient or not c.playerId then return end
    self.events[#self.events + 1] = string.format("F|%s|%s|%s|%s", c.playerId, c.name, c.observed or "", c.lan or "")
    self.allowed[c.playerId] = c.observed
end

return FakeGate
