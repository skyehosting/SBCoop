-- The freeze recorder's side in Lua (SBNet_FreezeWatch, SBNet_Beat; the DLL's FreezeRecorder writes freeze.txt):
-- the watch starts once with the mod folder's freeze.txt, every tick beats its steps from "tick" to "tick end",
-- a puppet build beats before each engine call it makes, and a DLL without the two bindings changes nothing.
local Builder = require("client_builder")
local Fake = require("fake_ue")
local FakeNet = require("fake_net")
local UObjects = require("UObjects")

-- Whether `wanted` appears in `list` in that order (other entries may come between).
local function inOrder(list, wanted)
    local at = 1
    for _, step in ipairs(list) do
        if step == wanted[at] then at = at + 1 end
        if at > #wanted then return true, nil end
    end
    return false, wanted[at]
end

local function has(list, value)
    for _, v in ipairs(list) do if v == value then return true end end
    return false
end

local function connected(options)
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local a = Builder.client("A", relays, "F02", options)
    local b = Builder.client("B", relays, "F02", options)
    return a, b, relays
end

local function connect(a, b)
    a:command("connect 10.0.0.5")
    b:command("connect 10.0.0.5")
    Builder.step({ a, b }, 20)
end

test("the freeze watch starts once, on the mod folder's freeze.txt, with the mod's version", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    eq(#solo.api.freezeWatches, 1, "started once, at load")
    eq(solo.api.freezeWatches[1].path, "C:/fake/SBCoop/freeze.txt", "next to settings.txt and coop_dump.txt")
    eq(solo.api.freezeWatches[1].version, Builder.MOD_VERSION)
    truthy(solo:logText():find("freeze recorder on", 1, true), solo:logText())
    Builder.step({ solo }, 3)
    eq(#solo.api.freezeWatches, 1, "ticks never start it again")
end)

test("every tick beats its steps, from tick to tick end", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    solo.api.beats = {}
    Builder.step({ solo }, 1)
    local beats = solo.api.beats
    eq(beats[1], "tick", "the first beat of a tick")
    eq(beats[#beats], "tick end", "the last beat of a tick")
    local ok, missing = inOrder(beats, { "tick", "game console", "auto-connect", "relay pump", "join progress",
        "local player", "local broadcast", "host info", "host invites", "auto-accept", "net check", "remote players",
        "tick end" })
    truthy(ok, "the tick's steps in order; missing " .. tostring(missing) .. " in " .. table.concat(beats, ", "))
    solo.api.beats = {}
    Builder.step({ solo }, 2)
    local ticks = 0
    for _, step in ipairs(solo.api.beats) do if step == "tick" then ticks = ticks + 1 end end
    eq(ticks, 2, "one tick beat per tick")
end)

test("a tick that raises still beats tick end", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    solo.app.session.tick = function() error("boom") end
    solo.api.beats = {}
    Builder.step({ solo }, 1)
    eq(table.concat(solo.api.beats, ","), "tick,tick end")
    truthy(solo:logText():find("tick failed", 1, true), "the failure is still logged")
end)

test("a call of the game's function on another thread does nothing there, and the next one, on the game thread, runs", function()
    -- UE4SS 3.0.1 runs a hook where the hooked function runs, and ExecuteInGameThread's callback inside the next
    -- ProcessEvent call, on whichever thread makes it. The 1.2.3 freeze record caught the tick on
    -- "TaskGraphThreadHP 26", stuck in CopyPoseFromSkeletalComponent while the mirror's poses were captured.
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
    Builder.step({ solo }, 5)
    truthy(Builder.puppetOf(solo, 0), "the mirror is up, so every tick captures your pose")
    local ran = 0
    local tick = solo.app.session.tick
    solo.app.session.tick = function(...)
        ran = ran + 1
        return tick(...)
    end
    solo.api.gameThread = false
    solo.api.beats = {}
    Builder.step({ solo }, 3)
    eq(ran, 0, "no tick work off the game thread")
    eq(#solo.api.beats, 0, "not even a beat (the recorder watches the thread that beats), so no pose capture either")
    eq(solo.app.frames.offThread, 3, "each one counted")
    eq(#solo.queue, 0, "nothing queued: the background tick is off in play")
    solo.api.gameThread = nil
    Builder.step({ solo }, 1)
    eq(ran, 1, "the next queued tick runs, on the game thread")
    eq(solo.api.beats[1], "tick")
    Builder.step({ solo }, 5) -- poses go out 20 times a second, not every tick
    eq(ran, 6, "and every tick after it")
    truthy(has(solo.api.beats, "pose encode"), "and your pose is captured again")
    local path = os.tmpname() -- the dump writes with the real io library
    truthy(solo.app.dump:write(path))
    local f = assert(io.open(path, "r"))
    local text = f:read("a")
    f:close()
    os.remove(path)
    truthy(text:find("ticks that came on another thread and were skipped: 0 (background ticks), 3 (calls of the game's "
        .. "functions)", 1, true), "coop_dump says how many: " .. text)
    truthy(text:find("what runs SBCoop: the game's own CH_P_EVE_01_Blueprint_C:ReceiveTick (its game thread)", 1, true), text)
    truthy(text:find("background tick (from UE4SS's async thread, which UE4SS 3.0.1 can crash on): off (the watchdog "
        .. "only looks)", 1, true), text)
    truthy(text:find("animation threading: a.ParallelAnimEvaluation=0 a.ParallelAnimUpdate=0", 1, true), text)
    truthy(text:find("SB.Optimize.TickAnimationAsnycTask=", 1, true), "Stellar Blade's own switch is shown")
    truthy(text:find("held on the game thread by SBCoop: true", 1, true), text)
end)

-- The 1.2.4 freeze record: the game thread stuck in CopyPoseFromSkeletalComponent inside UE4SS's hook, one animation
-- worker parked on a lock (UE4SS's, which its hooks take whenever Blueprint code runs), every other worker idle.
test("while your pose is captured the engine animates on its main thread; nobody watching gives its setting back", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    local cvars = solo.kismet.cvars
    Builder.step({ solo }, 5)
    eq(cvars["a.ParallelAnimEvaluation"], 1, "untouched while nobody needs your pose")
    eq(#solo.kismet.commands, 0)
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
    solo.api.beats = {}
    Builder.step({ solo }, 3) -- 48 ms
    eq(cvars["a.ParallelAnimEvaluation"], 0, "parallel evaluation off")
    eq(cvars["a.ParallelAnimUpdate"], 0, "parallel update off")
    eq(cvars["a.ForceParallelAnimUpdate"], 0)
    falsy(has(solo.api.beats, "pose encode"), "no capture before animation handed to workers has finished")
    Builder.step({ solo }, 10) -- past 100 ms
    truthy(has(solo.api.beats, "pose encode"), "then your pose is captured")
    local _, said = solo:logText():gsub("animates on its main thread", "")
    eq(said, 1, "said once in UE4SS.log")
    eq(solo:command("coop_mirror"), "mirror off")
    Builder.step({ solo }, 2)
    eq(cvars["a.ParallelAnimEvaluation"], 1, "the engine's own value is back")
    eq(cvars["a.ParallelAnimUpdate"], 1)
    eq(cvars["a.ForceParallelAnimUpdate"], 0)
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
    Builder.step({ solo }, 3)
    eq(cvars["a.ParallelAnimEvaluation"], 0, "and off again for the next mirror")
end)

test("an engine that keeps animating on workers never gets your pose captured, and the log says why once", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    solo.kismet.stuck["a.ParallelAnimEvaluation"] = true
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
    solo.api.beats = {}
    Builder.step({ solo }, 60)
    falsy(has(solo.api.beats, "pose encode"), "never captured, so no freeze")
    eq(solo.kismet.cvars["a.ParallelAnimUpdate"], 1, "nothing left half changed")
    local _, said = solo:logText():gsub("cannot keep the game's animation on its main thread", "")
    eq(said, 1, "said once")
    truthy(Builder.puppetOf(solo, 0), "the mirror still appears (standing still)")
end)

test("parallel animation turned back on by the game is turned off again before the next capture", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
    Builder.step({ solo }, 20)
    solo.kismet.cvars["a.ParallelAnimEvaluation"] = 1 -- say a level load applies the game's settings again
    solo.api.beats = {}
    Builder.step({ solo }, 4)
    eq(solo.kismet.cvars["a.ParallelAnimEvaluation"], 0, "off again at the next capture")
    falsy(has(solo.api.beats, "pose encode"), "and no capture until it settled again")
    Builder.step({ solo }, 10)
    truthy(has(solo.api.beats, "pose encode"), "then captures again")
end)

test("the engine's animation threading comes back after a level change took the player controller away", function()
    -- review wf_1e576d1c-f33: a release with no player controller was dropped, and the next hold saved our zeros
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    local cvars = solo.kismet.cvars
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
    Builder.step({ solo }, 12)
    eq(cvars["a.ParallelAnimEvaluation"], 0)
    eq(solo:command("coop_mirror"), "mirror off")
    solo:dropController() -- a hard level change: no player controller for a while
    Builder.step({ solo }, 5)
    eq(cvars["a.ParallelAnimEvaluation"], 0, "nothing can be set without a player controller")
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true)) -- back on before the controller is
    Builder.step({ solo }, 3)
    eq(solo:command("coop_mirror"), "mirror off")
    solo:newController()
    Builder.step({ solo }, 20) -- the new controller is looked for at most every PlayerLookup.RESCAN_MS
    eq(cvars["a.ParallelAnimEvaluation"], 1, "the engine's own value, not the zeros left behind")
    eq(cvars["a.ParallelAnimUpdate"], 1)
    eq(cvars["a.ForceParallelAnimUpdate"], 0)
end)

test("a tick that keeps failing before the pose step still gives the engine its animation threading back", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
    Builder.step({ solo }, 12)
    eq(solo.kismet.cvars["a.ParallelAnimEvaluation"], 0)
    solo.app.session.tick = function() error("boom") end
    -- the per-frame sending stops FRAME_STALE_MS after the last good tick, and nobody asks for 500 ms after that
    Builder.step({ solo }, 50) -- 800 ms
    eq(solo.kismet.cvars["a.ParallelAnimEvaluation"], 1, "back once nobody asked for it for 500 ms")
end)

-- The 1.2.6 crash (UE4Minidump 16:59:34): EXCEPTION_ACCESS_VIOLATION reading address 0 inside
-- CopyPoseFromSkeletalComponent, called from the mod's tick, a minute into coop_mirror while running and fighting.
test("a part whose mesh changed under the capture rig is not copied, and the rig is rebuilt from a fresh read", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
    Builder.step({ solo }, 20)
    Fake.dangerousCopies = 0
    solo.parts.hair:SetSkeletalMesh(Fake.assets[Builder.EYES], true) -- a mod swaps the mesh
    solo.parts.hair.animPose = nil
    Builder.step({ solo }, 30)
    eq(Fake.dangerousCopies, 0, "never copied from a source whose mesh is not the capture skeleton's")
    truthy(solo.api.beats and true)
    -- the rig follows: the hair's skeleton is now captured from the new mesh
    local found = false
    for _, e in pairs(solo.app.capture._tracks) do
        if e.mesh == Fake.assets[Builder.EYES] then found = true end
    end
    truthy(found, "rebuilt with the new mesh")
end)

test("a part that now follows another mesh is not copied (its bone array is empty)", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
    Builder.step({ solo }, 20)
    Fake.dangerousCopies = 0
    solo.parts.hair.MasterPoseComponent = solo.parts.body -- the game makes it follow the body now
    Builder.step({ solo }, 30)
    eq(Fake.dangerousCopies, 0, "never copied from a master-pose follower")
    falsy(solo:logText():find("tick failed", 1, true), solo:logText())
end)

-- 1.2.13 crashed when the player jumped (freeze.txt: last step CopyPoseFromSkeletalComponent, the third track; the
-- game read address 0): a part's own bone array was empty for a moment while it kept its mesh and had no master
-- pose, and the engine's copy reads bone 0 of what it copied. Since 1.2.14 poses are read straight from the parts,
-- and an array that does not hold its bones is not read that tick.
test("a part whose bone array is empty for a moment is never copied, and is read again once it is back", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
    Builder.step({ solo }, 20)
    Fake.dangerousCopies = 0
    local pose = solo.parts.hair.animPose
    solo.parts.hair.animPose = {} -- taken down for a moment: same mesh, no master, no bones in its array
    Builder.step({ solo }, 10)
    eq(Fake.dangerousCopies, 0, "never copied from an empty bone array")
    truthy(solo.app.capture:direct(), "read straight from the parts")
    truthy(solo.app.capture.skipped > 0, "the hair was not read while its array was empty")
    falsy(solo:logText():find("tick failed", 1, true), solo:logText())
    local before = solo.api.encodes
    solo.parts.hair.animPose = pose
    pose[3] = { X = 0, Y = -7, Z = 150, tag = "moved" }
    Builder.step({ solo }, 10)
    truthy(solo.api.encodes > before, "read and sent again once it is back")
end)

-- 1.2.16: the operator, "her polytail is still spazzing out on the clone" (investigation wf_ce242bd0-007, R1). The
-- body's local pose array holds the animation's pose for the bones physics blends in (the ponytail chain) between the
-- frame's animation evaluation and its physics step; read at a moment that lands there, the chain went out in its
-- animated shape, otherwise in its physics shape, and the copy's ponytail flipped between the two.
test("the ponytail chain goes out as the game draws it, whatever part of the frame the pose is read in", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
    local body = solo.parts.body
    local PONY = 6 -- pony_root: physics blends it in, like Eve's ponytail chain
    local base = Fake.copy(body.animPose)
    local function frame(n)
        local drawn = Fake.copy(base)
        drawn[5] = { X = n % 5, Y = 0, Z = 10, tag = "idle" } -- the animation moves the hand: poses go out
        drawn[PONY] = { X = 0, Y = -20, Z = -30, tag = "physics" }
        local array = Fake.copy(drawn)
        -- the pose is read before the physics step in 3 frames out of 7 here
        if n % 7 < 3 then array[PONY] = { X = 0, Y = 0, Z = 5, tag = "animation" } end
        body.drawnPose, body.animPose = drawn, array
        body.readBuffer = n % 2 -- the engine swaps its two buffers every frame
        Builder.step({ solo }, 1)
    end
    -- the drawn pose is confirmed over a few probes (each a few hundred ms apart in game), then the next look read
    -- switches the tracks to it
    local n = 0
    repeat
        n = n + 1
        frame(n)
    until n >= 900 or (solo.app.finished and solo.app.finished:offsets())
    for _ = 1, 5 do
        n = n + 1
        frame(n)
    end
    solo.api.sentPoses[0] = {}
    for _ = 1, 100 do
        n = n + 1
        frame(n)
    end
    local shapes = {}
    for _, pose in ipairs(solo.api.sentPoses[0] or {}) do
        shapes[pose[PONY].tag] = (shapes[pose[PONY].tag] or 0) + 1
    end
    truthy((shapes.physics or 0) >= 50, "the body's pose went out: " .. tostring(shapes.physics))
    eq(shapes.animation, nil, "never the animation-only chain")
    truthy(solo.app.finished:offsets(), "sent from the pose the game draws")
    eq(solo.app.capture.finishedTracks, 2, "the body and the hair")
    falsy(solo:logText():find("tick failed", 1, true), solo:logText())
end)

-- The game's setup: the local array is found first (as in 1.2.14 and 1.2.15), then the drawn pose is confirmed; the
-- body has Eve's ponytail chain (the review's C9 and C17).
local CHAIN_BONES = { "root", "Bip001-Spine1", "head", "Ab-TL-HairB01", "Ab-TL-HairB05", "Ab-TL-HairB09", "hand_r" }
local HANG = { X = 0, Y = 0, Z = 0, W = 1 }
local SWUNG = { X = 0, Y = 0.258819, Z = 0, W = 0.965926 } -- the animation's chain, 30 degrees off physics'

local function chainBody(solo, path)
    local body = solo.parts.body
    body:SetSkeletalMesh(Fake.skeletalMesh(path, CHAIN_BONES, {}), true)
    body.simulating = { ["Ab-TL-HairB01"] = true, ["Ab-TL-HairB05"] = true, ["Ab-TL-HairB09"] = true }
    local function pose(n, q, tag)
        return { { X = 1, Y = 0, Z = 0 }, { X = 0, Y = 0, Z = 90 }, { X = 0, Y = 0, Z = 60 },
            { X = 0, Y = -5, Z = 0, Q = q, tag = tag }, { X = 0, Y = -5, Z = -10, Q = q, tag = tag },
            { X = 0, Y = -5, Z = -10, Q = q, tag = tag }, { X = n % 5, Y = 0, Z = 10, tag = "idle" } }
    end
    -- one frame: the read buffer holds physics' chain; the local array too, except between the animation and the
    -- physics step (`early`); `mirrored`: a helper bone with a negative scale (a 3ds Max rig's); `garbled`: a bone whose
    -- rotation in the buffer is no unit quaternion (no pose the game drew)
    return function(n, early, mirrored, garbled)
        body.drawnPose = pose(n, HANG, "physics")
        body.animPose = early and pose(n, SWUNG, "animation") or pose(n, HANG, "physics")
        if mirrored then body.drawnPose[7].S = { X = -1, Y = 1, Z = 1 } end
        if garbled then body.drawnPose[3].Q = { X = 0, Y = 0, Z = 0, W = 2 } end
        body.readBuffer = n % 2
        Builder.step({ solo }, 1)
    end
end

test("with the local array found too, the body goes out as the game draws it, and coop_dump measures the old flip", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    local frame = chainBody(solo, "/Game/Art/Character/PC/CH_P_EVE_77/CH_P_EVE_77.CH_P_EVE_77")
    solo:command("coop_mirror")
    for n = 1, 20 do frame(n, false) end -- the first look read finds the local array
    eq(solo.app.capture._sourceLocator:offset(), Fake.SK_LIVE_OFFSET, "the local array is found")
    local n = 20
    repeat
        n = n + 1
        frame(n, n % 7 < 3)
    until n >= 900 or solo.app.finished:offsets()
    for _ = 1, 5 do
        n = n + 1
        frame(n, n % 7 < 3)
    end
    solo.api.sentPoses[0] = {}
    local drawnBefore = solo.api.encodedFinished or 0
    for _ = 1, 100 do
        n = n + 1
        frame(n, n % 7 < 3)
    end
    local shapes = {}
    for _, pose in ipairs(solo.api.sentPoses[0] or {}) do shapes[pose[5].tag] = (shapes[pose[5].tag] or 0) + 1 end
    truthy((shapes.physics or 0) >= 50, "the body went out: " .. tostring(shapes.physics))
    eq(shapes.animation, nil, "never the animation-only chain")
    eq(solo.app.capture.finishedTracks, 1, "the body; the hair keeps its local array")
    truthy((solo.api.encodedFinished or 0) - drawnBefore >= 50, "the body from the drawn pose")
    local path = os.tmpname()
    truthy(solo.app.dump:write(path))
    local f = assert(io.open(path, "r"))
    local text = f:read("a")
    f:close()
    os.remove(path)
    truthy(text:find("your pose: sent as the game draws it (1 track(s)", 1, true), text)
    truthy(text:find("finished pose: found", 1, true), text)
    truthy(text:find("3 simulate physics", 1, true), text)
    local flips, compared = text:match("on the chain: (%d+) of (%d+)")
    truthy(tonumber(compared or "0") > 0 and tonumber(flips or "0") > 0, "the old flip is measured: " .. tostring(flips)
        .. " of " .. tostring(compared))
end)

-- Until the drawn pose is found, then a few frames more: the frame number reached.
local function untilFound(solo, frame, mirrored)
    for n = 1, 20 do frame(n, false, mirrored) end
    local n = 20
    repeat
        n = n + 1
        frame(n, n % 7 < 3, mirrored)
    until n >= 900 or solo.app.finished:offsets()
    for _ = 1, 5 do
        n = n + 1
        frame(n, n % 7 < 3, mirrored)
    end
    return n
end

-- 2026-11-29, 1.2.16 in game: "track 0: the drawn pose does not read back as the game's" for a rig with 3ds Max helper
-- bones. The 1.2.16 DLL refused every mirrored bone (a negative scale), and with one of them the whole body; 1.2.17
-- turns them the engine's way (native tests: FinishedPoseTest; fix ledger F-20261130-0013).
test("a mirrored helper bone no longer keeps the body from going out as the game draws it", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    local frame = chainBody(solo, "/Game/Art/Character/PC/CH_P_EVE_80/CH_P_EVE_80.CH_P_EVE_80")
    solo:command("coop_mirror")
    local n = untilFound(solo, frame, true)
    eq(solo.app.capture.finishedTracks, 1, "the body from its drawn pose, its mirrored bone with it")
    solo.api.sentPoses[0] = {}
    for _ = 1, 60 do
        n = n + 1
        frame(n, n % 7 < 3, true)
    end
    local shapes = {}
    for _, pose in ipairs(solo.api.sentPoses[0] or {}) do shapes[pose[5].tag] = (shapes[pose[5].tag] or 0) + 1 end
    truthy((shapes.physics or 0) >= 20, "the body went out: " .. tostring(shapes.physics))
    eq(shapes.animation, nil, "never the animation-only chain")
    eq(solo.app.capture.refused, 0, "nothing refused")
    falsy(solo:logText():find("does not read back", 1, true), solo:logText())
end)

-- The review's C1/C6/C7: one bone the DLL cannot turn into parent space refuses the whole frame.
test("a body whose drawn pose cannot be turned (a garbled rotation) keeps going out from its local array", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    local frame = chainBody(solo, "/Game/Art/Character/PC/CH_P_EVE_78/CH_P_EVE_78.CH_P_EVE_78")
    solo:command("coop_mirror")
    local n = untilFound(solo, frame)
    eq(solo.app.capture.finishedTracks, 1)
    -- a bone's rotation in the buffer turns garbled from now on
    solo.api.sentPoses[0] = {}
    for _ = 1, 60 do
        n = n + 1
        frame(n, false, false, true)
    end
    truthy(#(solo.api.sentPoses[0] or {}) >= 30, "the body kept going out: " .. #(solo.api.sentPoses[0] or {}))
    truthy(solo.app.capture.refused >= 5, "the refusals were counted: " .. solo.app.capture.refused)
    eq(solo.app.capture.finishedTracks, 0, "back on its local array")
    truthy(solo:logText():find("its drawn pose cannot be sent; its local pose is sent", 1, true), solo:logText())
end)

test("a bone named like a socket is not compared, and coop_dump says why a drawn pose was not taken", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    local frame = chainBody(solo, "/Game/Art/Character/PC/CH_P_EVE_79/CH_P_EVE_79.CH_P_EVE_79")
    -- the mesh has a socket of a bone's name: the engine gives the socket for it (its own offset on its bone), not the
    -- bone's parent-space transform; 1.2.16 compared it and refused the body
    solo.parts.body.SkeletalMesh.meshSockets = { hand_r = { Translation = { X = 4, Y = 0, Z = 0 },
        Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } } }
    solo:command("coop_mirror")
    local n = untilFound(solo, frame)
    eq(solo.app.capture._sourceLocator:offset(), Fake.SK_LIVE_OFFSET, "the local array is found (the socket skipped)")
    eq(solo.app.capture._tracks[0].finished, true, "the socket's name was not compared: the body goes out as the game draws it")
    -- one bone where the game has it elsewhere: the body's drawn pose is not taken, and coop_dump and UE4SS.log say
    -- which bone and by how much
    solo.parts.body.engineSkew = { ["Ab-TL-HairB05"] = 3 }
    solo.app.finished:forget(solo.parts.body.SkeletalMesh)
    solo.app.broadcast:refreshLook()
    for _ = 1, 12 do
        n = n + 1
        frame(n, n % 7 < 3)
    end
    eq(solo.app.capture._tracks[0].finished, false, "the body back on its local array")
    local path = os.tmpname()
    truthy(solo.app.dump:write(path))
    local f = assert(io.open(path, "r"))
    local text = f:read("a")
    f:close()
    os.remove(path)
    local why = "bone Ab-TL-HairB05: the drawn pose has it 3.000 cm and 0.00 degrees from the game's (within 0.020 cm"
    truthy(text:find("track 0's drawn pose not taken: " .. why, 1, true), text)
    truthy(solo:logText():find("track 0: the drawn pose does not read back as the game's (" .. why, 1, true),
        solo:logText())
    -- and the ponytail chain is measured though the body goes out from its local array: what it sends
    truthy(text:find("ponytail chain (Ab-TL-HairB01, Ab-TL-HairB05, Ab-TL-HairB09)", 1, true), text)
    local flips, compared = text:match("on the chain: (%d+) of (%d+)")
    truthy(tonumber(compared or "0") > 0, "measured: " .. tostring(compared))
    truthy(tonumber(flips or "0") > 0, "the local array's flip shows: " .. tostring(flips))
end)

test("a look the drawn pose cannot carry alone is copied through the engine, its rig built once", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    local capture = solo.app.capture
    -- no local array found, the drawn pose confirmed, but the hair's skeleton does not read back as the game's
    capture._sourceLocator = { locate = function() return nil end, offset = function() return nil end }
    capture._finished = { offsets = function() return { cs = Fake.SK_CS_OFFSET, index = Fake.SK_READ_INDEX } end,
        poll = function() return nil end,
        prepare = function(_, t) return t == 0 and { -1, 0, 1, 2, 3, 4 } or nil end }
    solo:command("coop_mirror")
    Builder.step({ solo }, 20)
    falsy(capture:direct(), "the engine copies the look")
    local function rigs()
        local n = 0
        for _, step in ipairs(solo.api.beats) do if step == "capture rig SetSkeletalMesh" then n = n + 1 end end
        return n
    end
    local built = rigs()
    truthy(built > 0, "a capture rig was built")
    for _ = 1, 3 do
        solo.app.broadcast:refreshLook()
        Builder.step({ solo }, 2)
    end
    eq(rigs(), built, "kept at every read of the look, not rebuilt")
    truthy(Builder.puppetOf(solo, 0), "the mirror shows")
end)

test("with SendDrawnPose off, or a DLL without it, the pose is read from the parts' local arrays as before", function()
    Builder.defineAssets()
    local off = Builder.client("Off", {}, "F02", { config = { SendDrawnPose = false } })
    off:command("coop_mirror")
    Builder.step({ off }, 40)
    eq(off.app.finished, nil)
    truthy(off.app.capture:direct(), "the local arrays")
    truthy(Builder.puppetOf(off, 0), "the mirror shows")
    local old = Builder.client("Old", {}, "F02", { prepare = function(api) api.SBPose_EncodeFinished = nil end })
    old:command("coop_mirror")
    old.parts.body.drawnPose = Fake.copy(old.parts.body.animPose)
    old.parts.body.drawnPose[6] = { X = 0, Y = -20, Z = -30, tag = "physics" }
    Builder.step({ old }, 40)
    eq(old.app.finished:offsets(), nil, "an older DLL cannot read it")
    truthy(Builder.puppetOf(old, 0), "the mirror still shows")
end)

test("without the parts' own bone array the pose is copied through the engine, as before", function()
    Builder.defineAssets()
    Fake.noSourceArrays = true
    local ok, err = pcall(function()
        local solo = Builder.client("Solo", {}, "F02")
        truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
        Builder.step({ solo }, 40)
        falsy(solo.app.capture:direct(), "the fallback")
        truthy(has(solo.api.beats, "CopyPoseFromSkeletalComponent"), "copied through the capture skeleton")
        truthy(Builder.puppetOf(solo, 0), "the mirror still shows")
    end)
    Fake.noSourceArrays = false
    if not ok then error(err, 0) end
end)

-- 2026-11-29 23:55, 1.2.16: the game crashed inside UE4SS (UE4SS.dll+0xC69CB8) reading LuaMadeSimple's lua_instances,
-- the map every Lua call into UE4SS looks itself up in, while UE4SS's async thread was adding to it: each
-- ExecuteInGameThread makes a new Lua thread on the calling thread (UE4SS 3.0.1 LuaMod.cpp:3055-3080). The mod queued
-- its tick every 16 ms and its frame work every 3 ms that way, from LoopAsync. In play, nothing of the mod's may run
-- on that thread now (fix ledger F-20261130-0014).
test("in play nothing runs on UE4SS's async thread: the game's own per-frame function runs the mod", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
    Builder.step({ solo }, 5) -- the level starts (ClientRestart): the game's per-frame function is found and runs
    local queued, calls, applied = solo.queued, #solo.asyncCalls, solo.api.applied or 0
    solo.api.beats = {}
    Builder.step({ solo }, 200)
    eq(solo.queued - queued, 0, "no ExecuteInGameThread in play")
    eq(#solo.asyncCalls - calls, 0, "no call into UE4SS or SBCoopNet from UE4SS's async thread in play: "
        .. table.concat(solo.asyncCalls, ","))
    eq(#solo.loops, 1, "only the watchdog, which only looks")
    truthy(has(solo.api.beats, "tick"), "the tick still runs")
    truthy(has(solo.api.beats, "pose encode"), "your pose is still sent")
    truthy((solo.api.applied or 0) > applied, "and the copy still takes it")
    truthy(solo.hooks[Fake.EVE_TICK], "from the pawn's ReceiveTick")
    truthy(solo:logText():find("SBCoop runs from the game's own CH_P_EVE_01_Blueprint_C:ReceiveTick, on its game thread",
        1, true), solo:logText())
end)

test("the per-frame functions are found on the player's Blueprint classes, each hooked once, natives skipped", function()
    local FrameHook = require("FrameHook")
    local registered, failing = {}, {}
    local log = { info = function() end, warn = function() end, warnOnce = function() end }
    local function class(full, super)
        return { IsValid = function() return true end, GetFullName = function() return full end,
            GetSuperStruct = function() return super or Fake.invalid end }
    end
    local engine = class("Class /Script/Engine.PlayerCameraManager")
    local base = class("BlueprintGeneratedClass /Game/Art/Base/BP_Base.BP_Base_C", engine)
    local own = class("BlueprintGeneratedClass /Game/Art/Cam/BP_Cam.BP_Cam_C", base)
    local camera = { IsValid = function() return true end, GetClass = function() return own end }
    local function fn(native)
        return { IsValid = function() return true end, GetFunctionFlags = function() return native and 0x400 or 0 end }
    end
    local functions = {
        ["/Game/Art/Cam/BP_Cam.BP_Cam_C:BlueprintUpdateCamera"] = fn(false),
        ["/Game/Art/Base/BP_Base.BP_Base_C:ReceiveTick"] = fn(false),
        ["/Game/Art/Base/BP_Base.BP_Base_C:BlueprintUpdateCamera"] = fn(true), -- native: UE4SS cannot hook it as script
        ["/Script/Engine.PlayerCameraManager:BlueprintUpdateCamera"] = fn(false), -- a base event: never fires, not walked
    }
    local hook = FrameHook.new({
        registerHook = function(path)
            if failing[path] then error("no UFunction") end
            registered[#registered + 1] = path
            return 1, 1
        end,
        clock = function() return 0 end, log = log, objects = function() return { camera = camera } end,
        find = function(path) return functions[path] or Fake.invalid end })
    eq(hook:discover(), 2)
    eq(table.concat(registered, ","), "/Game/Art/Cam/BP_Cam.BP_Cam_C:BlueprintUpdateCamera,"
        .. "/Game/Art/Base/BP_Base.BP_Base_C:ReceiveTick")
    eq(hook:discover(), 2, "found again: not hooked again")
    eq(#registered, 2)
    -- one that cannot be hooked is not tried again either
    functions["/Game/Art/Cam/BP_Cam.BP_Cam_C:ReceiveTick"] = fn(false)
    failing["/Game/Art/Cam/BP_Cam.BP_Cam_C:ReceiveTick"] = true
    eq(hook:discover(), 2)
    failing["/Game/Art/Cam/BP_Cam.BP_Cam_C:ReceiveTick"] = nil
    eq(hook:discover(), 2, "not retried")
    eq(FrameHook.label("/Game/Art/Cam/BP_Cam.BP_Cam_C:BlueprintUpdateCamera"), "BP_Cam_C:BlueprintUpdateCamera")
end)

test("a frame runs once per engine frame, on the game thread, never inside the tick nor inside another frame", function()
    local FrameHook = require("FrameHook")
    local running, frames, frame, onGame = false, 0, 1, true
    local log = { info = function() end, warn = function() end, warnOnce = function() end }
    local hook
    hook = FrameHook.new({ clock = function() return 1000 end, log = log, blocked = function() return running end,
        onGameThread = function() return onGame end, frameOf = function() return frame end })
    hook:attach(function() frames = frames + 1; hook:fire() end) -- a nested call inside the frame
    hook:fire()
    eq(frames, 1, "the nested call did nothing")
    hook:fire()
    eq(frames, 1, "the same engine frame: nothing")
    frame = 2
    running = true
    hook:fire()
    eq(frames, 1, "nothing while the tick runs")
    running = false
    hook:fire()
    eq(frames, 2, "the next call that frame runs it")
    frame = 3
    onGame = false
    hook:fire()
    eq(frames, 2, "nothing off the game thread")
    eq(hook.offThread, 1, "counted")
    eq(hook.counter.n, 2, "two frames ran (what the watchdog watches)")
    -- no RegisterHook at all (an older UE4SS): not registered, never active
    local none = FrameHook.new({ clock = function() return 0 end, log = log })
    falsy(none:start(function() end))
    falsy(none:registered())
    falsy(none:active(0))
end)

test("with none of the game's per-frame functions found, the background tick runs the mod, until one runs", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02", { noFrameFunction = true })
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
    Builder.step({ solo }, 80) -- 1 s without any, then the background tick
    truthy(solo:logText():find("none of this game's per-frame functions was found", 1, true), solo:logText())
    solo.api.beats = {}
    Builder.step({ solo }, 5)
    truthy(has(solo.api.beats, "tick"), "ticks run, from the background")
    truthy(has(solo.api.beats, "pose encode"), "and the tick does the pose work")
    truthy(Builder.puppetOf(solo, 0) and Builder.puppetOf(solo, 0):alive(), "the mirror shows")
    eq(#solo.loops, 2, "the watchdog and the fast background tick")
    -- the function appears (a later level loads it): at that level start it is hooked, and the background tick stops
    solo.noFrameFunction = false
    solo:moveTo("F03")
    Builder.step({ solo }, 5)
    truthy(solo.hooks[Fake.EVE_TICK], "found at that level start")
    eq(#solo.loops, 1, "the fast background tick stopped; the watchdog only looks")
    local queued = solo.queued
    Builder.step({ solo }, 20)
    eq(solo.queued, queued, "nothing queued from then on")
end)

test("when the game's function stops while connected (a long cutscene), the watchdog ticks once a second", function()
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local solo = Builder.client("Solo", relays, "F02")
    solo:command("connect 10.0.0.5")
    Builder.step({ solo }, 10)
    local fire = solo.hooks[Fake.EVE_TICK]
    solo.hooks[Fake.EVE_TICK] = nil -- the pawn stops ticking
    solo.api.beats = {}
    Builder.step({ solo }, 62) -- 1 s: still nothing
    falsy(has(solo.api.beats, "tick"), "not before a second without a frame")
    Builder.step({ solo }, 130) -- 2 s more: about 2 ticks (1.2.25: once a second)
    local ticks = 0
    for _, step in ipairs(solo.api.beats) do if step == "tick" then ticks = ticks + 1 end end
    truthy(ticks >= 1 and ticks <= 3, "once a second: " .. ticks)
    solo.hooks[Fake.EVE_TICK] = fire -- it ticks again
    Builder.step({ solo }, 20) -- the watchdog sees it at its next look
    local queued = solo.queued
    Builder.step({ solo }, 40)
    eq(solo.queued, queued, "nothing queued once the game's function runs again")
end)

-- review wf_86d68578-ec5: at the end of a long load the player lookup can be waiting out its backoff when ClientRestart
-- comes; the hook's own arguments name the restarting controller and its pawn.
test("a level start finds the game's function from ClientRestart's own controller, whatever the player lookup says", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02", { noFrameFunction = true })
    Builder.step({ solo }, 3)
    eq(#solo.app.frames:paths(), 0)
    solo.noFrameFunction = false
    solo.app.players.controller = function() return nil end -- in its backoff
    solo.app.players.pawn = function() return nil end
    solo:moveTo("F03")
    Builder.step({ solo }, 3)
    truthy(solo.hooks[Fake.EVE_TICK], "hooked from the restarting controller's pawn")
end)

test("the background tick never queues the next one while it runs, nor during a level start", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02", { noFrameFunction = true })
    Builder.step({ solo }, 10) -- the fast background tick runs
    local tick = solo.app.session.tick
    local during = 0
    solo.app.session.tick = function(...)
        local before = solo.queued
        for _, loop in ipairs(solo.loops) do loop() end -- the async loops look while the tick runs
        during = during + (solo.queued - before)
        return tick(...)
    end
    Builder.step({ solo }, 5)
    eq(during, 0, "no ExecuteInGameThread while the queued tick runs")
    solo.app.session.tick = tick
    -- during a level start's discovery
    local counter = solo.app.frames.counter
    counter.restarting = true
    local before = solo.queued
    for _ = 1, 3 do for _, loop in ipairs(solo.loops) do loop() end end
    eq(solo.queued, before, "nothing queued while ClientRestart's discovery runs")
    counter.restarting = false
end)

test("a tick that takes a while still runs every frame at 60 a second", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    Builder.step({ solo }, 5)
    local tick = solo.app.session.tick
    local ran = 0
    solo.app.session.tick = function(...)
        ran = ran + 1
        FakeNet.clock = FakeNet.clock + 2 -- 2 ms of work
        return tick(...)
    end
    for _ = 1, 20 do
        FakeNet.clock = FakeNet.clock + 15 -- a 16.7 ms frame: 15 between ticks and 2 in it
        solo:tick()
    end
    solo.app.session.tick = tick
    -- frames start 17 ms apart (the first 15 ms after the last normal one): every one but the first ticks; paced
    -- from when each tick ended, only every other one would
    eq(ran, 19, "paced from each frame's start, not from when the last tick ended")
end)

test("with GameThreadHooks off nothing is hooked and the background tick runs from the start", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02", { config = { GameThreadHooks = false } })
    eq(solo.hooks[require("FrameHook").RESTART], nil, "no ClientRestart hook")
    solo.api.beats = {}
    Builder.step({ solo }, 1)
    truthy(has(solo.api.beats, "tick"), "the first background tick runs at once")
end)

-- 1.2.15: the operator, "they still don't appear fully smooth": copies moved once per mod tick (at most 60 a second, at
-- uneven moments). They move once per rendered frame (1.2.17: from the game's own per-frame function).
test("other players move and your pose goes out once per rendered frame", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
    Builder.step({ solo }, 80) -- 80 frames of 16 ms
    near(solo.app.frames:rate(), 62.5, 2, "frames per second seen")
    truthy(solo.app.frames:active(FakeNet.clock), "frames drive the pose work")
    truthy(Builder.puppetOf(solo, 0) and Builder.puppetOf(solo, 0):alive(), "the mirror shows")
    -- the game's functions run several times in one engine frame: the work runs once
    local before = solo.app.frames.counter.n
    for _ = 1, 3 do solo:frame() end
    eq(solo.app.frames.counter.n, before, "the frame counter did not move: no extra frame work")
    -- a game without GetFrameCount: the world's real time paces it
    solo.kismet.GetFrameCount = nil
    Fake.realTime = 10
    FakeNet.clock = FakeNet.clock + 16
    solo:frame()
    local at = solo.app.frames.counter.n
    for _ = 1, 3 do solo:frame() end
    eq(solo.app.frames.counter.n, at, "the world's time did not move: no frame")
    Fake.realTime = 10.016
    solo:frame()
    eq(solo.app.frames.counter.n, at + 1, "it moved: one frame")
    Fake.realTime = nil
end)

test("a puppet build beats before each engine call, and so do its updates and the pose capture", function()
    local a, b = connected()
    Fake.remove(Builder.PATTERN) -- B's install lacks one texture of A's dress: B loads it (and fails)
    connect(a, b)
    local puppet = Builder.puppetOf(b, 1)
    truthy(puppet and puppet:alive(), "B shows a puppet of A")
    local beats = b.api.beats
    for _, step in ipairs({ "puppet build", "SpawnActor", "AddComponentByClass", "SetSkeletalMesh", "attach",
        "SetPhysicsAsset", "SetMasterPoseComponent", "SetStaticMesh", "CreateDynamicMaterialInstance",
        "material parameters", "visibility", "LoadAsset T_Pattern", "move actor", "pose apply", "SetBoneLocationByName",
        "pose array probe", "appearance signature", "appearance read", "source pose array probe", "pose encode" }) do
        truthy(has(beats, step), "B beat " .. step)
    end
    local ok, missing = inOrder(beats, { "puppet build", "SpawnActor", "AddComponentByClass", "SetSkeletalMesh" })
    truthy(ok, "spawn, then components, then meshes; missing " .. tostring(missing))
    for _, step in ipairs(beats) do
        truthy(type(step) == "string" and #step > 0 and #step <= 63, "a short text: " .. tostring(step))
    end

    -- an appearance change that keeps the parts (A draws her sword) updates the puppet in place
    a.parts.sword.visible = true
    b.api.beats = {}
    Builder.step({ a, b }, 40)
    truthy(has(b.api.beats, "puppet update"), "B beat its update")
    eq(Builder.puppetOf(b, 1), puppet, "the same puppet")

    -- A leaves: B takes the puppet down
    b.api.beats = {}
    a:command("coop_disconnect")
    Builder.step({ a, b }, 5)
    truthy(has(b.api.beats, "destroy actor"), "B beat the destroy")
    falsy(puppet:alive(), "the puppet is gone")
end)

test("a LoadAsset beats the asset's short name first; an asset that is already loaded does not", function()
    local beats = {}
    local o = UObjects.new({ FName = Fake.FName, EFindName = Fake.EFindName, StaticFindObject = Fake.StaticFindObject,
        LoadAsset = Fake.LoadAsset, beat = function(step) beats[#beats + 1] = step end })
    Fake.texture("/Game/T/T_Here.T_Here")
    truthy(o:asset("/Game/T/T_Here.T_Here", "Texture"))
    eq(#beats, 0, "found without loading: no beat")
    eq(o:asset("/Game/Missing/Dir/SK_Gone.SK_Gone", "SkeletalMesh"), nil)
    eq(table.concat(beats, ","), "LoadAsset SK_Gone")
    local budget = o:loadBudget(0)
    eq(o:asset("/Game/Missing/SK_Never.SK_Never", "SkeletalMesh", budget), nil)
    eq(#beats, 1, "no load, no beat")
    local plain = UObjects.new({ FName = Fake.FName, StaticFindObject = Fake.StaticFindObject, LoadAsset = Fake.LoadAsset })
    eq(plain:asset("/Game/Missing/SK_Gone.SK_Gone", "SkeletalMesh"), nil, "without a beat it loads as before")
end)

test("a DLL without the freeze recorder plays the same and beats nothing", function()
    local old = function(api) api.makeNoFreeze() end
    local a, b = connected({ prepare = old })
    connect(a, b)
    local puppet = Builder.puppetOf(b, 1)
    truthy(puppet and puppet:alive(), "B shows a puppet of A")
    truthy(Builder.puppetOf(a, 2), "and A shows B")
    truthy((b.api.applied or 0) > 0, "poses reach the puppet")
    for _, c in ipairs({ a, b }) do
        eq(#c.api.freezeWatches, 0, c.name .. ": no watch")
        eq(#c.api.beats, 0, c.name .. ": no beat")
        falsy(c:logText():find("tick failed", 1, true), c:logText())
        falsy(c:logText():find("freeze recorder", 1, true), "nothing said about a recorder it does not have")
    end
end)

-- 1.2.25 (launch crash F-20261201-0018): alone (not connected, not hosting), the watchdog never queues a tick, so the
-- mod's ExecuteInGameThread never meets the hook registrations of a level start.
test("alone, a stop of the game's function queues no background tick at all", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    Builder.step({ solo }, 10)
    solo.hooks[Fake.EVE_TICK] = nil -- a loading screen
    local queued = solo.queued
    Builder.step({ solo }, 300) -- 5 s
    eq(solo.queued, queued, "nothing queued from UE4SS's async thread")
end)
