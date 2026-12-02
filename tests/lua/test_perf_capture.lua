-- 1.2.28 hitch pass: tests for the capture group (each test fails against 1.2.27 and passes with the fix).
-- Items 6, 12, 19, 21 of the hitch audit: the per-capture identity checks, the console-variable reads before every
-- capture, the cached /Script classes, and the closures the hot helpers made at every call. Every test also checks
-- the answers are what 1.2.27 gave (same tracks captured or skipped, same calls with the same arguments).
local AnimationThreading = require("AnimationThreading")
local ComponentFactory = require("ComponentFactory")
local ConsoleVariables = require("ConsoleVariables")
local Fake = require("fake_ue")
local Log = require("Log")
local PoseCapture = require("PoseCapture")
local UObjects = require("UObjects")

local function quietLog()
    local lines = {}
    return Log.new("[t] ", function(t) lines[#lines + 1] = t end, false), lines
end

-- Bytes the Lua heap grew by per call of fn (the collector stopped while measuring; one warm-up call first).
local function bytesPerCall(n, fn)
    fn()
    collectgarbage("collect")
    collectgarbage("stop")
    local before = collectgarbage("count")
    for _ = 1, n do fn() end
    local after = collectgarbage("count")
    collectgarbage("restart")
    return (after - before) * 1024 / n
end

-- UE4SS's FWeakObjectPtr userdata (what a TWeakObjectPtr property such as MasterPoseComponent reads as): it has Get()
-- and nothing else; any other member (IsValid) raises. `raised` counts those errors.
local weakErrors = { raised = 0 }
local WeakMT = { __index = function(_, k)
    weakErrors.raised = weakErrors.raised + 1
    error("FWeakObjectPtr has no member " .. tostring(k), 2)
end }
local function weakPointer(target)
    return setmetatable({ Get = function() return target or Fake.invalid end }, WeakMT)
end

-- A direct capture of `count` tracks (local array found, no drawn pose): the sources, their meshes and the capture.
local function directCapture(count)
    local world = Fake.world("PerfCapture")
    local actor = Fake.actor(world)
    local prints = {}
    local objects = UObjects.new({ objectPrint = function(address) return prints[address] end })
    local texts, location = {}, { X = 0, Y = 0, Z = 0 }
    local native = {
        resetEncoder = function() end,
        readBoneLocation = function() return location end,
        encode = function(_, t) return texts[t] end,
    }
    local locator = { locate = function() return 0x40 end, offset = function() return 0x40 end }
    local log = quietLog()
    local capture = PoseCapture.new(native, nil, nil, objects, log, { RotationDeadband = 0, TranslationDeadband = 0 },
        nil, locator, nil, nil)
    local sources, tracks, meshes = {}, {}, {}
    for t = 0, count - 1 do
        texts[t] = "pose" .. t
        local mesh = Fake.skeletalMesh("/Game/Perf/M" .. t .. ".M" .. t, { "root", "pelvis", "spine" })
        local c = Fake.component("SkeletalMeshComponent", actor)
        c:SetSkeletalMesh(mesh, true)
        prints[c._address] = Fake.printOf(c._address)
        sources[t], tracks[t], meshes[t] = c, { mesh = "/Game/Perf/M" .. t .. ".M" .. t }, mesh
    end
    truthy(capture:sync(world, sources, tracks), "synced")
    truthy(capture:direct(), "direct capture")
    return capture, sources, meshes, actor
end

local function keys(out)
    local list = {}
    for t, text in pairs(out or {}) do list[#list + 1] = t .. "=" .. text end
    table.sort(list)
    return table.concat(list, ",")
end

-- ---- item 6: the null MasterPoseComponent raised an error at every capture ----------------------------------------

test("item 6: a null weak MasterPoseComponent raises no error, and each track is captured or skipped as before", function()
    local capture, sources, meshes, actor = directCapture(5)
    local follower = Fake.component("SkeletalMeshComponent", actor)
    sources[0].MasterPoseComponent = nil                    -- no property value at all
    sources[1].MasterPoseComponent = weakPointer(nil)       -- a null weak pointer: animates on its own
    sources[2].MasterPoseComponent = weakPointer(follower)  -- a follower: no pose of its own
    sources[3].MasterPoseComponent = follower               -- a plain UObject wrapper (the fakes' form)
    sources[4].MasterPoseComponent = weakPointer(Fake.invalid)
    weakErrors.raised = 0
    local out = capture:capture(true)
    eq(keys(out), "0=pose0,1=pose1,4=pose4", "the tracks 1.2.27 captured")
    truthy(capture:takeStale(), "a follower marks the capture stale, as before")
    eq(weakErrors.raised, 0, "errors raised reading MasterPoseComponent")
    for _ = 1, 10 do capture:capture(false) end
    eq(weakErrors.raised, 0, "errors raised over 10 more captures")
    -- the same weak pointer as a plain UObject (Get fails): the old path still answers
    eq(UObjects.weakPtr(follower), follower, "a plain UObject is itself")
    eq(UObjects.weakPtr(nil), nil)
    eq(UObjects.weakPtr(weakPointer(nil)), nil)
    eq(UObjects.weakPtr(weakPointer(follower)), follower)
    eq(UObjects.weakPtr(Fake.invalid), nil)
    eq(UObjects.weakPtr("text"), nil)
    local _ = meshes
end)

-- ---- item 12: the identity check re-read the kept mesh's address at every capture ------------------------------------

test("item 12: the kept mesh's address is read once at sync, and a changed mesh is still refused", function()
    local capture, sources, meshes = directCapture(2)
    local addressReads, validReads = 0, 0
    for _, mesh in pairs(meshes) do
        mesh.GetAddress = function(self) addressReads = addressReads + 1 return rawget(self, "_address") end
        mesh.IsValid = function(self) validReads = validReads + 1 return rawget(self, "_valid") == true end
    end
    eq(keys(capture:capture(true)), "0=pose0,1=pose1")
    eq(addressReads, 2, "one GetAddress per track per capture (the fresh SkeletalMesh only)")
    eq(validReads, 2, "IsValid on the fresh mesh is still asked")
    -- another mesh on track 1: refused before it is asked IsValid (same answer: skipped, stale)
    local other = Fake.skeletalMesh("/Game/Perf/Other.Other", { "root" })
    local otherValid = 0
    other.IsValid = function() otherValid = otherValid + 1 return true end
    sources[1].SkeletalMesh = other
    eq(keys(capture:capture(true)), "0=pose0", "track 1 skipped")
    truthy(capture:takeStale(), "stale, as before")
    eq(otherValid, 0, "a mesh of another address is refused without IsValid")
    -- no mesh at all: skipped
    sources[1].SkeletalMesh = nil
    eq(keys(capture:capture(true)), "0=pose0")
    -- the same address but an invalid wrapper: still refused (IsValid is kept after the address match)
    sources[1].SkeletalMesh = setmetatable({ GetAddress = function() return rawget(meshes[1], "_address") end },
        { __index = function() return function() return false end end })
    eq(keys(capture:capture(true)), "0=pose0", "an invalid mesh of the same address is refused")
end)

test("item 12/21: a capture of 4 tracks makes no closures (only the result table)", function()
    local capture, sources = directCapture(4)
    for t = 0, 3 do sources[t].MasterPoseComponent = weakPointer(nil) end
    local perCapture = bytesPerCall(200, function() capture:capture(false) end)
    truthy(perCapture < 400, "bytes per capture of 4 tracks: " .. perCapture)
end)

-- ---- item 19: immortal default objects and /Script classes ---------------------------------------------------------

local function consoleFor(lib, controller)
    local finds = { n = 0 }
    local cv = ConsoleVariables.new({
        StaticFindObject = function(path)
            finds.n = finds.n + 1
            if path == Fake.KISMET and lib.found ~= false then return lib end
            return Fake.invalid
        end,
        GetPlayerController = function() return controller end,
    })
    return cv, finds
end

local function countedLibrary()
    local lib = Fake.kismetLibrary()
    lib.isValid, lib.reads = 0, 0
    lib.IsValid = function(self) self.isValid = self.isValid + 1 return true end
    local read = lib.GetConsoleVariableIntValue
    lib.GetConsoleVariableIntValue = function(self, name)
        self.reads = self.reads + 1
        return read(self, name)
    end
    return lib
end

test("item 19: ConsoleVariables validates KismetSystemLibrary's default object once, and still retries until found", function()
    local lib = countedLibrary()
    lib.found = false
    local cv, finds = consoleFor(lib, { IsValid = function() return true end })
    eq(cv:get("a.ParallelAnimUpdate"), nil, "not found yet")
    lib.found = nil
    eq(cv:get("a.ParallelAnimUpdate"), 1, "found at the next call")
    local findsThen, validThen = finds.n, lib.isValid
    for _ = 1, 20 do eq(cv:get("a.ParallelAnimEvaluation"), 1) end
    eq(finds.n, findsThen, "no more lookups")
    eq(lib.isValid - validThen, 0, "no more IsValid on the default object")
    eq(lib.reads, 21, "every get still reads the variable")
    truthy(cv:set("a.ParallelAnimUpdate", 0), "set")
    eq(lib.commands[#lib.commands], "a.ParallelAnimUpdate 0")
    eq(cv:get("a.ParallelAnimUpdate"), 0)
end)

test("item 19: hold() still reads the 3 variables before every capture and puts them back when the game changes them", function()
    local lib = countedLibrary()
    local cv = consoleFor(lib, { IsValid = function() return true end })
    local log = quietLog()
    local animation = AnimationThreading.new(cv, log)
    eq(animation:hold(0), false, "first hold sets them")
    eq(lib.cvars["a.ParallelAnimEvaluation"], 0)
    eq(animation:hold(100), true, "settled")
    local validThen, reads = lib.isValid, lib.reads
    for i = 1, 10 do eq(animation:hold(100 + i), true) end
    eq(lib.reads - reads, 30, "3 reads before every capture")
    eq(lib.isValid - validThen, 0, "the default object is not validated again")
    -- the game turns one back on (a level load): noticed at the very next capture
    local commands = #lib.commands
    lib.cvars["a.ParallelAnimUpdate"] = 1
    eq(animation:hold(200), false, "not settled again yet")
    eq(lib.cvars["a.ParallelAnimUpdate"], 0, "off again")
    eq(#lib.commands - commands, 3, "all three set again")
    eq(animation:hold(300), true)
    animation:release()
    eq(lib.cvars["a.ParallelAnimEvaluation"], 1, "the engine's own values back")
    eq(lib.cvars["a.ParallelAnimUpdate"], 1)
    eq(lib.cvars["a.ForceParallelAnimUpdate"], 0)
end)

test("item 19/21: a settled hold() allocates nothing", function()
    local lib = countedLibrary()
    local cv = consoleFor(lib, { IsValid = function() return true end })
    local animation = AnimationThreading.new(cv, quietLog())
    animation:hold(0)
    animation:hold(100)
    local now = 100
    local perHold = bytesPerCall(200, function()
        now = now + 1
        animation:hold(now)
    end)
    truthy(perHold < 8, "bytes per settled hold: " .. perHold)
end)

test("item 19: UObjects:class validates a /Script class once and returns the same object", function()
    local valids, finds = 0, 0
    local class = { IsValid = function() valids = valids + 1 return true end }
    local missing = true
    local objects = UObjects.new({ StaticFindObject = function(path)
        finds = finds + 1
        if path == "/Script/Engine.Actor" and not missing then return class end
        return Fake.invalid
    end })
    eq(objects:class("/Script/Engine.Actor"), nil, "not there yet")
    missing = false
    eq(objects:class("/Script/Engine.Actor"), class)
    local validThen, findsThen = valids, finds
    for _ = 1, 10 do eq(objects:class("/Script/Engine.Actor"), class) end
    eq(valids - validThen, 0, "no IsValid on a cached class")
    eq(finds - findsThen, 0, "no lookups")
    eq(objects:class("/Game/Thing.Thing_C"), nil, "only /Script classes")
end)

-- ---- item 21: closures in the hot helpers ---------------------------------------------------------------------------

test("item 21: UObjects.valid and weakPtr make no closure", function()
    local object = Fake.skeletalMesh("/Game/Perf/V.V", { "root" })
    truthy(UObjects.valid(object))
    falsy(UObjects.valid(Fake.invalid))
    falsy(UObjects.valid(weakPointer(nil)), "a raising IsValid is not valid")
    local pointer = weakPointer(object)
    -- (Fake.invalid makes a new function at each member access: an invalid object of our own that does not)
    local invalid = { IsValid = function() return false end }
    local perCall = bytesPerCall(500, function()
        UObjects.valid(object)
        UObjects.valid(invalid)
        UObjects.weakPtr(pointer)
    end)
    truthy(perCall < 8, "bytes per call: " .. perCall)
end)

test("item 21: ComponentFactory:move makes the same calls with the same arguments, and only the hit-result table", function()
    local log, lines = quietLog()
    local factory = ComponentFactory.new(nil, log)
    local calls = {}
    local actor = {
        K2_SetActorLocationAndRotation = function(self, loc, rot, sweep, hit, teleport)
            calls[#calls + 1] = { "set", self, loc, rot, sweep, hit, teleport }
        end,
        K2_TeleportTo = function(self, loc, rot) calls[#calls + 1] = { "tp", self, loc, rot } end,
    }
    local loc, rot = { X = 1, Y = 2, Z = 3 }, { Pitch = 0, Yaw = 90, Roll = 0 }
    eq(factory:move(actor, loc, rot, true), true)
    eq(factory:move(actor, loc, rot, false), true)
    eq(factory:move(actor, loc, rot, nil), true)
    eq(factory:move(actor, loc, rot, "yes"), true)
    eq(#calls, 4)
    local hits = {}
    for i, want in ipairs({ true, false, false, false }) do
        local c = calls[i]
        eq(c[1], "set") eq(c[2], actor) eq(c[3], loc) eq(c[4], rot) eq(c[5], false) eq(c[7], want, "teleport " .. i)
        eq(type(c[6]), "table") eq(next(c[6]), nil, "an empty hit result")
        falsy(hits[c[6]], "a fresh hit result each call")
        hits[c[6]] = true
    end
    -- the cached form failing: false and its error, as before
    local broken = { K2_SetActorLocationAndRotation = function() error("gone") end }
    local ok, err = factory:move(broken, loc, rot, true)
    eq(ok, false)
    truthy(tostring(err):find("gone"), "the error comes back")
    -- a game where only teleporting works: the second form is found, remembered and said once
    local other = ComponentFactory.new(nil, log)
    local tpOnly = { K2_SetActorLocationAndRotation = function() error("no such function") end,
        K2_TeleportTo = function(self, l, r) calls[#calls + 1] = { "tp", self, l, r } end }
    eq(other:move(tpOnly, loc, rot, false), true)
    eq(other:move(tpOnly, loc, rot, true), true)
    eq(calls[#calls][1], "tp") eq(calls[#calls][3], loc) eq(calls[#calls][4], rot)
    eq(other._mover, 2)
    local said = 0
    for _, line in ipairs(lines) do if line:find("moving remote players by teleport", 1, true) then said = said + 1 end end
    eq(said, 1, "said once")
    -- nothing works: false, warned
    local none = ComponentFactory.new(nil, log)
    eq(none:move({}, loc, rot, true), false)
end)

test("item 21: a move allocates only its hit result", function()
    local factory = ComponentFactory.new(nil, (quietLog()))
    local moves = 0
    local actor = { K2_SetActorLocationAndRotation = function() moves = moves + 1 end }
    local loc, rot = { X = 1, Y = 2, Z = 3 }, { Pitch = 0, Yaw = 90, Roll = 0 }
    local perMove = bytesPerCall(500, function() factory:move(actor, loc, rot, false) end)
    truthy(perMove <= 64, "bytes per move: " .. perMove)
end)
