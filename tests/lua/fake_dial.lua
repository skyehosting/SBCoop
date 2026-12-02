-- A fake punch dial (SBNet_ConnectCode) for fake_net, on the fake clock: STUN answers after 300 ms
-- (the reply code appears; without STUN a LAN-only reply after 1 s), then the gate of the host the
-- invite names decides: nothing (no accept yet), punches only (one way), or a lock 500 ms after the
-- first answer (the next CONNECT of a 1 s cadence) and the join. A host whose port changed is found
-- by IP (peer-reflexive). It gives up after 30 min.
local FakeGate = require("fake_gate")
local InviteCodec = require("InviteCodec")

local FakeDial = {}
FakeDial.__index = FakeDial

local STUN_MS, NO_STUN_MS, LOCK_MS, GIVE_UP_MS = 300, 1000, 500, 30 * 60000

local function net24(ip) return tostring(ip or ""):match("^(%d+%.%d+%.%d+)%.%d+$") end

-- o: { gates, place, invite (decoded), playerId, clientPort, now }
function FakeDial.new(o)
    -- own flags read LAN only (8) until STUN answers, as the DLL's PunchDialer::Info does
    return setmetatable({ gates = o.gates, place = o.place, invite = o.invite, playerId = o.playerId,
        clientPort = o.clientPort, since = o.now, phase = "stun", reply = "", punches = 0, path = "", hostEndpoint = "",
        ownFlags = 8, answeredAt = nil }, FakeDial)
end

function FakeDial:publicEndpoint() return self.place.public .. ":" .. (self.place.publicPort or self.clientPort) end
function FakeDial:lanEndpoint() return self.place.lan .. ":" .. self.clientPort end

function FakeDial:_makeReply(stun)
    local tokenBytes = self.invite.token
    local fields = { public = stun and { ip = self.place.public, port = self.place.publicPort or self.clientPort }
        or { ip = "0.0.0.0", port = 0 }, lan = { ip = self.place.lan, port = self.clientPort },
        flags = stun and self.place.flags or 8, tag = "\0\0\0\0" }
    local draft = InviteCodec.decode(InviteCodec.encode("reply", fields), "reply")
    fields.tag = FakeGate.tag(tokenBytes, draft.bytes:sub(1, 14))
    self.reply, self.ownFlags = InviteCodec.encode("reply", fields), fields.flags
end

-- The host's gate: on the LAN, at the invite's public endpoint, or at another port of its IP.
function FakeDial:_gate()
    local inv = self.invite
    local lan, public = inv.lan.ip .. ":" .. inv.lan.port, inv.public.ip .. ":" .. inv.public.port
    if net24(inv.lan.ip) == net24(self.place.lan) and self.gates[lan] then return self.gates[lan], "lan", lan end
    if self.gates[public] then return self.gates[public], "public", public end
    for endpoint, gate in pairs(self.gates) do
        if endpoint:match("^(.*):%d+$") == inv.public.ip and endpoint == gate:publicEndpoint() then
            return gate, "reflexive", endpoint
        end
    end
    return nil
end

local function hex(bytes) return (bytes:gsub(".", function(c) return string.format("%02x", c:byte()) end)) end

-- Advances the dial. -> nil, { state = 3, err } or { join = gate, observed, lan }
function FakeDial:step(now)
    if self.phase == "connected" or self.phase == "failed" then return nil end
    if self.reply == "" and now - self.since >= (self.place.stunDelay or (self.place.stun and STUN_MS or NO_STUN_MS)) then
        self:_makeReply(self.place.stun)
    end
    if self.reply ~= "" and self.phase == "stun" then self.phase = "dialing" end
    if now - self.since >= GIVE_UP_MS then
        self.phase = "failed"
        return { state = 3, err = "no answer from the host in 30 min" }
    end
    local gate, path, endpoint = self:_gate()
    if not gate or self.reply == "" and path ~= "lan" then return nil end
    local verdict = gate:admitCode({ token = hex(self.invite.token), playerId = self.playerId, public = self:publicEndpoint(),
        flags = self.place.flags, viaLan = path == "lan" }, now)
    if verdict == "closing" then
        self.phase = "failed"
        return { state = 3, err = "the host refused us: the session is closing" }
    end
    if verdict == "silent" then return nil end
    self.punches = self.punches + 1
    if verdict == "punch" or not self.answeredAt then
        self.phase, self.answeredAt = "answering", self.answeredAt or now
        if verdict == "punch" then return nil end
    end
    if now - self.answeredAt < LOCK_MS then return nil end
    self.phase, self.path, self.hostEndpoint = "connected", path, endpoint
    return { join = gate, observed = path == "lan" and self:lanEndpoint() or self:publicEndpoint(), lan = self:lanEndpoint() }
end

-- SBNet_ClientInfo: phase, flags (host << 8 | own), punches, path, reply code, host endpoint
function FakeDial:info()
    return self.phase, (self.invite.flags << 8) | self.ownFlags, self.punches, self.path, self.reply, self.hostEndpoint
end

return FakeDial
