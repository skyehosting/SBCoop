-- 1.3.0: tests for the enemy_watch group (each fails before its feature and passes with it).
-- The sender side of enemy streaming (build spec section 3): EnemyFinder (which characters are near you, never a
-- FindAllOf), EnemyWatch (which of them fight you, their eids, O / N / Z) and EnemyCapture (their poses from the drawn
-- pose, encoder slots 4..7). Everything engine-side is a fake built here: characters that raise when touched after
-- they were freed, a GameplayStatics whose GetAllActorsOfClass fills params.OutActors, a PoseLink and a
-- FinishedPoseLocator that record their calls.
local Log = require("Log")
local UObjects = require("UObjects")

-- ---- the fake engine ----------------------------------------------------------------------------------------------

local E -- the current fake engine (fresh per test)

local function newEngine()
    E = { prints = {}, raw = {}, nextAddress = 0x10000, touchedFreed = 0, touchedWhat = nil, hr = 0, calls = {} }
    return E
end

-- (1.3.0 review) E.callCost: high-res ms each engine call costs, to see what the scan's timing includes
local function count(what)
    E.calls[what] = (E.calls[what] or 0) + 1
    E.hr = E.hr + (E.callCost or 0)
end

-- A proxy object: every member read is counted, and any read but GetAddress of a freed object is recorded as a touch
-- (and raises, as touching freed memory would crash the game).
local function object(fields)
    E.nextAddress = E.nextAddress + 0x100
    local o = { _address = E.nextAddress, _freed = false }
    for k, v in pairs(fields) do o[k] = v end
    E.prints[o._address] = "print" .. o._address
    local proxy = setmetatable({}, { __index = function(_, k)
        if k == "GetAddress" then return function() return o._address end end
        if o._freed then
            E.touchedFreed = E.touchedFreed + 1
            E.touchedWhat = k
            error("touched a freed object (" .. tostring(k) .. ")")
        end
        if k == "IsValid" then return function() return true end end
        local v = o[k]
        if type(v) == "function" then count(k) end
        return v
    end })
    E.raw[proxy] = o
    return proxy
end

-- Frees `proxy` (and its mesh): the engine no longer lists it either.
local function free(proxy)
    local o = E.raw[proxy]
    o._freed = true
    E.prints[o._address] = nil
    if o.Mesh then free(o.Mesh) end
    for i = #(E.actors or {}), 1, -1 do
        if E.actors[i] == proxy then table.remove(E.actors, i) end
    end
end

local function fname(text)
    return { ToString = function() return text end }
end

local classes = {}
local function classOf(short)
    classes[short] = classes[short] or object({ GetFName = function() return fname(short) end })
    return classes[short]
end

local CHARACTER_CLASS -- /Script/Engine.Character

-- A skeletal mesh component: its mesh asset, bone count and world transform.
local function meshComponent(owner, path, numBones)
    local asset = object({ GetFullName = function() return "SkeletalMesh " .. path end })
    local mesh
    mesh = object({
        SkeletalMesh = asset,
        GetNumBones = function() return numBones or 150 end,
        K2_GetComponentToWorld = function()
            local l = E.raw[owner].location
            return { Translation = { X = l.X, Y = l.Y, Z = l.Z }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 },
                Scale3D = { X = 1, Y = 1, Z = 1 } }
        end,
    })
    return mesh
end

-- A character at `m` metres along X: IsBattle, GetLookAtTargetCharacter, GetLockOnTargetCharacter,
-- K2_GetActorLocation, its class and name, its Mesh.
local function character(m, opts)
    opts = opts or {}
    local class = opts.class or "CH_M_NA_34_Blueprint_C"
    local c
    c = object({
        battle = opts.battle == true, look = opts.look, lock = opts.lock,
        location = { X = m * 100, Y = opts.y or 0, Z = 0 },
        IsBattle = function() return E.raw[c].battle end,
        GetLookAtTargetCharacter = function() return E.raw[c].look end,
        GetLockOnTargetCharacter = function() return E.raw[c].lock end,
        K2_GetActorLocation = function()
            local l = E.raw[c].location
            return { X = l.X, Y = l.Y, Z = l.Z }
        end,
        GetClass = function() return classOf(class) end,
        GetFName = function() return fname(opts.name or (class .. "_" .. E.nextAddress)) end,
    })
    E.raw[c].Mesh = meshComponent(c, opts.mesh or ("/Game/Enemy/" .. class .. "/M.M"), opts.bones)
    return c
end

local function set(proxy, k, v) E.raw[proxy][k] = v end

-- GameplayStatics: GetAllActorsOfClass(world, class, params) fills params.OutActors with `E.actors` (in the shape the
-- test picks) and costs `E.scanCost` high-res ms.
local function statics()
    return {
        GetAllActorsOfClass = function(_, world, class, params)
            count("GetAllActorsOfClass")
            assert(world == E.world, "the world is passed")
            assert(class == CHARACTER_CLASS, "the Character class is passed")
            assert(type(params) == "table", "an out table is passed")
            E.hr = E.hr + (E.scanCost or 0.5)
            if E.shape == "none" then return end
            if E.shape == "flat" then
                for i, a in ipairs(E.actors) do params[i] = a end
                return
            end
            local list = {}
            for i, a in ipairs(E.actors) do list[i] = { get = function() return a end } end -- element wrappers
            params.OutActors = list
        end,
    }
end

local function quietLog()
    local lines = {}
    return Log.new("[t] ", function(t) lines[#lines + 1] = t end, false), lines
end

local function countLines(lines, pattern)
    local n = 0
    for _, l in ipairs(lines) do
        if l:find(pattern) then n = n + 1 end
    end
    return n
end

local CONFIG = { EnemyMax = 3, EnemySendHz = 25, EnemyKeyframeSeconds = 1.0, EnemyLookResendSeconds = 5,
    EnemyLingerSeconds = 3, EnemyScanEveryMs = 1000, EnemyScanBudgetMs = 3, EnemyRangeMeters = 20,
    RotationDeadband = 2, TranslationDeadband = 2 }

-- The whole sender on the fakes: { me, finder, watch, capture, sent, log lines, pose, finished, reader, step }.
local function rig(opts)
    opts = opts or {}
    newEngine()
    classes = {}
    CHARACTER_CLASS = object({ GetFName = function() return fname("Character") end })
    E.world = object({})
    E.actors = {}
    local EnemyFinder = require("EnemyFinder")
    local EnemyWatch = require("EnemyWatch")
    local EnemyCapture = require("EnemyCapture")
    local objects = UObjects.new({
        objectPrint = function(address) return E.prints[address] end,
        StaticFindObject = function(path)
            if path == "/Script/Engine.Character" then return CHARACTER_CLASS end
            return nil
        end,
    })
    local me = character(0, { class = "CH_P_EVE_C", battle = opts.battle ~= false })
    local avatar = { world = function() return E.world end }
    function avatar.character()
        if E.gone then return nil end -- a loading screen
        return me
    end
    local log, lines = quietLog()
    local st = statics()
    local finder = EnemyFinder.new({ avatar = avatar, objects = objects, statics = function() return st end,
        world = function() return E.world end, clock = function() return E.now end, now = function() return E.hr end,
        log = log, config = CONFIG })
    -- PoseLink: encodeFinished records (slot, keyframe) per frame; resetEncoder records the slot
    local pose = { encoded = {}, resets = {} }
    function pose:encodeFinished(slot, address, cs, index, numBones, keyframe)
        assert(cs == 0x5A8 and index == 0x674, "the drawn pose's offsets")
        self.encoded[#self.encoded + 1] = { slot = slot, keyframe = keyframe, frame = E.frame, address = address }
        if E.encodeFails then return false end
        return (keyframe and "K" or "D") .. slot
    end
    function pose:resetEncoder(slot) self.resets[#self.resets + 1] = slot end
    -- FinishedPoseLocator: confirmed offsets, prepare records (slot, mesh path) per tick
    local finished = { prepared = {}, refuse = {} }
    function finished:offsets() return E.noDrawnPose and nil or { cs = 0x5A8, index = 0x674 } end
    function finished:prepare(t, source, mesh, numBones)
        local path = UObjects.assetPath(mesh)
        self.prepared[#self.prepared + 1] = { slot = t, path = path, tick = E.tick, numBones = numBones,
            source = source:GetAddress() }
        if self.refuse[path] then return nil, "bone spine_01 cannot be turned into its parent's space" end
        return { -1, 0, 1 }
    end
    local capture = EnemyCapture.new({ pose = pose, finished = finished, objects = objects, log = log, config = CONFIG })
    -- a second AppearanceReader (maxTracks 1): read and signature record their calls
    local reader = { reads = 0, signatures = 0, look = {} }
    function reader:signature(enemy)
        self.signatures = self.signatures + 1
        return self.look[enemy:GetAddress()] or "look-1", { pass = true }
    end
    function reader:read(enemy, mesh)
        self.reads = self.reads + 1
        assert(mesh == E.raw[enemy].Mesh, "the enemy's own Mesh is read")
        local path = UObjects.assetPath(mesh.SkeletalMesh)
        local doc = { tracks = { [0] = { mesh = path, bones = { "root", "pelvis" } } }, components = { {
            kind = "SK", parent = -1, socket = "", mesh = path .. (self.look[enemy:GetAddress()] or ""), visible = true,
            location = { X = 0, Y = 0, Z = 0 }, rotation = { Pitch = 0, Yaw = 0, Roll = 0 },
            scale = { X = 1, Y = 1, Z = 1 }, follow = 0, physics = "", materials = {} } } }
        return doc, { [0] = mesh }, {}
    end
    local animation = { holds = 0 }
    function animation:hold() self.holds = self.holds + 1 return true end
    local sent = {}
    local watch = EnemyWatch.new({ finder = finder, avatar = avatar, capture = capture, reader = reader,
        send = function(text, droppable) -- RelayConnection:send's convention
            if E.dropSends and droppable then return false end -- the native queue full: dropped
            sent[#sent + 1] = { text = text, reliable = droppable == false, frame = E.frame }
            return true
        end,
        config = CONFIG, clock = function() return E.now end, log = log, animation = animation })
    E.now, E.tick, E.frame = 1000, 0, 0
    local r = { me = me, finder = finder, watch = watch, capture = capture, sent = sent, lines = lines, pose = pose,
        finished = finished, reader = reader, objects = objects, animation = animation, avatar = avatar }
    -- one game tick and one frame, `dt` ms after the last
    function r.step(dt, cutscene)
        E.now = E.now + (dt or 10)
        E.tick, E.frame = E.tick + 1, E.frame + 1
        watch:tick(E.now, cutscene)
        watch:frame(E.now)
    end
    function r.run(ms, dt)
        dt = dt or 10
        for _ = 1, math.floor(ms / dt) do r.step(dt) end
    end
    -- an enemy fighting you at `m` metres (in battle, looking at you), listed by the scan
    function r.enemy(m, o)
        o = o or {}
        local e = character(m, { battle = o.battle ~= false, look = o.look == nil and me or o.look or nil,
            class = o.class, name = o.name, mesh = o.mesh, y = o.y })
        E.actors[#E.actors + 1] = e
        return e
    end
    return r
end

-- The messages of one kind ("N", "O", "Z") sent so far, from `from` on.
local function messages(sent, kind, from)
    local out = {}
    for i = from or 1, #sent do
        if sent[i].text:sub(1, 2) == kind .. "|" then out[#out + 1] = sent[i] end
    end
    return out
end

local function eidOf(m) return tonumber(m.text:match("^%a|(%d+)|?")) end

-- eid -> the object name its O carried
local function names(sent)
    local out = {}
    for _, m in ipairs(messages(sent, "O")) do
        local eid, _, name = m.text:match("^O|(%d+)|([%w_]+)|([%w_]+)|")
        out[tonumber(eid)] = name
    end
    return out
end

local function addressByName(r, name)
    for _, a in ipairs(E.actors) do
        if E.raw[a].GetFName().ToString() == name then return a:GetAddress() end
    end
end

TEST_AFTER_EACH = function()
    if E then
        assert(E.touchedFreed == 0, "a freed object was touched (" .. tostring(E.touchedWhat) .. ")")
    end
end

-- ---- EnemyFinder --------------------------------------------------------------------------------------------------

test("finder: no scan unless asked, at most every EnemyScanEveryMs", function()
    local r = rig()
    local a = r.enemy(5)
    set(r.me, "look", a)
    local list = r.finder:candidates(1000, { scan = false })
    eq(E.calls.GetAllActorsOfClass, nil, "no scan when not asked")
    eq(#list, 1, "your look target is a candidate without a scan")
    eq(list[1].address, a:GetAddress())
    truthy(list[1].held and list[1].held.address == a:GetAddress(), "held with UObjects:hold")
    eq(list[1].class, "CH_M_NA_34_Blueprint_C")
    truthy(list[1].name:match("^CH_M_NA_34_Blueprint_C_%d+$"), "its object name")
    r.enemy(8)
    eq(#r.finder:candidates(1100, { scan = true }), 2, "the scan adds the others")
    eq(E.calls.GetAllActorsOfClass, 1)
    r.finder:candidates(1600, { scan = true })
    eq(E.calls.GetAllActorsOfClass, 1, "not again before EnemyScanEveryMs")
    r.finder:candidates(2100, { scan = true })
    eq(E.calls.GetAllActorsOfClass, 2, "again after EnemyScanEveryMs")
    eq(E.calls.FindAllOf, nil)
    eq(r.finder:stats().scan, "on")
end)

test("finder: never your own character, lock-on target included", function()
    local r = rig()
    local a, b = r.enemy(5), r.enemy(9)
    set(r.me, "lock", b)
    set(r.me, "look", r.me) -- looking at yourself never makes you a candidate
    E.actors[#E.actors + 1] = r.me
    local list = r.finder:candidates(1000, { scan = true })
    eq(#list, 2)
    for _, c in ipairs(list) do truthy(c.address ~= r.me:GetAddress(), "never your own character") end
    eq(list[1].address, a:GetAddress(), "nearest first")
end)

test("finder: scan turned off for the session when too slow, said once", function()
    local r = rig()
    r.enemy(5)
    E.scanCost = 4.5 -- over EnemyScanBudgetMs 3
    eq(#r.finder:candidates(1000, { scan = true }), 1, "what the slow scan found is still used")
    local s = r.finder:stats()
    eq(s.scan, "off")
    truthy(s.why:find("4.5", 1, true), "why says how long it took: " .. tostring(s.why))
    near(s.lastMs, 4.5, 1e-9)
    r.finder:candidates(5000, { scan = true })
    r.finder:candidates(9000, { scan = true })
    eq(E.calls.GetAllActorsOfClass, 1, "never again this session")
    eq(countLines(r.lines, "enemy scan"), 1, "said once in UE4SS.log")
    truthy(r.finder:describe():find("^enemy scan: off %("), r.finder:describe())
end)

test("finder: scan turned off when the out table has an unknown shape", function()
    local r = rig()
    r.enemy(5)
    E.shape = "flat" -- elements straight in params, no OutActors
    eq(#r.finder:candidates(1000, { scan = true }), 0)
    eq(r.finder:stats().scan, "off")
    truthy(r.finder:stats().why:find("OutActors", 1, true), r.finder:stats().why)
    r.finder:candidates(3000, { scan = true })
    eq(E.calls.GetAllActorsOfClass, 1)
    local r2 = rig()
    r2.enemy(5)
    E.shape = "none"
    r2.finder:candidates(1000, { scan = true })
    eq(r2.finder:stats().scan, "off")
end)

test("finder: at most 24 kept, nearest first; a freed one is never touched", function()
    local r = rig()
    for i = 30, 1, -1 do r.enemy(i) end
    local list = r.finder:candidates(1000, { scan = true })
    eq(#list, 24)
    for i = 2, #list do truthy(list[i].distance >= list[i - 1].distance, "nearest first") end
    near(list[1].distance, 1, 1e-6, "metres")
    eq(r.finder:stats().count, 30, "the scan saw 30")
    local gone = E.actors[30] -- the 1 m one
    free(gone)
    list = r.finder:candidates(1100, { scan = false })
    eq(#list, 23, "the freed one is dropped")
    for _, c in ipairs(list) do truthy(c.address ~= gone:GetAddress()) end
    eq(r.finder:live(list[1].held) ~= nil, true, "live() gives a live one")
end)

test("finder: only the engine call is timed, not the Lua work after it (1.3.0 review)", function()
    local r = rig()
    for i = 1, 30 do r.enemy(i) end
    E.callCost = 0.2 -- every engine call the Lua makes costs 0.2 ms: 30 characters' reads pass the 3 ms budget
    E.scanCost = 0.5
    r.finder:candidates(1000, { scan = true })
    local s = r.finder:stats()
    eq(s.scan, "on", "the engine call took under the budget: " .. tostring(s.why))
    truthy(s.lastMs < 1, "the engine call's time only: " .. tostring(s.lastMs))
    eq(s.count, 30)
end)

test("finder: a scan holds and names only the nearest MAX_KEPT, never the others again (1.3.0 review)", function()
    local r = rig()
    for i = 40, 1, -1 do r.enemy(i) end
    local list = r.finder:candidates(1000, { scan = true })
    eq(#list, 24)
    near(list[24].distance, 24, 1e-6, "the 24 nearest")
    eq(E.calls.GetClass, 24, "only the 24 nearest named (class read)")
    eq(r.finder:stats().count, 40, "the scan saw 40")
    r.finder:candidates(2000, { scan = true })
    eq(E.calls.GetClass, 24, "nobody named again: the kept ones refreshed, the farther ones not held")
    -- a kept one moves away past the others: its distance is refreshed and it is let go
    local nearest = E.actors[40] -- the 1 m one
    set(nearest, "location", { X = 5000, Y = 0, Z = 0 })
    list = r.finder:candidates(3000, { scan = true })
    eq(#list, 24)
    for _, c in ipairs(list) do truthy(c.address ~= nearest:GetAddress(), "the one that moved away is let go") end
    eq(E.calls.GetClass, 25, "only the newcomer at 25 m is named")
end)

-- ---- EnemyWatch ---------------------------------------------------------------------------------------------------

test("watch: demand off costs nothing", function()
    local r = rig()
    r.enemy(5)
    r.run(2000)
    eq(#r.sent, 0)
    local any = 0
    for _, n in pairs(E.calls) do any = any + n end
    eq(any, 0, "no engine call at all while nobody asks")
    eq(r.reader.reads + r.reader.signatures, 0)
    eq(#r.finished.prepared + #r.pose.encoded, 0)
    eq(r.animation.holds, 0)
end)

test("watch: the active rule (in battle, looks at you, within range)", function()
    local r = rig()
    local stranger = character(30, { class = "CH_P_EVE_C" })
    r.enemy(5, { name = "Fighting" })
    r.enemy(6, { name = "LooksElsewhere", look = stranger })
    r.enemy(7, { name = "Calm", battle = false })
    r.enemy(25, { name = "TooFar" })
    r.watch:setDemand(true, 20)
    r.run(500)
    local seen = {}
    for _, name in pairs(names(r.sent)) do seen[name] = true end
    truthy(seen.Fighting, "in battle, looking at you, 5 m")
    falsy(seen.LooksElsewhere, "looking at someone else")
    falsy(seen.Calm, "not in battle")
    falsy(seen.TooFar, "25 m with enemyM 20")
    eq(r.watch:stats().active, 1)
    -- the receiver's enemyM: 30 m takes the far one in
    r.watch:setDemand(true, 30)
    r.run(500)
    seen = {}
    for _, name in pairs(names(r.sent)) do seen[name] = true end
    truthy(seen.TooFar, "within 30 m")
end)

test("watch: an enemy lingers EnemyLingerSeconds after it last qualified, then Z", function()
    local r = rig()
    local a = r.enemy(5)
    r.watch:setDemand(true, 20)
    r.run(300)
    eq(#messages(r.sent, "O"), 1)
    local eid = eidOf(messages(r.sent, "O")[1])
    set(a, "battle", false)
    r.run(2700)
    eq(#messages(r.sent, "Z"), 0, "still lingering under 3 s")
    truthy(#messages(r.sent, "N") > 0)
    r.run(600)
    local z = messages(r.sent, "Z")
    eq(#z, 1, "Z once it lingered 3 s")
    eq(z[1].text, "Z|" .. eid)
    eq(z[1].reliable, true, "Z is reliable")
    local before = #messages(r.sent, "N")
    r.run(500)
    eq(#messages(r.sent, "N"), before, "no N after Z")
    eq(r.watch:stats().active, 0)
end)

test("watch: at most EnemyMax active, nearest first", function()
    local r = rig()
    r.enemy(12, { name = "E12" })
    r.enemy(4, { name = "E4" })
    r.enemy(9, { name = "E9" })
    r.enemy(2, { name = "E2" })
    r.enemy(15, { name = "E15" })
    r.watch:setDemand(true, 20)
    r.run(1000)
    local seen, n = {}, 0
    for _, name in pairs(names(r.sent)) do
        seen[name] = true
        n = n + 1
    end
    eq(n, 3, "EnemyMax 3")
    truthy(seen.E2 and seen.E4 and seen.E9, "the three nearest")
    eq(r.watch:stats().active, 3)
    -- the nearest one is killed and despawns: the next nearest takes its place
    free(E.actors[4])
    r.run(600)
    seen = {}
    for _, name in pairs(names(r.sent)) do seen[name] = true end
    truthy(seen.E12, "the next nearest comes in")
    eq(#messages(r.sent, "Z"), 1, "the freed one went with Z")
    -- a new enemy nearer than all three: the farthest active one (E12) goes with Z
    local byName = names(r.sent)
    r.enemy(1, { name = "E1" })
    r.run(1100)
    local z = messages(r.sent, "Z")
    eq(#z, 2)
    eq(byName[eidOf(z[2])], "E12", "the farthest goes")
    seen = {}
    for _, name in pairs(names(r.sent)) do seen[name] = true end
    truthy(seen.E1, "the nearer one comes in")
    eq(r.watch:stats().active, 3)
end)

-- (1.3.0 review) round robin: a just-freed eid is not handed out again at once, so an old enemy's N still in flight
-- (unreliable, it can arrive after the next reliable O) is never decoded as the new one's
test("watch: eids go round robin; a freed eid comes back only after the others", function()
    local r = rig()
    local a = r.enemy(3, { name = "A" })
    r.enemy(5, { name = "B" })
    r.watch:setDemand(true, 20)
    r.run(500)
    local byName = {}
    for eid, name in pairs(names(r.sent)) do byName[name] = eid end
    eq(byName.A, 1)
    eq(byName.B, 2)
    free(a)
    r.run(300)
    eq(messages(r.sent, "Z")[1].text, "Z|1")
    local c = r.enemy(4, { name = "C" })
    r.run(1100)
    byName = {}
    for eid, name in pairs(names(r.sent)) do byName[name] = eid end
    eq(byName.C, 3, "the next eid, not the freed 1")
    -- at the end of the range it wraps to the lowest free one (reused after Z)
    r.watch._nextEid = require("EnemyWatch").MAX_EID
    r.enemy(6, { name = "D" })
    r.run(1100)
    byName = {}
    for eid, name in pairs(names(r.sent)) do byName[name] = eid end
    eq(byName.D, 255)
    free(c)
    r.run(300)
    r.enemy(7, { name = "E" })
    r.run(1100)
    byName = {}
    for eid, name in pairs(names(r.sent)) do byName[name] = eid end
    eq(byName.E, 1, "wrapped past 255 to the free 1 (2 is B's)")
end)

test("watch: O on activation, not for a change of range, every EnemyLookResendSeconds and on a look change", function()
    local r = rig()
    local a = r.enemy(5)
    r.watch:setDemand(true, 20)
    r.run(300)
    local o = messages(r.sent, "O")
    eq(#o, 1, "O on activation")
    eq(o[1].reliable, true, "O is reliable")
    local eid, class, name, blob = o[1].text:match("^O|(%d+)|([%w_]+)|([%w_]+)|(.+)$")
    eq(tonumber(eid), 1)
    eq(class, "CH_M_NA_34_Blueprint_C")
    truthy(name:match("^CH_M_NA_34_Blueprint_C_%d+$"), name)
    truthy(blob:find("^v1\n"), "an Appearance blob")
    eq(r.reader.reads, 1)
    -- N only after O
    local firstN = messages(r.sent, "N")[1]
    truthy(firstN, "N follows")
    r.run(1000)
    eq(#messages(r.sent, "O"), 1, "not again within 5 s")
    -- (1.3.0 review) D|1 again while on (only the range changed): no O, so B flips cannot make senders re-upload
    r.watch:setDemand(true, 30)
    r.step(10)
    eq(#messages(r.sent, "O"), 1, "no O for a change of range")
    r.watch:setDemand(true, 20)
    r.run(3600) -- the first O went out at 1020: the next is due at 6020
    eq(#messages(r.sent, "O"), 1)
    r.run(200)
    eq(#messages(r.sent, "O"), 2, "every 5 s")
    eq(r.reader.reads, 1, "the kept blob is resent")
    -- the look changes: read again, O again
    r.reader.look[a:GetAddress()] = "look-2"
    r.run(1000)
    eq(#messages(r.sent, "O"), 3, "a changed look sends O")
    eq(r.reader.reads, 2)
    truthy(messages(r.sent, "O")[3].text:find("look-2", 1, true), "the new look")
end)

test("watch: B flips (D|1 with another range each tick) resend no O (1.3.0 review)", function()
    local r = rig()
    r.enemy(5)
    r.enemy(7)
    r.watch:setDemand(true, 200)
    r.run(300)
    eq(#messages(r.sent, "O"), 2, "O on activation")
    for i = 1, 200 do
        r.watch:setDemand(true, i % 2 == 0 and 200 or 199)
        r.step(10)
    end
    eq(#messages(r.sent, "O"), 2, "no O for a change of range alone")
end)

test("watch: demand flipping off and on re-uploads an enemy's O at most once per REARM_MS (1.3.0 review)", function()
    local r = rig()
    r.enemy(5)
    r.watch:setDemand(true, 20)
    r.run(300)
    eq(#messages(r.sent, "O"), 1, "O on activation")
    for i = 1, 12 do -- 4.8 s of a peer flipping its B: 400 ms on, 400 ms off
        r.watch:setDemand(i % 2 == 0, 20)
        r.run(400)
    end
    r.watch:setDemand(true, 20)
    r.run(2500)
    local o = #messages(r.sent, "O")
    -- 1.2.x-style re-arming would send one O per on period (7 here); at most one per REARM_MS (2 s) is allowed
    truthy(o <= 1 + 5300 // 2000 + 1, "at most one O per REARM_MS while flipping: " .. o)
    truthy(o >= 2, "and the enemy streams again once it settles: " .. o)
end)

test("watch: one enemy's O is resent at most once a second (1.3.0 review)", function()
    local r = rig()
    r.enemy(5)
    r.watch:setDemand(true, 20)
    r.run(300)
    eq(#messages(r.sent, "O"), 1)
    -- a resend asked at every tick (whatever asks it): at most one a second
    for _ = 1, 150 do
        for _, e in pairs(r.watch._active) do e.resendO = true end
        r.step(10)
    end
    eq(#messages(r.sent, "O"), 2, "one resend in 1.5 s")
end)

test("watch: wantsHold while it streams enemies, not otherwise (1.3.0 review)", function()
    local r = rig()
    r.enemy(5)
    falsy(r.watch:wantsHold(), "nobody wants enemies")
    r.watch:setDemand(true, 20)
    falsy(r.watch:wantsHold(), "no enemy active yet")
    r.run(300)
    truthy(r.watch:wantsHold(), "an enemy is streamed")
    r.watch:setDemand(false, 0)
    falsy(r.watch:wantsHold(), "streaming stopped")
end)

test("LocalBroadcast keeps the animation hold while the enemy watch needs it (1.3.0 review)", function()
    local LocalBroadcast = require("LocalBroadcast")
    local releases, hold = 0, true
    local animation = { release = function() releases = releases + 1 end, hold = function() return true end }
    local b = LocalBroadcast.new({ animation = animation, enemyHold = function() return hold end, config = CONFIG })
    b:tick(1000, nil, false, function() return true end)
    eq(releases, 0, "not released while enemies are captured")
    hold = false
    b:tick(1033, nil, false, function() return true end)
    eq(releases, 1, "released once nobody needs it")
    local old = LocalBroadcast.new({ animation = animation, config = CONFIG }) -- no enemy watch: as before
    old:tick(1000, nil, false, function() return true end)
    eq(releases, 2)
end)

-- Bootstrap, through a whole fake client (client_builder)
local function bootClient()
    local Builder = require("client_builder")
    local FakeNet = require("fake_net")
    Builder.defineAssets()
    local client = Builder.client("A", { ["10.0.0.5"] = FakeNet.relay() }, "F02")
    return client, Builder
end

test("Bootstrap: a failing enemy watch tick does not stop teleports and probes; warned once (1.3.0 review)",
    function()
        local client, Builder = bootClient()
        local app = client.app
        local teleports = 0
        local teleportTick = app.teleport.tick
        app.teleport.tick = function(...)
            teleports = teleports + 1
            return teleportTick(...)
        end
        app.enemyWatch.tick = function() error("enemy watch boom") end
        Builder.step({ client }, 60)
        truthy(teleports > 0, "the teleport still ticks")
        local _, n = client:logText():gsub("enemy watch boom", "")
        eq(n, 1, "the enemy watch's error said once: " .. client:logText())
        falsy(client:logText():find("tick failed", 1, true), "the rest of the tick did not fail")
    end)

test("Bootstrap: LocalBroadcast's enemy hold is the enemy watch's wantsHold (1.3.0 review)", function()
    local client = bootClient()
    local app = client.app
    local hold = app.broadcast._d.enemyHold
    truthy(type(hold) == "function", "wired")
    app.enemyWatch.wantsHold = function() return true end
    eq(hold(), true)
    app.enemyWatch.wantsHold = function() return false end
    eq(hold(), false)
end)

test("watch: N at EnemySendHz with staggered keyframes", function()
    local r = rig()
    r.enemy(3)
    r.enemy(5)
    r.enemy(7)
    r.watch:setDemand(true, 20)
    r.run(1000) -- settle: looks read, slots prepared
    local from, fromEncoded = #r.sent + 1, #r.pose.encoded + 1
    r.run(4000)
    local perEid = {}
    for _, m in ipairs(messages(r.sent, "N", from)) do
        local eid = eidOf(m)
        perEid[eid] = (perEid[eid] or 0) + 1
        eq(m.reliable, false, "N is droppable")
        truthy(#m.text <= 24 * 1024 + 8)
        truthy(m.text:find("^N|%d+|1;%d+;"), "a PoseMessage blob")
    end
    for eid = 1, 3 do
        truthy(perEid[eid] and perEid[eid] >= 96 and perEid[eid] <= 104, "about 25 a second for eid " .. eid
            .. ": " .. tostring(perEid[eid]))
    end
    local keysByFrame, keysBySlot = {}, {}
    for i = fromEncoded, #r.pose.encoded do
        local e = r.pose.encoded[i]
        truthy(e.slot >= 4 and e.slot <= 6, "encoder slots 4..6 for 3 enemies")
        if e.keyframe then
            keysByFrame[e.frame] = (keysByFrame[e.frame] or 0) + 1
            keysBySlot[e.slot] = (keysBySlot[e.slot] or 0) + 1
        end
    end
    for frame, n in pairs(keysByFrame) do eq(n, 1, "one keyframe in frame " .. frame) end
    for slot = 4, 6 do
        truthy(keysBySlot[slot] and keysBySlot[slot] >= 3 and keysBySlot[slot] <= 5, "a keyframe a second, slot "
            .. slot .. ": " .. tostring(keysBySlot[slot]))
    end
    truthy(r.animation.holds > 0, "the animation hold is asked before capturing")
end)

test("watch: keyframes stay one a frame when every enemy needs one at once (dropped N)", function()
    local r = rig()
    r.enemy(3)
    r.enemy(5)
    r.enemy(7)
    r.watch:setDemand(true, 20)
    r.run(1000)
    E.dropSends = true -- every N dropped for a while: each enemy then needs a keyframe
    r.run(100)
    E.dropSends = false
    local fromEncoded = #r.pose.encoded + 1
    r.run(200)
    local keysByFrame, keys = {}, 0
    for i = fromEncoded, #r.pose.encoded do
        local e = r.pose.encoded[i]
        if e.keyframe then
            keys = keys + 1
            keysByFrame[e.frame] = (keysByFrame[e.frame] or 0) + 1
        end
    end
    eq(keys, 3, "a keyframe for each after the drops")
    for frame, n in pairs(keysByFrame) do eq(n, 1, "one keyframe in frame " .. frame) end
end)

test("capture: at most one prepare per tick; a waiting enemy sends nothing", function()
    local r = rig()
    r.enemy(3)
    r.enemy(5)
    r.enemy(7)
    r.watch:setDemand(true, 20)
    r.run(1000)
    eq(#r.finished.prepared, 3, "one prepare per enemy (slot, mesh)")
    local perTick = {}
    for _, p in ipairs(r.finished.prepared) do perTick[p.tick] = (perTick[p.tick] or 0) + 1 end
    for tick, n in pairs(perTick) do eq(n, 1, "prepares in tick " .. tick) end
    -- nothing went out for an enemy before its slot was prepared
    for _, m in ipairs(messages(r.sent, "N")) do
        local slot = 3 + eidOf(m) -- eids 1..3 sit on slots 4..6 here
        local preparedAt
        for _, p in ipairs(r.finished.prepared) do
            if p.slot == slot then preparedAt = p.tick end
        end
        truthy(preparedAt and preparedAt < m.frame, "N of eid " .. eidOf(m) .. " after its prepare")
    end
    r.run(2000)
    eq(#r.finished.prepared, 3, "not prepared again")
end)

test("capture: slots 4..7 only; another mesh on a slot is prepared again with a keyframe", function()
    local r = rig()
    local EnemyCapture = require("EnemyCapture")
    eq(EnemyCapture.slotFor(1), 4)
    eq(EnemyCapture.slotFor(4), 7)
    eq(EnemyCapture.slotFor(5), nil, "never above 7")
    eq(EnemyCapture.slotFor(0), nil)
    local a = character(3)
    local b = character(4, { mesh = "/Game/Enemy/Drone/M.M", bones = 65 })
    local cap = r.capture
    E.tick = 1
    cap:newTick()
    local blob, why = cap:capture(4, E.raw[a].Mesh, false)
    eq(blob, nil, "the tick it is prepared, nothing is sent")
    eq(why, "prepared")
    eq(#r.pose.resets, 1)
    eq(r.finished.prepared[1].numBones, 150)
    cap:newTick()
    blob = cap:capture(4, E.raw[a].Mesh, false)
    truthy(blob and blob:find("^1;1;300,0,0;0,0,0,1;1,1,1;0=K4$"), "one track 0, keyframe forced: " .. tostring(blob))
    blob = cap:capture(4, E.raw[a].Mesh, false)
    truthy(blob and blob:find(";0=D4$"), "a delta: " .. tostring(blob))
    eq(cap:capture(8, E.raw[a].Mesh, true), nil, "no slot 8")
    -- another mesh on slot 4
    cap:newTick()
    eq(select(2, cap:capture(4, E.raw[b].Mesh, false)), "prepared")
    eq(#r.finished.prepared, 2)
    eq(r.finished.prepared[2].path, "/Game/Enemy/Drone/M.M")
    eq(r.finished.prepared[2].numBones, 65)
    eq(#r.pose.resets, 2, "the encoder reset")
    -- one prepare per tick: a third mesh waits
    local c = character(5, { mesh = "/Game/Enemy/Other/M.M" })
    eq(select(2, cap:capture(5, E.raw[c].Mesh, false)), "waiting")
    cap:newTick()
    blob = cap:capture(4, E.raw[b].Mesh, false)
    truthy(blob and blob:find(";0=K4$"), "keyframe after the reset: " .. tostring(blob))
    -- the enemy freed: never read
    free(b)
    eq(select(2, cap:capture(4, E.raw[b].Mesh, false)), "gone")
end)

test("watch: a freed enemy is never read, and goes with Z", function()
    local r = rig()
    local a = r.enemy(5)
    r.enemy(6)
    r.watch:setDemand(true, 20)
    r.run(1000)
    local nBefore, sentBefore = #messages(r.sent, "N"), #r.sent
    truthy(nBefore > 0)
    free(a)
    r.watch:frame(E.now + 5) -- a frame right after it was freed
    r.run(300)
    local z = messages(r.sent, "Z")
    eq(#z, 1)
    eq(z[1].text, "Z|1")
    for _, m in ipairs(messages(r.sent, "N", sentBefore + 1)) do truthy(eidOf(m) ~= 1, "no N for the freed one") end
    -- the other one keeps going
    truthy(#messages(r.sent, "N") > nBefore)
end)

test("watch: demand off sends Z for every active enemy, then costs nothing", function()
    local r = rig()
    r.enemy(3)
    r.enemy(5)
    r.watch:setDemand(true, 20)
    r.run(1000)
    eq(r.watch:stats().active, 2)
    r.watch:setDemand(false, 20)
    local z = messages(r.sent, "Z")
    eq(#z, 2, "Z for each")
    local sentBefore = #r.sent
    E.calls = {}
    local reads, prepared, encoded = r.reader.reads + r.reader.signatures, #r.finished.prepared, #r.pose.encoded
    r.run(2000)
    eq(#r.sent, sentBefore, "nothing more is sent")
    local any = 0
    for _, n in pairs(E.calls) do any = any + n end
    eq(any, 0, "no engine call")
    eq(r.reader.reads + r.reader.signatures, reads)
    eq(#r.finished.prepared, prepared)
    eq(#r.pose.encoded, encoded)
    eq(r.watch:stats().active, 0)
    -- on again: the same enemies come back (with the next eids, 3 and 4: round robin)
    r.watch:setDemand(true, 20)
    r.run(500)
    eq(#messages(r.sent, "O", sentBefore + 1), 2)
end)

test("watch: a refused drawn pose is not streamed, counted and said once with its class", function()
    local r = rig()
    r.finished.refuse["/Game/Enemy/CH_Drone_BP_C/M.M"] = true
    r.enemy(3, { class = "CH_Drone_BP_C" })
    r.enemy(4, { class = "CH_Drone_BP_C" })
    r.enemy(6, { name = "Fine" })
    r.watch:setDemand(true, 20)
    r.run(2000)
    eq(r.watch:stats().refused, 1, "counted")
    eq(countLines(r.lines, "CH_Drone_BP_C"), 1, "said once with its class")
    local streamed = {}
    for _, m in ipairs(messages(r.sent, "N")) do streamed[eidOf(m)] = true end
    local byName = names(r.sent)
    for eid in pairs(streamed) do eq(byName[eid], "Fine", "only the one whose pose reads is streamed") end
    eq(#r.finished.prepared, 2, "the drone's mesh is not checked again for the second drone")
    -- the refused one that had its O went with Z
    for _, m in ipairs(messages(r.sent, "Z")) do falsy(byName[eidOf(m)] == "Fine") end
end)

test("watch: no enemies in a cutscene or without your character", function()
    local r = rig()
    r.enemy(3)
    r.watch:setDemand(true, 20)
    r.run(1000)
    eq(r.watch:stats().active, 1)
    r.step(10, true)
    eq(#messages(r.sent, "Z"), 1, "Z when a cutscene starts")
    local before = #r.sent
    for _ = 1, 50 do r.step(10, true) end
    eq(#r.sent, before, "nothing in the cutscene")
    r.run(600)
    eq(r.watch:stats().active, 1, "back after it")
    E.gone = true
    r.run(300)
    eq(#messages(r.sent, "Z"), 2, "Z when your character goes (a level change)")
end)

test("watch: stats for coop_dump", function()
    local r = rig()
    r.enemy(3)
    r.watch:setDemand(true, 20)
    r.run(1000)
    local s = r.watch:stats()
    eq(s.active, 1)
    eq(s.sentO, 1)
    truthy(s.sentN > 0)
    eq(s.sentZ, 0)
    eq(s.refused, 0)
    eq(s.demand, true)
    eq(s.enemyM, 20)
    truthy(type(s.why) == "string")
end)
