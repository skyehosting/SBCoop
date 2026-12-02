-- 1.3.0: tests for the enemy_stream group (each fails before its feature and passes with it).
-- The receiver side of enemy streaming: the wire kinds B/N/O/Z/D (Protocol), RelayConnection's own-echo filter,
-- CoopSession's routing to EnemyStream / EnemyWatch, and EnemyStream itself (copies, range rules, caps, overlap,
-- opacity). Everything the other groups build (EnemyWatch, EnemyFinder, RemotePlayers:builtThisTick, the location
-- lookup) is faked here.
local Fake = require("fake_ue")
local Protocol = require("Protocol")
local PoseMessage = require("PoseMessage")
local Appearance = require("Appearance")
local NetLink = require("NetLink")
local RelayConnection = require("RelayConnection")
local CoopSession = require("CoopSession")
local UObjects = require("UObjects")
local ComponentFactory = require("ComponentFactory")
local Puppet = require("Puppet")

local function loadStream()
    local ok, mod = pcall(require, "EnemyStream")
    if not ok then error("EnemyStream.lua: " .. tostring(mod), 2) end
    return mod
end

local CLASS = "CH_M_NA_34_Blueprint_C"
local NAME = "CH_M_NA_34_Blueprint_C_2147471384"
local MESH = "/Game/Art/Character/Monster/CH_M_NA_34/CH_M_NA_34.CH_M_NA_34"
local BONES = { "root", "pelvis", "spine", "head" }

local function lookDoc(mesh, bones, extra)
    local doc = Appearance.newDocument()
    doc.tracks[0] = { mesh = mesh or MESH, bones = bones or BONES }
    doc.components[1] = { kind = "SK", parent = -1, socket = "", mesh = mesh or MESH, visible = true,
        location = { X = 0, Y = 0, Z = 0 }, rotation = { Pitch = 0, Yaw = 0, Roll = 0 }, scale = { X = 1, Y = 1, Z = 1 },
        follow = 0, physics = "", shadow = true, materials = {} }
    if extra then doc.components[2] = extra end
    return doc
end

local function lookBlob(mesh, bones, extra) return Appearance.encode(lookDoc(mesh, bones, extra)) end

local function poseBlob(seq, at, track)
    return PoseMessage.encode({ seq = seq, location = at or { X = 0, Y = 0, Z = 0 }, rotation = { X = 0, Y = 0, Z = 0, W = 1 },
        scale = { X = 1, Y = 1, Z = 1 }, tracks = { [0] = track or "Kabc" } })
end

-- ---- Protocol: builders (client -> relay) ------------------------------------------------------

test("protocol: B, N, O, Z builders", function()
    eq(Protocol.interest(true, 20, 35), "B|1|20|35")
    eq(Protocol.interest(false, 20, 20), "B|0|20|20")
    eq(Protocol.interest(true, 0.2, 999), "B|1|1|200", "ranges clamped to 1-200 m")
    eq(Protocol.interest(true, 12.6, 7.4), "B|1|13|7", "whole metres")
    eq(Protocol.enemyPose(3, "1;5;0,0,0;0,0,0,1;1,1,1;0=Kab"), "N|3|1;5;0,0,0;0,0,0,1;1,1,1;0=Kab")
    eq(Protocol.enemyLook(4, CLASS, NAME, "v1\nB"), "O|4|" .. CLASS .. "|" .. NAME .. "|v1\nB")
    eq(Protocol.enemyGone(255), "Z|255")
end)

test("protocol: builders refuse a bad eid, class, name or an oversized message", function()
    falsy(Protocol.enemyPose(0, "x"), "eid 0")
    falsy(Protocol.enemyPose(256, "x"), "eid 256")
    falsy(Protocol.enemyPose(1.5, "x"), "eid 1.5")
    falsy(Protocol.enemyGone(-1), "eid -1")
    falsy(Protocol.enemyLook(1, "Bad|Class", NAME, "b"), "a class with '|'")
    falsy(Protocol.enemyLook(1, CLASS, "a b", "b"), "a name with a space")
    falsy(Protocol.enemyLook(1, string.rep("A", 97), NAME, "b"), "a class over 96 chars")
    truthy(Protocol.enemyLook(1, string.rep("A", 96), NAME, "b"), "96 chars")
    falsy(Protocol.enemyLook(1, "", NAME, "b"), "an empty class")
    falsy(Protocol.enemyPose(1, string.rep("x", Protocol.MAX_ENEMY_POSE)), "N over 24 KiB")
    truthy(Protocol.enemyPose(1, string.rep("x", Protocol.MAX_ENEMY_POSE - 8)), "N under 24 KiB")
    eq(Protocol.MAX_ENEMY_POSE, 24 * 1024)
    eq(Protocol.MAX_ENEMY_LOOK, 32 * 1024)
    falsy(Protocol.enemyLook(1, CLASS, NAME, string.rep("x", Protocol.MAX_ENEMY_LOOK)), "O over 32 KiB")
end)

-- ---- Protocol: parse (relay -> client) ---------------------------------------------------------

test("protocol: N, O, Z and D parse", function()
    local kind, f = Protocol.parse("N|7|3|1;5;0,0,0;0,0,0,1;1,1,1;0=Kab")
    eq(kind, "N")
    eq(f.id, 7, "sender")
    eq(f.eid, 3)
    eq(f.blob, "1;5;0,0,0;0,0,0,1;1,1,1;0=Kab")
    kind, f = Protocol.parse("O|7|4|" .. CLASS .. "|" .. NAME .. "|v1\nB;0;x|y")
    eq(kind, "O")
    eq(f.id, 7)
    eq(f.eid, 4)
    eq(f.class, CLASS)
    eq(f.name, NAME)
    eq(f.blob, "v1\nB;0;x|y", "the blob is the rest, '|' and all")
    kind, f = Protocol.parse("Z|12|255")
    eq(kind, "Z")
    eq(f.id, 12)
    eq(f.eid, 255)
    kind, f = Protocol.parse("D|1|35")
    eq(kind, "D")
    eq(f.on, true)
    eq(f.enemyM, 35)
    kind, f = Protocol.parse("D|0|0")
    eq(kind, "D")
    eq(f.on, false)
end)

test("protocol: junk N/O/Z/D is nil", function()
    for _, m in ipairs({ "N|7|0|blob", "N|7|256|blob", "N|x|3|blob", "N|7|3", "N|7|3|", "O|7|3|Bad Class|" .. NAME .. "|b",
        "O|7|3|" .. CLASS .. "|" .. string.rep("n", 97) .. "|b", "O|7|3|" .. CLASS .. "|b", "Z|7|0", "Z|7", "Z|7|3|x",
        "D|2|20", "D|1|201", "D|1|x", "D|1", "B|1|20|20",
        "N|7|3|" .. string.rep("x", Protocol.MAX_ENEMY_POSE + 1),
        "O|7|3|" .. CLASS .. "|" .. NAME .. "|" .. string.rep("x", Protocol.MAX_ENEMY_LOOK + 1) }) do
        falsy(Protocol.parse(m), m:sub(1, 40))
    end
end)

test("protocol: the older kinds parse as before", function()
    local kind, f = Protocol.parse("P|3|1;2;0,0,0;0,0,0,1;1,1,1")
    eq(kind, "P")
    eq(f.id, 3)
    eq(f.blob, "1;2;0,0,0;0,0,0,1;1,1,1")
    kind, f = Protocol.parse("W|5|2|motd")
    eq(kind, "W")
    eq(f.id, 5)
    kind, f = Protocol.parse("X|9")
    eq(kind, "X")
    eq(f.id, 9)
    eq(Protocol.parse("K"), "K")
    falsy(Protocol.parse("Y|1|2"), "an unknown kind")
end)

-- ---- RelayConnection: our own N/O/Z are not handed on -------------------------------------------

test("relay connection: own N/O/Z echoes are dropped, others' and D are handed on", function()
    local inbox = {
        "N|5|1|" .. poseBlob(1), "O|5|1|" .. CLASS .. "|" .. NAME .. "|v1", "Z|5|1", -- ours (id 5)
        "N|6|2|" .. poseBlob(1), "O|6|2|" .. CLASS .. "|" .. NAME .. "|v1", "Z|6|2", "D|1|20",
    }
    local native = {
        poll = function() return table.remove(inbox, 1) end,
        state = function() return NetLink.STATE_CONNECTED end,
        now = function() return 0 end, send = function() return true end, disconnect = function() end,
    }
    local conn = RelayConnection.new(native, { info = function() end }, function() return "Eve" end, function() end)
    conn._target, conn._id, conn._helloSent = { dialsItself = function() return false end }, 5, true
    local got = {}
    conn:pump(0, { message = function(kind, f) got[#got + 1] = kind .. ":" .. tostring(f.id) end })
    eq(table.concat(got, ","), "N:6,O:6,Z:6,D:nil")
end)

-- ---- CoopSession routing ----------------------------------------------------------------------

-- An object whose every method does nothing (returns nil), with `fields` on top.
local function stub(fields)
    return setmetatable(fields or {}, { __index = function() return function() end end })
end

local function sessionSetup(opts)
    opts = opts or {}
    local s = { order = {}, calls = {} }
    local function rec(text) s.calls[#s.calls + 1] = text end
    s.inbox = {}
    s.connection = stub({
        id = function() if opts.offline then return nil end return 1 end,
        send = function(_, text)
            if text:sub(1, 1) ~= "K" then s.order[#s.order + 1] = text:sub(1, 1) end -- (the keepalive aside)
            return true
        end,
        pump = function(_, _, on)
            if s.welcome then s.welcome = false; on.welcome() end
            for _, m in ipairs(s.inbox) do on.message(m[1], m[2]) end
            s.inbox = {}
        end,
    })
    s.broadcast = stub({
        tick = function(_, _, _, _, send) if s.sendLevel then s.sendLevel = false; send("L|Map", false) end end,
        level = function() return "Map" end,
    })
    s.remotes = stub({ count = function() return 0 end, describe = function() return {} end,
        nameOf = function() return "Eve" end,
        onLeave = function(_, id) rec("remotes:onLeave " .. id) end })
    if not opts.noStream then
        s.stream = {
            onPose = function(_, id, eid, blob) rec(string.format("stream:onPose %d %d %s", id, eid, blob)) end,
            onLook = function(_, id, eid, class, name, blob)
                rec(string.format("stream:onLook %d %d %s %s %s", id, eid, class, name, blob))
            end,
            onGone = function(_, id, eid) rec(string.format("stream:onGone %d %d", id, eid)) end,
            onSenderLeft = function(_, id) rec("stream:onSenderLeft " .. id) end,
            clear = function() rec("stream:clear") end,
            syncInterest = function(_, force)
                if force then s.order[#s.order + 1] = "B" end
                rec("stream:syncInterest " .. tostring(force))
                return s.syncOk ~= false -- (1.3.0 review) false: the send was refused
            end,
            tick = function(_, now, world, cutscene, framesDrive)
                rec(string.format("stream:tick %s %s %s", tostring(now), tostring(cutscene), tostring(framesDrive)))
            end,
            frame = function(_, now) rec("stream:frame " .. now) end,
        }
    end
    if not opts.noWatch then
        s.watch = { setDemand = function(_, on, m) rec(string.format("watch:setDemand %s %s", tostring(on), tostring(m))) end }
    end
    s.native = stub({ now = function() return 1000 end, hostInfo = function() return false end })
    s.session = CoopSession.new({
        native = s.native, connection = s.connection, broadcast = s.broadcast, avatar = stub(), remotes = s.remotes,
        settings = stub({ get = function() return "Eve" end }), peers = stub(), friends = stub({ all = function() return {} end }),
        autoConnect = stub(), config = { KeepaliveSeconds = 2 }, log = stub(), console = stub(), net = stub(),
        invites = stub(), autoAccept = stub(), join = stub(), netCheck = stub(), clipboard = stub(),
        enemyStream = s.stream, enemyWatch = s.watch,
    })
    return s
end

local function has(s, text)
    for _, c in ipairs(s.calls) do if c == text then return true end end
    return false
end

test("session: N/O/Z go to the enemy stream, D to the enemy watch, X to both remotes and the stream", function()
    local s = sessionSetup()
    s.inbox = {
        { "N", { id = 6, eid = 2, blob = "pose" } },
        { "O", { id = 6, eid = 2, class = CLASS, name = NAME, blob = "look" } },
        { "Z", { id = 6, eid = 2 } },
        { "D", { on = true, enemyM = 35 } },
        { "X", { id = 6 } },
    }
    s.session:tick()
    truthy(has(s, "stream:onPose 6 2 pose"), "N")
    truthy(has(s, "stream:onLook 6 2 " .. CLASS .. " " .. NAME .. " look"), "O")
    truthy(has(s, "stream:onGone 6 2"), "Z")
    truthy(has(s, "watch:setDemand true 35"), "D")
    truthy(has(s, "remotes:onLeave 6"), "X: the player")
    truthy(has(s, "stream:onSenderLeft 6"), "X: their enemies")
end)

test("session: without the enemy deps every kind is ignored as in 1.2.28", function()
    local s = sessionSetup({ noStream = true, noWatch = true })
    s.inbox = {
        { "N", { id = 6, eid = 2, blob = "pose" } }, { "O", { id = 6, eid = 2, class = CLASS, name = NAME, blob = "l" } },
        { "Z", { id = 6, eid = 2 } }, { "D", { on = true, enemyM = 35 } }, { "X", { id = 6 } },
    }
    s.session:tick()
    s.session:frame(1016)
    truthy(has(s, "remotes:onLeave 6"), "X still reaches the players")
end)

test("session: B is sent after H/L on welcome; the stream ticks and moves its copies every frame", function()
    local s = sessionSetup()
    s.welcome, s.sendLevel = true, true
    s.session:tick()
    eq(table.concat(s.order, ""), "LB", "L first, then B (forced), in the welcome's tick")
    truthy(has(s, "stream:tick 1000 false false"), "the stream's tick")
    s.calls = {}
    s.session:tick()
    truthy(has(s, "stream:syncInterest false"), "later ticks: B only when a value changed (the stream decides)")
    s.session:frame(1016)
    truthy(has(s, "stream:frame 1016"), "frame")
end)

test("session: a forced B that was refused is forced again next tick, until it is sent (1.3.0 review)", function()
    local s = sessionSetup()
    s.welcome, s.syncOk = true, false
    s.session:tick()
    truthy(has(s, "stream:syncInterest true"), "the welcome's B")
    s.calls = {}
    s.session:tick()
    truthy(has(s, "stream:syncInterest true"), "refused: forced again")
    s.syncOk = true
    s.calls = {}
    s.session:tick()
    truthy(has(s, "stream:syncInterest true"), "forced once more, sent this time")
    s.calls = {}
    s.session:tick()
    truthy(has(s, "stream:syncInterest false"), "sent: back to only-on-a-change")
    falsy(has(s, "stream:syncInterest true"))
end)

test("session: offline, no B is asked for; a dropped link clears the copies and the demand", function()
    local s = sessionSetup({ offline = true })
    s.session:tick()
    falsy(has(s, "stream:syncInterest false") or has(s, "stream:syncInterest true"), "nothing sent offline")
    s.session:_clearRemotes()
    truthy(has(s, "stream:clear"), "copies gone with the connection")
    truthy(has(s, "watch:setDemand false 0"), "nobody wants our enemies any more")
end)

-- ---- EnemyStream --------------------------------------------------------------------------------

local function fakePuppet(key, name)
    local p = { id = key, name = name, builds = 0, poses = {}, ticks = 0, hiddenState = false, destroyed = false,
        isAlive = true, updates = 0 }
    function p:build(world, doc, transform, fallback)
        self.builds, self.world, self.doc, self.transform, self.fallback = self.builds + 1, world, doc, transform, fallback
        return not self.failBuild
    end
    function p:update(doc)
        if not Appearance.sameStructure(self.doc, doc) then return false end
        self.doc, self.updates = doc, self.updates + 1
        return true
    end
    function p:onPose(msg) self.poses[#self.poses + 1] = msg end
    function p:tick() self.ticks = self.ticks + 1 end
    function p:setHidden(on) self.hiddenState = on == true end
    function p:hidden() return self.hiddenState end
    function p:alive() return self.isAlive and not self.destroyed end
    function p:destroy() self.destroyed = true end
    function p:partFor() return nil end
    function p:document() return self.doc end
    return p
end

local function streamSetup(opts)
    opts = opts or {}
    local EnemyStream = loadStream()
    local s = { sent = {}, puppets = {}, decoded = {}, forgotten = {}, lines = {}, locations = {}, built = false,
        candidates = {}, scans = 0, now = 0, here = { X = 0, Y = 0, Z = 0 } }
    s.enabled, s.friendM, s.enemyM, s.opacity = opts.enabled ~= false, opts.friendM or 20, opts.enemyM or 20, opts.opacity
    s.settings = {
        enabled = function() return s.enabled end,
        range = function(_, which) return which == "friend" and s.friendM or s.enemyM end,
    }
    if s.opacity then s.settings.opacity = function() return s.opacity end end
    local function line(fmt, ...) s.lines[#s.lines + 1] = string.format(fmt, ...) end
    s.log = { info = function(_, fmt, ...) line(fmt, ...) end, warn = function(_, fmt, ...) line(fmt, ...) end,
        warnOnce = function(_, _, fmt, ...) line(fmt, ...) end }
    s.native = {
        decode = function(_, key, track, text) s.decoded[#s.decoded + 1] = { key = key, track = track, text = text } return true end,
        forget = function(_, key) s.forgotten[#s.forgotten + 1] = key end,
    }
    s.objects = opts.objects or { live = function(_, held) return held and held.object or nil end }
    s.finder = { candidates = function(_, now, o) s.scans = s.scans + 1; s.scanOpts = o; return s.candidates end }
    s.deps = {
        objects = s.objects, native = s.native,
        puppetFactory = opts.puppetFactory or function(key, name)
            local p = fakePuppet(key, name)
            s.puppets[#s.puppets + 1] = p
            return p
        end,
        locationOf = function(id) return s.locations[id] end,
        builtThisTick = function() return s.built end,
        here = function() return s.here end,
        finder = opts.noFinder and nil or s.finder,
        settings = s.settings,
        send = function(text, droppable) s.sent[#s.sent + 1] = { text = text, droppable = droppable } return true end,
        config = opts.config or { EnemyOpacity = 100 },
        clock = function() return s.now end,
        log = s.log, beat = function() end,
    }
    s.stream = EnemyStream.new(s.deps)
    s.world = opts.world or { name = "world" }
    -- sender 7 stands 5 m from you, its enemy 3 m from it
    s.locations[7] = { X = 500, Y = 0, Z = 0 }
    -- the enemies' senders keep posing them (s.posing = false: they stop), each where it was last put (s.pose)
    s.seq, s.at, s.posing = 0, {}, true
    function s.pose(sender, eid, at)
        s.seq = s.seq + 1
        s.at[sender * 256 + eid] = { sender = sender, eid = eid, at = at }
        s.stream:onPose(sender, eid, poseBlob(s.seq, at), s.now)
    end
    function s.tick(dt, cutscene)
        s.now = s.now + (dt or 16)
        if s.posing then
            for _, p in pairs(s.at) do s.pose(p.sender, p.eid, p.at) end
        end
        s.stream:tick(s.now, s.world, cutscene == true, true)
    end
    function s.enemy(sender, eid, at, class, mesh)
        s.stream:onLook(sender, eid, class or CLASS, NAME, lookBlob(mesh), s.now)
        s.pose(sender, eid, at or { X = 800, Y = 0, Z = 0 })
    end
    return s
end

local function puppetOf(s, key)
    for _, p in ipairs(s.puppets) do if p.id == key and not p.destroyed then return p end end
    return nil
end

test("stream: a look then a pose build one copy, keyed -(sender*256+eid), posed and placed", function()
    local s = streamSetup()
    s.enemy(7, 3)
    eq(#s.decoded, 1, "the track was handed to the decoder")
    eq(s.decoded[1].key, -(7 * 256 + 3), "a negative key: never a relay id")
    eq(s.decoded[1].track, 0)
    eq(s.decoded[1].text, "Kabc")
    s.tick()
    eq(#s.puppets, 1, "one copy")
    local p = s.puppets[1]
    eq(p.id, -(7 * 256 + 3))
    eq(p.builds, 1)
    eq(p.world, s.world)
    eq(p.doc.tracks[0].mesh, MESH, "built from the O blob's document")
    eq(p.fallback, nil, "no fallback body")
    eq(p.transform.location.X, 800, "placed where its pose says")
    truthy(#p.poses >= 1, "posed")
    falsy(p:hidden(), "shown")
    eq(s.stream:count(), 1)
end)

test("stream: at most one copy built per tick, and none in a tick RemotePlayers built one", function()
    local s = streamSetup()
    s.enemy(7, 1)
    s.enemy(7, 2)
    s.built = true
    s.tick()
    eq(#s.puppets, 0, "RemotePlayers built a player copy this tick")
    s.built = false
    s.tick()
    eq(#s.puppets, 1, "one")
    s.tick()
    eq(#s.puppets, 2, "the next tick, the next")
end)

test("stream: range rules: the sender within friendM of you, the enemy within enemyM of the sender", function()
    local s = streamSetup({ friendM = 20, enemyM = 20 })
    s.locations[7] = { X = 2500, Y = 0, Z = 0 } -- 25 m away
    s.enemy(7, 1, { X = 2600, Y = 0, Z = 0 })
    s.tick()
    eq(#s.puppets, 0, "the sender is too far: nothing built")
    s.locations[7] = { X = 1500, Y = 0, Z = 0 }
    s.tick()
    eq(#s.puppets, 1, "now 15 m: built")
    -- the enemy wanders 25 m from the sender
    s.pose(7, 1, { X = 4000, Y = 0, Z = 0 })
    s.tick()
    truthy(s.puppets[1]:hidden(), "enemy too far from its sender: hidden")
    s.pose(7, 1, { X = 1600, Y = 0, Z = 0 })
    s.tick()
    falsy(s.puppets[1]:hidden(), "back in range: shown")
    s.locations[7] = nil
    s.tick()
    truthy(s.puppets[1]:hidden(), "the sender's place unknown: hidden")
end)

test("stream: no pose for 2 s hides the copy until poses come again; nothing heard for 30 s drops it", function()
    local s = streamSetup()
    s.enemy(7, 1)
    s.tick()
    falsy(s.puppets[1]:hidden())
    s.posing = false
    s.tick(2100)
    truthy(s.puppets[1]:hidden(), "frozen: hidden")
    s.posing = true
    s.tick()
    falsy(s.puppets[1]:hidden(), "posed again: shown")
    s.posing = false
    s.tick(31000)
    truthy(s.puppets[1].destroyed, "silent: dropped")
    eq(s.forgotten[#s.forgotten], -(7 * 256 + 1))
end)

test("stream: no copy in your cutscene; switched off: every copy goes", function()
    local s = streamSetup()
    s.enemy(7, 1)
    s.tick(16, true)
    eq(#s.puppets, 0, "nothing built in a cutscene")
    s.tick()
    eq(#s.puppets, 1)
    s.tick(16, true)
    truthy(s.puppets[1]:hidden(), "hidden in a cutscene")
    s.tick()
    falsy(s.puppets[1]:hidden(), "shown after it")
    s.enabled = false
    s.tick()
    truthy(s.puppets[1].destroyed, "streaming off: destroyed")
    eq(s.forgotten[#s.forgotten], -(7 * 256 + 1), "and forgotten by the decoder")
    eq(s.stream:count(), 0)
    s.enemy(7, 2)
    s.tick()
    eq(#s.puppets, 1, "off: nothing new is kept")
end)

test("stream: at most 4 copies per sender and 8 in all", function()
    local s = streamSetup()
    for eid = 1, 6 do s.enemy(7, eid) end
    for sender = 8, 10 do
        s.locations[sender] = { X = 500, Y = 100, Z = 0 }
        for eid = 1, 4 do s.enemy(sender, eid) end
    end
    for _ = 1, 20 do s.tick() end
    local per = {}
    for _, p in ipairs(s.puppets) do
        local sender = (-p.id) // 256
        per[sender] = (per[sender] or 0) + 1
    end
    eq(per[7], 4, "sender 7: 4 of its 6")
    eq(#s.puppets, 8, "8 in all")
    eq(s.stream:count(), 8)
end)

test("stream: Z drops that copy; the sender leaving drops all of theirs", function()
    local s = streamSetup()
    s.locations[9] = { X = 300, Y = 0, Z = 0 }
    s.enemy(7, 1)
    s.enemy(7, 2)
    s.enemy(9, 1)
    for _ = 1, 3 do s.tick() end
    eq(#s.puppets, 3)
    s.stream:onGone(7, 1)
    truthy(puppetOf(s, -(7 * 256 + 1)) == nil, "Z: gone")
    eq(s.forgotten[#s.forgotten], -(7 * 256 + 1))
    s.stream:onSenderLeft(7)
    truthy(puppetOf(s, -(7 * 256 + 2)) == nil, "the sender's other enemy too")
    truthy(puppetOf(s, -(9 * 256 + 1)) ~= nil, "another sender's stays")
    eq(s.stream:count(), 1)
    s.stream:clear()
    eq(s.stream:count(), 0, "clear: all")
    s.stream:onGone(42, 42) -- unknown: nothing happens
end)

test("stream: overlap with one of your own enemies hides the copy (scan every 2 s, only while a copy exists)", function()
    local s = streamSetup()
    s.tick()
    s.tick(3000)
    eq(s.scans, 0, "no copy: no scan")
    s.enemy(7, 1, { X = 800, Y = 0, Z = 0 })
    s.tick()
    eq(#s.puppets, 1)
    local scansAfterBuild = s.scans
    truthy(scansAfterBuild <= 1, "at most one scan so far")
    -- your own enemy of the same class 2 m from the streamed one
    local mine = { K2_GetActorLocation = function() return { X = 800, Y = 200, Z = 90 } end }
    s.candidates = { { held = { object = mine }, class = CLASS, name = "CH_M_NA_34_Blueprint_C_1", address = 1 } }
    s.tick(2100)
    eq(s.scans, scansAfterBuild + 1, "scanned")
    eq(s.scanOpts and s.scanOpts.scan, true, "with the world scan")
    truthy(s.puppets[1]:hidden(), "the same enemy is in your world: the copy is hidden")
    s.tick(500)
    eq(s.scans, scansAfterBuild + 1, "not again within 2 s")
    -- it moved 10 m off: another enemy
    mine.K2_GetActorLocation = function() return { X = 1800, Y = 0, Z = 0 } end
    s.tick(2000)
    falsy(s.puppets[1]:hidden(), "nothing of yours close to it: shown")
    -- a different class at the same place does not hide it
    mine.K2_GetActorLocation = function() return { X = 800, Y = 0, Z = 0 } end
    s.candidates[1].class = "CH_Drone_BP_C"
    s.tick(2000)
    falsy(s.puppets[1]:hidden(), "another class: shown")
    -- a candidate no longer live is skipped
    s.candidates[1] = { held = {}, class = CLASS }
    s.tick(2000)
    falsy(s.puppets[1]:hidden(), "a freed candidate is never touched")
end)

test("stream: the copies move every frame; hidden ones are not posed", function()
    local s = streamSetup()
    s.enemy(7, 1)
    s.tick()
    local p = s.puppets[1]
    local before = p.ticks
    s.stream:frame(s.now + 5)
    eq(p.ticks, before + 1, "frame ticks a shown copy")
    p.hiddenState = true
    s.stream:frame(s.now + 10)
    eq(p.ticks, before + 1, "a hidden one is not")
end)

test("stream: a copy whose world is gone is built again", function()
    local s = streamSetup()
    s.enemy(7, 1)
    s.tick()
    s.puppets[1].isAlive = false
    s.tick()
    s.tick(3500)
    s.tick()
    local alive = 0
    for _, p in ipairs(s.puppets) do if p:alive() then alive = alive + 1 end end
    eq(alive, 1, "one live copy again")
end)

test("stream: the same look again is not decoded again; a new shape rebuilds, a new material updates", function()
    local s = streamSetup()
    s.enemy(7, 1)
    s.tick()
    local p = s.puppets[1]
    local doc = p.doc
    s.stream:onLook(7, 1, CLASS, NAME, lookBlob(), s.now) -- the 5 s resend
    s.tick()
    truthy(p.doc == doc, "the same text: nothing done")
    eq(p.builds, 1)
    local material = lookDoc()
    material.components[1].materials[0] = { path = "/Game/M/MI_Hurt.MI_Hurt", dynamic = false, scalars = {}, vectors = {},
        textures = {} }
    s.stream:onLook(7, 1, CLASS, NAME, Appearance.encode(material), s.now)
    s.tick(300)
    eq(p.updates, 1, "a new material: updated in place")
    s.stream:onLook(7, 1, CLASS, NAME, lookBlob("/Game/Art/Character/Monster/CH_M_NA_35/X.X"), s.now)
    for _ = 1, 4 do s.tick(1000) end
    local builds = 0
    for _, q in ipairs(s.puppets) do builds = builds + q.builds end
    eq(builds, 2, "another body: built again")
end)

test("stream: junk is ignored (a bad look, a pose before anything, a pose with no track 0)", function()
    local s = streamSetup()
    s.stream:onLook(7, 1, CLASS, NAME, "not a look", s.now)
    s.stream:onPose(7, 1, poseBlob(1), s.now)
    s.tick()
    eq(#s.puppets, 0, "no document: no copy")
    s.stream:onPose(7, 2, "junk", s.now)
    s.stream:onPose(7, 3, PoseMessage.encode({ seq = 1, location = { X = 0, Y = 0, Z = 0 },
        rotation = { X = 0, Y = 0, Z = 0, W = 1 }, scale = { X = 1, Y = 1, Z = 1 }, tracks = { [1] = "Kx" } }), s.now)
    eq(#s.decoded, 1, "only the good pose's track 0 reached the decoder")
    eq(s.decoded[1].key, -(7 * 256 + 1))
end)

test("stream: syncInterest sends B reliably, again only on a change or when forced", function()
    local s = streamSetup({ friendM = 20, enemyM = 35 })
    truthy(s.stream:syncInterest(true))
    eq(#s.sent, 1)
    eq(s.sent[1].text, "B|1|20|35")
    eq(s.sent[1].droppable, false, "reliable")
    s.stream:syncInterest(false)
    eq(#s.sent, 1, "unchanged: not sent")
    s.friendM = 40
    s.stream:syncInterest(false)
    eq(s.sent[2].text, "B|1|40|35", "a range changed")
    s.enabled = false
    s.stream:syncInterest(false)
    eq(s.sent[3].text, "B|0|40|35", "switched off")
    s.stream:syncInterest(true)
    eq(#s.sent, 4, "forced (a welcome): sent again")
end)

-- ---- 1.3.0 review: the receiver's checker issues ------------------------------------------------

-- Every build and look update so far, every copy: the heavy steps (each loads assets on the game thread).
local function heavySteps(s)
    local n = 0
    for _, p in ipairs(s.puppets) do n = n + p.builds + p.updates end
    return n
end

local function materialLook(path)
    local doc = lookDoc()
    doc.components[1].materials[0] = { path = path, dynamic = false, scalars = {}, vectors = {}, textures = {} }
    return Appearance.encode(doc)
end

test("stream (review, blocking): a look update is gated like a build (world, no cutscene, nothing built this tick)", function()
    local s = streamSetup()
    s.enemy(7, 1)
    s.tick()
    local p = s.puppets[1]
    eq(p.builds, 1)
    s.stream:onLook(7, 1, CLASS, NAME, materialLook("/Game/M/MI_Hurt.MI_Hurt"), s.now)
    s.built = true
    s.tick()
    eq(p.updates, 0, "RemotePlayers built a player copy this tick: no update")
    s.built = false
    s.tick(16, true)
    eq(p.updates, 0, "in a cutscene: no update")
    local world = s.world
    s.world = nil
    s.tick()
    eq(p.updates, 0, "no world: no update")
    s.world = world
    s.tick()
    eq(p.updates, 1, "kept dirty: updated on the first tick that allows it")
    -- one heavy step per tick: a new copy and another copy's update never land in one tick
    s.stream:onLook(7, 1, CLASS, NAME, materialLook("/Game/M/MI_Burnt.MI_Burnt"), s.now)
    s.enemy(7, 2)
    for _ = 1, 6 do
        local before = heavySteps(s)
        s.tick()
        truthy(heavySteps(s) - before <= 1, "at most one build or update per tick")
    end
    eq(p.updates, 2, "the update happened")
    eq(#s.puppets, 2, "and the build")
end)

test("stream (review): the overlap rule runs before the first build (an overlapping copy is never built)", function()
    local s = streamSetup()
    local mine = { K2_GetActorLocation = function() return { X = 800, Y = 100, Z = 0 } end }
    s.candidates = { { held = { object = mine }, class = CLASS, name = "CH_M_NA_34_Blueprint_C_1", address = 1 } }
    s.enemy(7, 1, { X = 800, Y = 0, Z = 0 })
    for _ = 1, 5 do s.tick() end
    eq(#s.puppets, 0, "one of yours is there: no copy is built")
    truthy(s.scans >= 1, "looked for yours before building")
    truthy(table.concat(s.stream:stats(), "\n"):find("one of yours is there", 1, true), "said why")
    -- yours walks off: built at the next scan (every 2 s)
    mine.K2_GetActorLocation = function() return { X = 3000, Y = 0, Z = 0 } end
    s.tick(2100)
    eq(#s.puppets, 1, "nothing of yours near it: built")
    -- a new enemy arriving 100 ms after a scan is checked at once, not 2 s later
    local scans = s.scans
    s.tick(100)
    s.candidates[2] = { held = { object = { K2_GetActorLocation = function() return { X = 1300, Y = 100, Z = 0 } end } },
        class = CLASS, name = "CH_M_NA_34_Blueprint_C_2", address = 2 }
    s.enemy(7, 2, { X = 1300, Y = 0, Z = 0 })
    for _ = 1, 3 do s.tick() end
    eq(s.scans, scans + 1, "a new copy forces one scan")
    eq(#s.puppets, 1, "it overlaps one of yours: never built")
end)

test("stream (review 2): an enemy whose look is decoded after a scan is still checked before it is built", function()
    local s = streamSetup()
    local mine = { K2_GetActorLocation = function() return { X = 1300, Y = 100, Z = 0 } end }
    local OTHER = "CH_M_Other_Blueprint_C"
    s.candidates = { { held = { object = mine }, class = OTHER, name = OTHER .. "_1", address = 1 } }
    -- two looks in one tick: one is decoded per tick, so the second (another class) has a pose but no look at the
    -- first scan, which therefore does not look for that class
    s.enemy(7, 1, { X = 800, Y = 5000, Z = 0 }, CLASS, "/Game/A/M1.M1")
    s.enemy(7, 2, { X = 1300, Y = 0, Z = 0 }, OTHER, "/Game/A/M2.M2")
    for _ = 1, 8 do s.tick() end
    eq(puppetOf(s, -(7 * 256 + 2)), nil, "the second overlaps one of yours: never built")
end)

test("stream (review): without a finder, copies are built without an overlap check", function()
    local s = streamSetup({ noFinder = true })
    s.enemy(7, 1)
    s.tick()
    eq(#s.puppets, 1)
end)

test("stream (review): only O makes an entry; an N for an unknown enemy is ignored, never decoded", function()
    local s = streamSetup()
    s.stream:onPose(7, 1, poseBlob(1), s.now)
    eq(#s.decoded, 0, "no O yet: not handed to the decoder")
    eq(s.stream._total, 0, "no entry")
    -- an N that overtook its Z (reliable and droppable travel apart): no ghost
    s.enemy(7, 2)
    eq(#s.decoded, 1)
    s.stream:onGone(7, 2)
    s.stream:onPose(7, 2, poseBlob(9), s.now)
    eq(#s.decoded, 1, "a late N after Z: ignored")
    eq(s.stream._total, 0, "nothing kept")
    -- late Ns never take the sender's slots
    for eid = 10, 15 do s.stream:onPose(7, eid, poseBlob(1), s.now) end
    s.enemy(7, 20)
    s.tick()
    eq(#s.puppets, 1, "a new enemy is still taken")
end)

test("stream (review): clear() forgets the last B, so the next link gets one even unforced", function()
    local s = streamSetup({ friendM = 20, enemyM = 35 })
    truthy(s.stream:syncInterest(true))
    eq(#s.sent, 1)
    s.stream:clear() -- the connection dropped
    truthy(s.stream:syncInterest(false), "nothing known sent on the new link: sent")
    eq(#s.sent, 2)
    s.stream:syncInterest(false)
    eq(#s.sent, 2, "then only on a change again")
    -- streaming switched off in the tick drops the copies but keeps what was sent (no second B for nothing)
    s.enemy(7, 1)
    s.tick()
    eq(s.stream:count(), 1)
    s.enabled = false
    s.stream:syncInterest(false)
    eq(#s.sent, 3, "off: B|0")
    s.tick()
    eq(s.stream:count(), 0, "copies gone")
    s.stream:syncInterest(false)
    eq(#s.sent, 3, "not sent again")
end)

test("stream (review): hysteresis at the range edges (hidden past range + 2 m at once, just past it after 1 s)", function()
    local s = streamSetup({ friendM = 20, enemyM = 20 })
    s.locations[7] = { X = 1900, Y = 0, Z = 0 } -- 19 m from you; its enemy at 8 m from you, 11 m from it
    s.enemy(7, 1)
    s.tick()
    local p = s.puppets[1]
    falsy(p:hidden())
    -- the friend flaps across 20 m: never hidden
    for i = 1, 10 do
        s.locations[7] = { X = (i % 2 == 0) and 1990 or 2010, Y = 0, Z = 0 }
        s.tick()
        falsy(p:hidden(), "flapping at the edge: shown " .. i)
    end
    -- just past the edge: kept for 1 s, then hidden
    s.locations[7] = { X = 2050, Y = 0, Z = 0 }
    s.tick()
    falsy(p:hidden(), "20.5 m: kept a moment")
    s.tick(500)
    falsy(p:hidden(), "still within 1 s")
    s.tick(600)
    truthy(p:hidden(), "out for over 1 s: hidden")
    s.locations[7] = { X = 1900, Y = 0, Z = 0 }
    s.tick()
    falsy(p:hidden(), "back inside: shown at once")
    s.locations[7] = { X = 2300, Y = 0, Z = 0 }
    s.tick()
    truthy(p:hidden(), "23 m, past range + 2 m: hidden at once")
    -- a hidden copy just past the edge stays hidden (shown only inside)
    s.locations[7] = { X = 2050, Y = 0, Z = 0 }
    s.tick()
    truthy(p:hidden(), "hidden, 20.5 m: stays hidden")
    -- the enemy range too
    s.locations[7] = { X = 500, Y = 0, Z = 0 }
    s.pose(7, 1, { X = 2400, Y = 0, Z = 0 }) -- 19 m from its sender
    s.tick()
    falsy(p:hidden())
    s.pose(7, 1, { X = 2550, Y = 0, Z = 0 }) -- 20.5 m
    s.tick()
    falsy(p:hidden(), "enemy 20.5 m from its friend: kept a moment")
    s.tick(1100)
    truthy(p:hidden(), "then hidden")
    s.pose(7, 1, { X = 2400, Y = 0, Z = 0 })
    s.tick()
    falsy(p:hidden())
    s.pose(7, 1, { X = 2800, Y = 0, Z = 0 }) -- 23 m
    s.tick()
    truthy(p:hidden(), "23 m: at once")
end)

test("stream: stats lines for coop_dump", function()
    local s = streamSetup()
    s.enemy(7, 1)
    s.tick()
    local lines = s.stream:stats()
    truthy(type(lines) == "table" and #lines >= 1, "lines")
    local text = table.concat(lines, "\n")
    truthy(text:find("enemy copies", 1, true), text)
    truthy(text:find("1 shown", 1, true), text)
    falsy(text:find(NAME, 1, true), "no object names in the dump")
end)

-- ---- opacity on real puppets (fake engine) ------------------------------------------------------

local function realSetup(opts)
    opts = opts or {}
    local beat = function() end
    local log = { info = function() end, warn = function() end, warnOnce = function() end }
    local objects = UObjects.new({ FName = Fake.FName, EFindName = Fake.EFindName, StaticFindObject = Fake.StaticFindObject,
        LoadAsset = Fake.LoadAsset, beat = beat, objectPrint = Fake.printOf })
    local factory = ComponentFactory.new(objects, log, beat)
    local native = { setRemap = function() return true end, applyDelayed = function() return true, { X = 0, Y = 0, Z = 0 } end,
        decode = function() return true end, forget = function() end }
    local puppetDeps = { objects = objects, native = native, factory = factory, log = log,
        locator = { locate = function() end, offset = function() return 0x2A0 end },
        config = { ReplayedParts = { "/Weapon/" }, TeleportDistance = 800 }, beat = beat }
    Fake.material("/Game/EnemyStream/MI_Skin.MI_Skin")
    Fake.skeletalMesh(MESH, BONES, { Fake.assets["/Game/EnemyStream/MI_Skin.MI_Skin"],
        Fake.assets["/Game/EnemyStream/MI_Skin.MI_Skin"] })
    local made = {}
    local s = streamSetup({ opacity = opts.opacity, config = opts.config, world = Fake.world("EnemyStream"), objects = objects,
        puppetFactory = function(key, name)
            local p = Puppet.new(key, name, puppetDeps)
            made[#made + 1] = p
            return p
        end })
    s.made = made
    return s
end

-- The parts (not the hidden driver) of a real puppet.
local function partsOf(p)
    local out = {}
    for i in ipairs(p:document().components) do
        local part = p._parts[i]
        if part then out[#out + 1] = part end
    end
    return out
end

-- The fade parameter's value on a slot's material (a fake MID keeps what was set in _scalars), or nil.
local function fade(m) return type(m) == "table" and rawget(m, "_scalars") and m._scalars.Fade or nil end

test("opacity 100: the copy is drawn as built (main pass, its shadow)", function()
    local s = realSetup({ opacity = 100 })
    s.enemy(7, 1)
    s.tick()
    eq(#s.made, 1)
    local parts = partsOf(s.made[1])
    eq(#parts, 1)
    truthy(parts[1].mainPass ~= false, "drawn")
    eq(parts[1].CastShadow, true, "its shadow")
end)

test("opacity 0: not drawn and no shadow, but kept updated; turned up it shows at once", function()
    local s = realSetup({ opacity = 0 })
    s.enemy(7, 1)
    s.tick()
    local p = s.made[1]
    local part = partsOf(p)[1]
    eq(part.mainPass, false, "not drawn")
    eq(part.CastShadow, false, "no shadow")
    eq(part.bRenderInDepthPass, false, "not in the depth pass")
    falsy(p:hidden(), "the actor is not hidden: its bones keep moving")
    s.opacity = 100
    s.tick()
    eq(part.mainPass, true, "drawn again")
    eq(part.CastShadow, true, "its shadow again")
    eq(part.bRenderInDepthPass, true)
end)

test("opacity 1-99 without a known fade parameter: drawn fully", function()
    local s = realSetup({ opacity = 40 })
    s.enemy(7, 1)
    s.tick()
    local part = partsOf(s.made[1])[1]
    truthy(part.mainPass ~= false, "drawn")
    eq(part.CastShadow, true, "its shadow")
    for _, m in ipairs(part.materials) do falsy(fade(m), "no parameter set") end
end)

test("opacity 1-99 with Config.EnemyFadeParameter: each slot's MID gets it, the shadow follows (off below 50)", function()
    local s = realSetup({ opacity = 40, config = { EnemyOpacity = 100, EnemyFadeParameter = "Fade" } })
    s.enemy(7, 1)
    s.tick()
    local part = partsOf(s.made[1])[1]
    eq(#part.materials, 2, "two slots")
    for slot, m in ipairs(part.materials) do near(fade(m), 0.4, 1e-6, "slot " .. (slot - 1)) end
    eq(part.CastShadow, false, "40: no shadow")
    s.opacity = 70
    s.tick()
    for _, m in ipairs(part.materials) do near(fade(m), 0.7, 1e-6, "70") end
    eq(part.CastShadow, true, "70: its shadow")
    s.opacity = 100
    s.tick()
    for _, m in ipairs(part.materials) do near(fade(m), 1, 1e-6, "100 puts the parameter back to 1") end
end)

test("opacity: one copy's opacity applied per tick (a change spreads over ticks)", function()
    local s = realSetup({ opacity = 100 })
    s.locations[8] = { X = 500, Y = 100, Z = 0 }
    s.enemy(7, 1)
    s.enemy(8, 1)
    s.tick()
    s.tick()
    eq(#s.made, 2)
    s.opacity = 0
    s.tick()
    local hiddenParts = 0
    for _, p in ipairs(s.made) do if partsOf(p)[1].mainPass == false then hiddenParts = hiddenParts + 1 end end
    eq(hiddenParts, 1, "one this tick")
    s.tick()
    hiddenParts = 0
    for _, p in ipairs(s.made) do if partsOf(p)[1].mainPass == false then hiddenParts = hiddenParts + 1 end end
    eq(hiddenParts, 2, "the other the next")
end)
