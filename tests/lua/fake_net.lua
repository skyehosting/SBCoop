-- Fake SBCoopNet: an in-process relay (same rules as relay/sbcoop_relay.py) and per-client api
-- tables with the SBNet_* / SBPose_* functions, backed by fake_ue's pose memory. Since 1.2.0 every
-- api also has the invite bindings (spec 1.2.0 section 9): an in-game host gets a FakeGate (who may
-- join, host events), a dial by code runs a FakeDial, and each api sits at a fake network place:
--   net = { lan = "10.0.0.x", public = "198.51.100.x", publicPort = nil (the local port is kept),
--           flags = 0x25 (EIM, port kept, address filtering), stun = true, stunDelay = nil (300 ms) }
-- api.makeOld() removes the 1.2.0 bindings (a DLL older than the mod); api.makeNoWatch() only auto-accept's
-- two (a 1.2.0 DLL from before them); api.makeNoFreeze() only the freeze recorder's two and SBNet_OnGameThread
-- (a 1.2.2 DLL; the other two remove them as well). api.freezeWatches and api.beats record SBNet_FreezeWatch and
-- SBNet_Beat; api.gameThread = false makes SBNet_OnGameThread say the caller is not the game thread.
-- 1.3.0: api.perf records the SBPerf_* calls (see there); api.makeNoPerf() removes them (makeNoFreeze and older too).
-- api.hostCopies(text, excluded) is the player copying text in another
-- program; like the DLL's clipboard watch, the fake keeps only a reply code copied while it watches.
-- api.closeMs (nil: one tick) keeps a graceful close running, closing, that long (the DLL's takes up to 3 s).
local Fake = require("fake_ue")
local FakeDial = require("fake_dial")
local FakeGate = require("fake_gate")
local InviteCodec = require("InviteCodec")

local FakeNet = { clock = 0, gates = {}, places = 0, seq = 0 }

-- Forgets every fake host's endpoints (tests that dial by code start with it).
function FakeNet.reset() FakeNet.gates = {} end

-- ---- relay --------------------------------------------------------------------------------------
local Relay = {}
Relay.__index = Relay

function FakeNet.relay()
    return setmetatable({ clients = {}, nextId = 1, hosting = false, closed = false }, Relay)
end

function Relay:_sameLevel(c)
    local out = {}
    if c.level == "" then return out end
    for _, o in pairs(self.clients) do
        if o ~= c and o.name and o.level == c.level and (o.room or "") == (c.room or "") then out[#out + 1] = o end
    end
    return out
end

-- The session's roster (1.2.20), as RelayRules sends it: V|<id>|<level>|<name> to every other greeted client, and
-- G|<id> when one leaves. `noRoster` makes an older relay that sends neither.
function Relay:_announce(c)
    if self.noRoster then return end
    for _, o in pairs(self.clients) do
        if o ~= c and o.name and (o.room or "") == (c.room or "") then
            o.inbox[#o.inbox + 1] = "V|" .. c.id .. "|" .. c.level .. "|" .. c.name
        end
    end
end

function Relay:receive(c, text)
    local kind, rest = text:sub(1, 1), text:sub(3)
    if not c.name then
        if kind ~= "H" then return end
        local proto, name = rest:match("^(%d+)|(.*)$")
        if proto ~= "2" then c.inbox[#c.inbox + 1] = "E|protocol mismatch"; return end
        c.name = name
        local motd = self.gate and (self.gate.hostName .. "'s game") or "fake relay"
        c.inbox[#c.inbox + 1] = "W|" .. c.id .. "|2|" .. motd
        if not self.noRoster then
            for _, o in pairs(self.clients) do
                if o ~= c and o.name then c.inbox[#c.inbox + 1] = "V|" .. o.id .. "|" .. o.level .. "|" .. o.name end
            end
        end
        self:_announce(c)
        if self.gate then self.gate:greeted(c) end
        return
    end
    if kind == "P" or kind == "S" then -- S: sounds (1.2.24), forwarded like poses
        for _, o in ipairs(self:_sameLevel(c)) do o.inbox[#o.inbox + 1] = kind .. "|" .. c.id .. "|" .. rest end
    elseif kind == "A" then
        c.appearance = rest
        for _, o in ipairs(self:_sameLevel(c)) do o.inbox[#o.inbox + 1] = "A|" .. c.id .. "|" .. rest end
    elseif kind == "L" then
        if rest == c.level then return end
        for _, o in ipairs(self:_sameLevel(c)) do
            o.inbox[#o.inbox + 1] = "X|" .. c.id
            c.inbox[#c.inbox + 1] = "X|" .. o.id
        end
        c.level = rest
        for _, o in ipairs(self:_sameLevel(c)) do
            o.inbox[#o.inbox + 1] = "J|" .. c.id .. "|" .. c.name
            if c.appearance then o.inbox[#o.inbox + 1] = "A|" .. c.id .. "|" .. c.appearance end
            c.inbox[#c.inbox + 1] = "J|" .. o.id .. "|" .. o.name
            if o.appearance then c.inbox[#c.inbox + 1] = "A|" .. o.id .. "|" .. o.appearance end
        end
        self:_announce(c)
    elseif kind == "R" and self.rooms then -- 1.2.26: rooms (a dedicated relay; an in-game host has none)
        for _, o in ipairs(self:_sameLevel(c)) do
            o.inbox[#o.inbox + 1] = "X|" .. c.id
            c.inbox[#c.inbox + 1] = "X|" .. o.id
        end
        c.room = rest
        local count = 1
        for _, o in pairs(self.clients) do
            if o ~= c and o.name and (o.room or "") == rest then count = count + 1 end
        end
        for _, o in ipairs(self:_sameLevel(c)) do
            o.inbox[#o.inbox + 1] = "J|" .. c.id .. "|" .. c.name
            if c.appearance then o.inbox[#o.inbox + 1] = "A|" .. c.id .. "|" .. c.appearance end
            c.inbox[#c.inbox + 1] = "J|" .. o.id .. "|" .. o.name
            if o.appearance then c.inbox[#c.inbox + 1] = "A|" .. o.id .. "|" .. o.appearance end
        end
        c.inbox[#c.inbox + 1] = "M|" .. rest .. "|" .. count
    elseif kind == "K" then
        c.inbox[#c.inbox + 1] = "K"
    end
end

function Relay:join(c)
    c.id = self.nextId
    self.nextId = self.nextId + 1
    c.level, c.name, c.appearance = "", nil, nil
    self.clients[c.id] = c
end

function Relay:leave(c)
    if not self.clients[c.id] then return end
    for _, o in ipairs(self:_sameLevel(c)) do o.inbox[#o.inbox + 1] = "X|" .. c.id end
    self.clients[c.id] = nil
    if c.name and not self.noRoster then
        for _, o in pairs(self.clients) do if o.name then o.inbox[#o.inbox + 1] = "G|" .. c.id end end
    end
end

-- A graceful close starts: every greeted client is told the session is over (Q|reason).
function Relay:announceClose(reason)
    for _, c in pairs(self.clients) do
        if c.name then c.inbox[#c.inbox + 1] = "Q|" .. reason end
    end
end

-- The socket closes: every client is dropped (BYE) and nobody gets in until it opens again.
function Relay:shutDown()
    self.closed = true
    local all = {}
    for _, c in pairs(self.clients) do all[#all + 1] = c end
    for _, c in ipairs(all) do c.drop("the relay closed the connection") end
end

-- ---- api tables --------------------------------------------------------------------------------
local function net24(ip) return tostring(ip or ""):match("^(%d+%.%d+%.%d+)%.%d+$") end

-- Unique, repeatable hex (the fake BCryptGenRandom).
local function randomHex(bytes)
    FakeNet.seq = FakeNet.seq + 1
    local x, out = FakeNet.seq * 2654435761 % 4294967296, {}
    for i = 1, bytes do
        x = (x * 1103515245 + 12345 + i) % 2147483648
        out[i] = string.format("%02x", (x >> 16) & 0xFF)
    end
    local hex = table.concat(out)
    return hex:match("^0+$") and ("1" .. hex:sub(2)) or hex
end

local CONFIG_KEYS = { stun = true, stun_change = true, admission = true, trusted = true, client_port = true,
    player_id = true, invite_token = true }
local INVITE_BINDINGS = { "SBNet_Configure", "SBNet_RandomHex", "SBNet_HostPoll", "SBNet_HostInvite",
    "SBNet_HostAccept", "SBNet_HostAllow", "SBNet_HostForget", "SBNet_HostNetwork", "SBNet_NetCheck",
    "SBNet_NetCheckResult", "SBNet_ConnectCode", "SBNet_ClientInfo", "SBNet_ReadCode", "SBNet_CopyText",
    "SBNet_PasteText" }
local WATCH_BINDINGS = { "SBNet_ClipboardWatch", "SBNet_ClipboardReply" }
local FREEZE_BINDINGS = { "SBNet_FreezeWatch", "SBNet_Beat", "SBNet_OnGameThread" }
local PERF_BINDINGS = { "SBPerf_Start", "SBPerf_Stop", "SBPerf_Active", "SBPerf_Frame", "SBPerf_Begin", "SBPerf_End",
    "SBPerf_Note", "SBPerf_LuaKB" }

-- relays: host string -> Relay (what "connect" can reach); net: this api's network place (see above)
function FakeNet.api(relays, net)
    net = net or {}
    FakeNet.places = FakeNet.places + 1
    local place = { lan = net.lan or ("10.0.0." .. (20 + FakeNet.places % 200)),
        public = net.public or ("198.51.100." .. (20 + FakeNet.places % 200)), publicPort = net.publicPort,
        flags = net.flags or 0x25, stun = net.stun ~= false, stunDelay = net.stunDelay }
    local api = { sent = {}, encodes = 0, place = place, config = {}, configured = {}, copies = {}, pastes = 0,
        allows = {}, forgets = {}, accepts = {}, codeDials = 0, netSummary = nil }
    local client = { inbox = {} }
    local state, lastError = 0, ""
    local hosted = nil
    local dial = nil
    local encoders = {}
    local received = {}
    local remaps = {}

    local function clientPort() return math.tointeger(tonumber(api.config.client_port)) or 25562 end
    local function gateEndpoints(gate) return { gate:publicEndpoint(), gate:lanEndpoint() } end
    local function unregister(gate)
        if not gate then return end
        for _, e in ipairs(gateEndpoints(gate)) do if FakeNet.gates[e] == gate then FakeNet.gates[e] = nil end end
    end

    function api.SBNet_Version() return "SBCoopNet fake" end
    function api.SBNet_Now() return FakeNet.clock end
    -- A close started by SBNet_HostClose finishes on the first call after the clock moved (one tick), or
    -- after api.closeMs.
    local function settleClose()
        if hosted and hosted.closingAt and FakeNet.clock > hosted.closingAt + (api.closeMs or 0) then
            unregister(hosted.gate)
            hosted = nil
            relays["127.0.0.1"]:shutDown()
        end
    end
    function api.SBNet_HostStart(port, max, hostName)
        settleClose()
        if hosted and hosted.closingAt then return false, "the last session is still closing" end
        hosted = { port = port }
        relays["127.0.0.1"] = relays["127.0.0.1"] or FakeNet.relay()
        local relay = relays["127.0.0.1"]
        relay.closed = false
        if api.SBNet_HostPoll then -- a 1.2.0 DLL: invite admission
            local token = api.config.invite_token or randomHex(8)
            hosted.gate = FakeGate.new({ api = api, relay = relay, port = port, hostName = hostName or "Player",
                place = place, token = token, admission = api.config.admission, trusted = api.config.trusted,
                now = FakeNet.clock })
            relay.gate = hosted.gate
            for _, e in ipairs(gateEndpoints(hosted.gate)) do FakeNet.gates[e] = hosted.gate end
        else
            relay.gate = nil
        end
        api.hostName = hostName
        return true, ""
    end
    function api.SBNet_HostStop()
        if hosted then
            unregister(hosted.gate)
            relays["127.0.0.1"]:shutDown()
        end
        hosted = nil
    end
    api.closeReasons = {}
    function api.SBNet_HostClose(reason)
        settleClose()
        if not hosted then return false, "not hosting" end
        if hosted.closingAt then return false, "already closing" end
        api.closeReasons[#api.closeReasons + 1] = reason
        relays["127.0.0.1"]:announceClose(reason)
        hosted.closingAt = FakeNet.clock
        if hosted.gate then hosted.gate.closing = true end
        return true, ""
    end
    function api.SBNet_HostInfo()
        settleClose()
        if not hosted then return false, 0, 0, false end
        local n = 0
        for _ in pairs(relays["127.0.0.1"].clients) do n = n + 1 end
        return true, hosted.port, n, hosted.closingAt ~= nil
    end
    function api.gate() return hosted and hosted.gate end
    function api.quit() api.SBNet_HostStop() end

    -- the address a host sees a kind-0 CONNECT of ours come from
    local function sourceFor(host)
        if host == "127.0.0.1" or host == "localhost" or host == "::1" then return "127.0.0.1" end
        if net24(host) and net24(host) == net24(place.lan) then return place.lan end
        return place.public
    end

    api.connects = 0
    function api.SBNet_Connect(host, port)
        api.connects = api.connects + 1
        dial = nil
        local relay = relays[host]
        api.connectedTo = { host = host, port = port }
        if relay == "blackhole" then -- packets dropped: the connect never completes
            state, lastError = 1, ""
            return true, ""
        end
        if not relay then
            state, lastError = 3, "cannot connect to " .. host
            return true, ""
        end
        if relay.closed then -- the host's port answers ICMP unreachable
            state, lastError = 3, "refused (no SBCoop host on that port)"
            return true, ""
        end
        client.ownClient, client.playerId, client.observed, client.lan = false, nil, nil, nil
        if relay.gate then
            local own = relay.gate.api == api
            local verdict = relay.gate:admitAddress(sourceFor(host), own)
            if verdict ~= "ok" then
                state, lastError = 3, "the host refused us: " .. (verdict == "closing" and "the session is closing"
                    or "this host uses invite codes: ask for one")
                return true, ""
            end
            client.ownClient, client.playerId = own, api.config.player_id
            client.observed, client.lan = sourceFor(host) .. ":50001", place.lan .. ":50001"
        end
        client.inbox = {}
        relay:join(client)
        client.relay = relay
        state = 2
        return true, ""
    end
    function api.SBNet_Disconnect()
        if client.relay then client.relay:leave(client) end
        client.relay = nil
        client.inbox = {} -- like NetClient::disconnect, which drops the link and what it received
        dial = nil
        state, lastError = 0, ""
    end
    local function stepDial()
        if not dial then return end
        local action = dial:step(FakeNet.clock)
        if not action then return end
        if action.state then state, lastError = action.state, action.err end
        if action.join then
            client.inbox = {}
            client.ownClient, client.playerId, client.observed, client.lan = false, api.config.player_id, action.observed,
                action.lan
            action.join.relay:join(client)
            client.relay = action.join.relay
            state = 2
        end
    end
    function api.SBNet_State()
        stepDial()
        return state, lastError
    end
    function api.SBNet_Send(text, droppable)
        api.sent[#api.sent + 1] = text
        if state ~= 2 or not client.relay then return false end
        client.relay:receive(client, text)
        return true
    end
    function api.SBNet_Poll()
        return table.remove(client.inbox, 1)
    end
    function api.SBNet_Stats() return "fake" end
    -- the relay drops us (BYE, a timeout): the link closes, what arrived before stays readable
    function client.drop(reason)
        if client.relay then client.relay:leave(client) end
        client.relay = nil
        state, lastError = 3, reason
    end
    function api.kick() client.drop("relay closed the connection") end
    -- the network thread closes the link (BYE); what it queued before stays readable
    function api.closeLink(reason) client.drop(reason) end
    -- a message from the relay is waiting to be polled (as if the network thread had queued it)
    function api.arrive(text) client.inbox[#client.inbox + 1] = text end

    -- ---- 1.2.0: invite joining (spec section 9) --------------------------------------------------
    function api.SBNet_Configure(key, value)
        if not CONFIG_KEYS[key] then return false, "unknown key " .. tostring(key) end
        if key == "admission" and value ~= "invite" and value ~= "open" then return false, "bad admission" end
        api.config[key] = value
        api.configured[#api.configured + 1] = key
        local gate = hosted and hosted.gate
        if gate and key == "admission" then gate.admission = value end
        if gate and key == "trusted" then gate.trusted = value end
        return true, ""
    end
    function api.SBNet_RandomHex(bytes) return randomHex(bytes) end
    function api.SBNet_HostPoll()
        local gate = hosted and not hosted.closingAt and hosted.gate
        return gate and gate:poll(FakeNet.clock) or nil
    end
    function api.SBNet_HostInvite(rotate)
        local gate = hosted and hosted.gate
        if not gate then return nil, nil, "not hosting" end
        if rotate then gate.token = randomHex(8) end
        return gate:invite(), gate.token, ""
    end
    function api.SBNet_HostAccept(code)
        local gate = hosted and hosted.gate
        api.accepts[#api.accepts + 1] = code
        if not gate then return false, "not hosting" end
        return gate:accept(code, FakeNet.clock)
    end
    function api.SBNet_HostAllow(record)
        api.allows[#api.allows + 1] = record
        local gate = hosted and hosted.gate
        return gate ~= nil and gate:allow(record)
    end
    function api.SBNet_HostForget(id)
        api.forgets[#api.forgets + 1] = id
        local gate = hosted and hosted.gate
        return gate and gate:forget(id) or 0
    end
    function api.SBNet_HostNetwork()
        local gate = hosted and hosted.gate
        if not gate then return 0, "", "", 0 end
        return gate:flags(), gate.mapped and gate:publicEndpoint() or "", gate:lanEndpoint(), 1
    end
    function api.SBNet_NetCheck()
        if api.netCheckAt and FakeNet.clock - api.netCheckAt < 2000 then return false, "already running" end
        api.netCheckAt = FakeNet.clock
        return true, ""
    end
    function api.SBNet_NetCheckResult()
        if not api.netCheckAt then return "idle", "", "" end
        if FakeNet.clock - api.netCheckAt < 2000 then return "running", "", "" end
        return "done", api.netSummary or "endpoint-independent mapping, port kept, address-and-port filtering", ""
    end
    function api.SBNet_ConnectCode(code, auto)
        api.connects, api.codeDials = api.connects + 1, api.codeDials + 1
        api.dialedCode, api.dialedAuto = code, auto
        local invite, err = InviteCodec.decode(code, "invite")
        if not invite then return false, err end
        if client.relay then client.relay:leave(client) end
        client.relay, client.inbox = nil, {}
        dial = FakeDial.new({ gates = FakeNet.gates, place = place, invite = invite, playerId = api.config.player_id,
            clientPort = clientPort(), now = FakeNet.clock })
        state, lastError = 1, ""
        return true, api.dialWarning or "" -- a started dial may come with a warning
    end
    function api.SBNet_ClientInfo()
        stepDial()
        if not dial then return "idle", 0, 0, "", "", "" end
        return dial:info()
    end
    function api.dial() return dial end
    function api.SBNet_ReadCode(code)
        local f, err = InviteCodec.decode(code)
        if not f then return nil, "", err end
        return f.kind, string.format("public %s:%d lan %s:%d flags %d", f.public.ip, f.public.port, f.lan.ip, f.lan.port,
            f.flags), ""
    end
    function api.SBNet_CopyText(text)
        api.clipboard = text
        api.copies[#api.copies + 1] = text
        return true
    end
    function api.SBNet_PasteText()
        api.pastes = api.pastes + 1
        return api.clipboard
    end
    -- Auto-accept (section 7): the DLL's clipboard watch, which hands Lua a reply code copied while it
    -- watches (in its printed form, once) and nothing else; watch off drops a kept one.
    api.watching, api.watchCalls = false, {}
    function api.SBNet_ClipboardWatch(on)
        on = on == true
        if on ~= api.watching then api.keptReply = nil end
        api.watching = on
        api.watchCalls[#api.watchCalls + 1] = on
        return true
    end
    function api.SBNet_ClipboardReply()
        local code = api.keptReply
        api.keptReply = nil
        return code
    end
    function api.hostCopies(text, excluded)
        api.clipboard = text
        if not api.watching or excluded or not api.SBNet_ClipboardReply then return end
        local f = InviteCodec.decode(text, "reply")
        if f then api.keptReply = InviteCodec.encode("reply", { public = f.public, lan = f.lan, flags = f.flags, tag = f.tag }) end
    end
    -- The freeze recorder: the watch's path and mod version as given, and every beat in order.
    api.freezeWatches, api.beats = {}, {}
    function api.SBNet_FreezeWatch(path, version)
        api.freezeWatches[#api.freezeWatches + 1] = { path = path, version = version }
        return true
    end
    function api.SBNet_Beat(step) api.beats[#api.beats + 1] = step end
    -- api.gameThread = false: the calls come from another thread (UE4SS ran the queued tick on an animation worker).
    function api.SBNet_OnGameThread() return api.gameThread ~= false end
    -- sound sharing's sending side (1.2.24): api.soundQueue holds what the tap took since the last take
    api.soundQueue = ""
    function api.SBSound_Install(address)
        assert(math.type(address) == "integer", "SBSound_Install(integer address)")
        api.soundInstalledWith = address
        return true, 0
    end
    function api.SBSound_SetMine(text) api.soundMine = text end
    function api.SBSound_Take()
        local q = api.soundQueue
        api.soundQueue = ""
        return q
    end
    function api.SBSound_Stats() return "installed=1" end
    -- the travel dry run's reads (1.2.21): api.travelReport, else a game that is not build 26123051
    function api.SBTravel_Probe() return api.travelReport or "pin=0;stamp=0;size=0;header=0;code=0;camp=0;warp=0" end
    -- the performance log (1.3.0): api.perf.calls lists every SBPerf_* call in order as text ("Start", "Frame",
    -- "Begin 1", "End 1", "Note <text>", "LuaKB <kb>", "Stop"), whether on or not; api.perf.refuse = "why" makes the
    -- next starts refuse; api.perf.on = false is the DLL stopping by itself (its 4 MiB cap). (1.3.0 review)
    -- api.perf.seconds is SBPerf_Start's optional third argument (the DLL's own deadline).
    api.perf = { calls = {}, on = false }
    local function perfCall(text) api.perf.calls[#api.perf.calls + 1] = text end
    function api.SBPerf_Start(path, header, seconds)
        perfCall("Start")
        api.perf.path, api.perf.header, api.perf.seconds = path, header, seconds
        if api.perf.refuse then return nil, api.perf.refuse end
        api.perf.on = true
        return true
    end
    function api.SBPerf_Stop() perfCall("Stop"); api.perf.on = false end
    function api.SBPerf_Active() return api.perf.on end
    function api.SBPerf_Frame() perfCall("Frame") end
    function api.SBPerf_Begin(section) perfCall("Begin " .. tostring(section)) end
    function api.SBPerf_End(section) perfCall("End " .. tostring(section)) end
    function api.SBPerf_Note(text) perfCall("Note " .. tostring(text)) end
    function api.SBPerf_LuaKB(kb) perfCall("LuaKB " .. tostring(kb)) end
    -- a DLL from before 1.3.0 (every older one below removes them too)
    function api.makeNoPerf()
        for _, name in ipairs(PERF_BINDINGS) do api[name] = nil end
    end
    function api.makeNoFreeze()
        for _, name in ipairs(FREEZE_BINDINGS) do api[name] = nil end
        api.makeNoPerf()
    end
    function api.makeNoWatch()
        for _, name in ipairs(WATCH_BINDINGS) do api[name] = nil end
        api.makeNoFreeze()
    end
    function api.makeOld()
        for _, name in ipairs(INVITE_BINDINGS) do api[name] = nil end
        api.makeNoWatch()
    end

    function api.SBPose_FindArrays(address, n)
        return table.concat(Fake.arraysAt(address, n), ",")
    end
    -- Like the DLL: the array must hold exactly n bones (a poseable's, or a skeletal mesh component's own).
    function api.SBPose_ReadBone(address, offset, n, index)
        local arr, count = Fake.boneArray(address, offset)
        if not arr or count ~= n or #arr ~= n then return nil end
        local b = arr[index + 1]
        local q = b.Q or { X = 0, Y = 0, Z = 0, W = 1 }
        return b.X, b.Y, b.Z, q.X, q.Y, q.Z, q.W
    end
    FakeNet.texts = FakeNet.texts or {}
    -- What every encode sent for each slot, in order ({ [slot] = { pose, ... } }): the poses as the DLL encoded them.
    api.sentPoses = {}
    local function encodePose(slot, pose, n, keyframe)
        local key = ""
        for _, b in ipairs(pose) do key = key .. (b.tag or "") .. "@" .. b.X .. "," end
        if not keyframe and encoders[slot] == key then return nil end
        encoders[slot] = key
        api.encodes = api.encodes + 1
        local id = #FakeNet.texts + 1
        FakeNet.texts[id] = Fake.copy(pose)
        api.sentPoses[slot] = api.sentPoses[slot] or {}
        table.insert(api.sentPoses[slot], FakeNet.texts[id])
        return (keyframe and "K" or "D") .. n .. ":p" .. id
    end
    -- From a poseable's pose (the capture rig) or straight from a part's own pose (its local pose array).
    function api.SBPose_Encode(slot, address, offset, n, keyframe, rdb, tdb)
        assert(offset == Fake.LIVE_OFFSET or offset == Fake.SK_LIVE_OFFSET, "encode from the wrong array")
        api.encodedFrom = api.encodedFrom or {}
        api.encodedFrom[offset] = (api.encodedFrom[offset] or 0) + 1
        local arr, count = Fake.boneArray(address, offset)
        if not arr or count ~= n or #arr ~= n then return nil end
        return encodePose(slot, arr, n, keyframe)
    end
    -- ---- the finished pose (SBCoopNet 1.2.16): the read buffer the index names, in each bone's parent space ------
    api.parents = {}
    function api.SBPose_ReadInt32(address, offset)
        assert(math.type(address) == "integer" and math.type(offset) == "integer", "SBPose_ReadInt32(address, offset)")
        return Fake.readInt32(address, offset)
    end
    function api.SBPose_SetParents(slot, csv)
        if math.type(slot) ~= "integer" or slot < 0 or slot > 7 then return false end
        local list = {}
        for v in tostring(csv):gmatch("[^,]+") do list[#list + 1] = math.tointeger(tonumber(v)) end
        api.parents[slot] = list
        return true
    end
    local function finished(address, csOffset, indexOffset, n)
        local read = Fake.readInt32(address, indexOffset)
        if read ~= 0 and read ~= 1 then return nil end
        if Fake.readInt32(address, indexOffset - 4) ~= 1 - read then return nil end -- one buffer: no finished pose
        local arr, count = Fake.boneArray(address, csOffset + 16 * read)
        if not arr or count ~= n or #arr ~= n then return nil end
        return arr
    end
    -- bone i relative to bone p, as the DLL turns component space into parent space: places by difference (the fake
    -- sums them), rotations undone (conj(parent) times child), the scale kept (a mirrored one too: since 1.2.17 the
    -- DLL turns it the engine's way); a parent whose rotation is no unit quaternion refuses it, as the DLL does
    local Quat = require("Quat")
    local IDENTITY_Q = { X = 0, Y = 0, Z = 0, W = 1 }
    local function unit(q)
        q = q or IDENTITY_Q
        return math.abs(1 - (q.X * q.X + q.Y * q.Y + q.Z * q.Z + q.W * q.W)) <= 0.01
    end
    local function relative(arr, i, p)
        local b = arr[i + 1]
        if p == nil or p < 0 then return { X = b.X, Y = b.Y, Z = b.Z, tag = b.tag, Q = b.Q, S = b.S } end
        local a = arr[p + 1]
        if not unit(a.Q) then return nil end
        local q = Quat.multiply(Quat.conjugate(a.Q or IDENTITY_Q), b.Q or IDENTITY_Q)
        return { X = b.X - a.X, Y = b.Y - a.Y, Z = b.Z - a.Z, tag = b.tag, Q = q, S = b.S }
    end
    -- the whole pose in parent space; else nil, the first bone refused (-1: none in particular) and why (as the DLL's
    -- TurnRefusal: 1 a parent rotation not normalized, 2 parents that do not fit, 3 unreadable)
    local function localPose(slot, address, csOffset, indexOffset, n)
        local arr = finished(address, csOffset, indexOffset, n)
        local parents = api.parents[slot]
        if not parents or #parents ~= n then return nil, -1, 2 end
        if not arr then return nil, -1, 3 end
        local pose = {}
        for i = 0, n - 1 do
            pose[i + 1] = relative(arr, i, parents[i + 1])
            if not pose[i + 1] then return nil, i, 1 end
        end
        return pose
    end
    -- like the DLL: the text, nil when nothing moved, false when it could not be read or turned into parent space
    function api.SBPose_EncodeFinished(slot, address, csOffset, indexOffset, n, keyframe, rdb, tdb)
        api.encodedFinished = (api.encodedFinished or 0) + 1
        local pose = localPose(slot, address, csOffset, indexOffset, n)
        if not pose then
            api.refusedFinished = (api.refusedFinished or 0) + 1
            return false
        end
        return encodePose(slot, pose, n, keyframe)
    end
    function api.SBPose_CheckFinished(slot, address, csOffset, indexOffset, n)
        local pose, bad, why = localPose(slot, address, csOffset, indexOffset, n)
        if pose then return true, -1, 0 end
        return false, bad, why
    end
    function api.SBPose_ReadFinishedBone(address, csOffset, indexOffset, n, index, parent)
        local arr = finished(address, csOffset, indexOffset, n)
        if not arr or index < 0 or index >= n then return nil end
        local b = relative(arr, index, parent)
        if not b then return nil end
        local q = b.Q or IDENTITY_Q
        local s = b.S or { X = 1, Y = 1, Z = 1 }
        return b.X, b.Y, b.Z, q.X, q.Y, q.Z, q.W, s.X, s.Y, s.Z
    end
    function api.SBPose_ResetEncoder(slot) encoders[slot] = nil end
    function api.SBPose_Decode(peer, track, text)
        local id = tonumber(text:match(":p(%d+)$"))
        if not id or not FakeNet.texts[id] then return false end
        received[peer] = received[peer] or {}
        received[peer][track] = FakeNet.texts[id]
        return true
    end
    function api.SBPose_SetRemap(peer, track, csv)
        remaps[peer .. ":" .. track] = csv
        return true
    end
    function api.SBPose_Apply(peer, track, address, offset, n, alpha)
        if offset ~= Fake.LIVE_OFFSET then return false end
        local pose = received[peer] and received[peer][track]
        local mine = Fake.pose[address]
        if not pose or not mine or mine.n ~= n then return false end
        mine.live = Fake.copy(pose)
        api.applied = (api.applied or 0) + 1
        return true, mine.live[1].X, mine.live[1].Y, mine.live[1].Z
    end
    -- 1.2.22: the pose a delay behind; the fake keeps no history, so it applies the newest and records the delay
    function api.SBPose_ApplyDelayed(peer, track, address, offset, n, delay)
        assert(type(delay) == "number", "SBPose_ApplyDelayed(..., delayMs)")
        api.delays = api.delays or {}
        api.delays[#api.delays + 1] = delay
        return api.SBPose_Apply(peer, track, address, offset, n, -1)
    end
    function api.SBPose_Forget(peer) received[peer] = nil end
    -- the object's print while the fake engine has it (Fake.printOf), nil once it is freed or was never an object
    function api.SBPose_ObjectPrint(address)
        assert(math.type(address) == "integer", "SBPose_ObjectPrint(integer address)")
        return Fake.printOf(address)
    end
    api.remaps = remaps
    return api
end

return FakeNet
