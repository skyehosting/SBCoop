-- 1.2.28 hitch pass: tests for the copies group (each test fails against 1.2.27 and passes with the fix).
-- Item 0: a build says where its time went (measurement only). Item 13: bone names are read once per mesh asset.
-- A golden trace (taken from the 1.2.27 code) proves a build still does and hands over exactly the same.
local Fake = require("fake_ue")
local UObjects = require("UObjects")
local ComponentFactory = require("ComponentFactory")
local Puppet = require("Puppet")
local RemotePlayers = require("RemotePlayers")

local ROOT = "/Game/PerfCopies/"
local function path(name) return ROOT .. name .. "." .. name end

-- The fake component class, to count the engine calls a build makes (restored after each test by `counting`).
local probeWorld = Fake.world("PerfCopiesProbe")
local Component = getmetatable(Fake.component("PoseableMeshComponent", Fake.actor(probeWorld)))

local function counting(names, fn)
    local counts, saved = {}, {}
    for _, name in ipairs(names) do
        counts[name] = 0
        saved[name] = Component[name]
        Component[name] = function(...)
            counts[name] = counts[name] + 1
            return saved[name](...)
        end
    end
    local ok, err = pcall(fn, counts)
    for name, f in pairs(saved) do Component[name] = f end
    if not ok then error(err, 0) end
    return counts
end

local function bones(prefix, n)
    local out = {}
    for i = 1, n do out[i] = prefix .. i end
    return out
end

-- A Puppet wired to the fake engine: what it hands the DLL (setRemap) and logs is recorded.
-- `hidden`: asset paths StaticFindObject does not find until LoadAsset loaded them (a synchronous load).
local function setup(opts)
    opts = opts or {}
    local s = { beats = {}, remaps = {}, lines = {}, loads = {}, loaded = {} }
    local function beat(step) s.beats[#s.beats + 1] = step end
    local function line(fmt, ...) s.lines[#s.lines + 1] = string.format(fmt, ...) end
    s.log = { info = function(_, fmt, ...) line(fmt, ...) end, warn = function(_, fmt, ...) line(fmt, ...) end,
        warnOnce = function(_, _, fmt, ...) line(fmt, ...) end }
    local hidden = opts.hidden or {}
    local function find(p)
        if hidden[p] and not s.loaded[p] then return Fake.invalid end
        return Fake.StaticFindObject(p)
    end
    local function load(p)
        s.loads[#s.loads + 1] = p
        s.loaded[p] = true
        if opts.onLoad then opts.onLoad(p) end
        return Fake.LoadAsset(p)
    end
    s.objects = UObjects.new({ FName = Fake.FName, EFindName = Fake.EFindName, StaticFindObject = find,
        LoadAsset = load, beat = beat, objectPrint = Fake.printOf })
    s.factory = ComponentFactory.new(s.objects, s.log, beat)
    s.native = {
        setRemap = function(_, id, t, remap)
            s.remaps[#s.remaps + 1] = { id = id, t = t, remap = remap and table.concat(remap, ",") or "nil" }
            return true
        end,
        applyDelayed = function() return false end,
        decode = function() end,
        forget = function() end,
    }
    s.locator = { locate = function() if opts.onLocate then opts.onLocate() end end, offset = function() return nil end }
    s.deps = { objects = s.objects, native = s.native, locator = s.locator, factory = s.factory, log = s.log,
        config = { ReplayedParts = { "/Weapon/" }, TeleportDistance = 800 }, beat = beat }
    s.world = Fake.world("PerfCopies")
    function s.puppet(id) return Puppet.new(id or 1, "Eve" .. (id or 1), s.deps) end
    return s
end

local function bodyDoc(meshPath, streamed)
    return {
        tracks = { [0] = { mesh = meshPath, bones = streamed } },
        components = { { kind = "SK", mesh = meshPath, follow = 0, parent = -1, socket = "", materials = {},
            visible = true, shadow = true, physics = "" } },
    }
end

local AT = { location = { X = 1, Y = 2, Z = 3 }, rotation = { X = 0, Y = 0, Z = 0, W = 1 }, scale = { X = 1, Y = 1, Z = 1 } }

-- ---- item 13: bone names once per mesh asset ----------------------------------------------------

test("13: a rebuild on the same skeleton reads no bone names through the engine", function()
    local s = setup()
    local names = bones("same_", 300)
    Fake.skeletalMesh(path("SK_Same"), names, {})
    local doc = bodyDoc(path("SK_Same"), names)
    local puppet = s.puppet()
    truthy(puppet:build(s.world, doc, AT, nil), "first build")
    local counts = counting({ "GetBoneName", "GetBoneIndex" }, function()
        truthy(puppet:build(s.world, doc, AT, nil), "rebuild")
    end)
    eq(counts.GetBoneName, 1, "only the root bone's name (kept as the FName the pose write uses)")
    eq(counts.GetBoneIndex, 0, "no remap")
    -- another copy in the same outfit (or this one after a level change: a new Puppet) reads none either
    counts = counting({ "GetBoneName" }, function()
        truthy(s.puppet(2):build(s.world, doc, AT, nil), "another copy")
    end)
    eq(counts.GetBoneName, 1, "another copy, same mesh")
    for _, r in ipairs(s.remaps) do eq(r.remap, "nil", "bone i is bone i: no remap") end
end)

test("13: a remapped rebuild makes no GetBoneIndex call for a matched bone, and hands over the same remap", function()
    local s = setup()
    local localBones = bones("b_", 300)
    Fake.skeletalMesh(path("SK_Remap"), localBones, {})
    -- the stream: another order, two bones this skeleton lacks, one that differs only in case (the engine decides it)
    local streamed = {}
    for i = 300, 1, -1 do streamed[#streamed + 1] = "b_" .. i end
    streamed[10] = "missing_a"
    streamed[20] = "B_5"
    streamed[#streamed + 1] = "missing_b"
    local doc = bodyDoc(path("SK_Remap"), streamed)
    local expected = {}
    for i, name in ipairs(streamed) do
        local index = -1
        for j, b in ipairs(localBones) do if b == name then index = j - 1 break end end
        expected[i] = index
    end
    local puppet = s.puppet()
    truthy(puppet:build(s.world, doc, AT, nil), "first build")
    local counts = counting({ "GetBoneName", "GetBoneIndex" }, function()
        truthy(puppet:build(s.world, doc, AT, nil), "rebuild")
    end)
    eq(#s.remaps, 2)
    eq(s.remaps[1].remap, table.concat(expected, ","), "first build: the engine's remap")
    eq(s.remaps[2].remap, s.remaps[1].remap, "rebuild: the same remap")
    eq(counts.GetBoneIndex, 3, "only the three names the skeleton has no exact match for ask the engine")
    eq(counts.GetBoneName, 1, "only the root bone")
    -- the unmatched bones are named as before (logged once: the same text)
    local unmatched = 0
    for _, l in ipairs(s.lines) do if l:find("have no match on SK_Remap", 1, true) then unmatched = unmatched + 1 end end
    eq(unmatched, 1, "one unmatched-bones line, the same text both builds")
end)

test("13: the fallback body is cached by its own asset path", function()
    local s = setup()
    local localBones = bones("fb_", 120)
    local fallback = Fake.skeletalMesh(path("SK_Fallback"), localBones, {})
    local streamed = bones("fb_", 100)
    streamed[#streamed + 1] = "mod_only"
    local doc = bodyDoc(path("SK_NotInstalled"), streamed) -- their body is not in this install
    local puppet = s.puppet()
    truthy(puppet:build(s.world, doc, AT, fallback), "first build")
    local counts = counting({ "GetBoneName", "GetBoneIndex" }, function()
        truthy(puppet:build(s.world, doc, AT, fallback), "rebuild")
    end)
    eq(s.remaps[2].remap, s.remaps[1].remap, "the same remap")
    eq(select(2, s.remaps[1].remap:gsub("%-1", "")), 1, "one bone unmatched")
    eq(counts.GetBoneIndex, 1, "only the unmatched bone asks the engine")
    eq(counts.GetBoneName, 1, "only the root bone")
end)

test("13: a cached name list is used only for a mesh with the same bone count", function()
    local s = setup()
    Fake.skeletalMesh(path("SK_Grown"), bones("g_", 50), {})
    local puppet = s.puppet()
    truthy(puppet:build(s.world, bodyDoc(path("SK_Grown"), bones("g_", 50)), AT, nil))
    Fake.skeletalMesh(path("SK_Grown"), bones("g_", 60), {}) -- (cannot happen in the game: a test's own check)
    truthy(puppet:build(s.world, bodyDoc(path("SK_Grown"), bones("g_", 60)), AT, nil))
    eq(s.remaps[2].remap, "nil", "the 60 names were read again: the same skeleton, no remap")
end)

-- ---- item 0: where a build's time goes ----------------------------------------------------------

test("0: the build log line names the three slowest steps of the build", function()
    local fakeNow = 0
    local realClock = os.clock
    os.clock = function() return fakeNow end
    local ok, err = pcall(function()
        local hair = path("SK_SlowHair")
        local anim = ROOT .. "ABP_SlowHair.ABP_SlowHair_C"
        Fake.skeletalMesh(path("SK_TimedBody"), bones("t_", 10), {})
        Fake.skeletalMesh(hair, { "h_1", "h_2" }, {})
        Fake.animClass(anim)
        local s = setup({ hidden = { [hair] = true },
            onLoad = function(p) if p == hair then fakeNow = fakeNow + 0.120 end end,
            onLocate = function() fakeNow = fakeNow + 0.030 end })
        local saved = Component.SetAnimClass
        Component.SetAnimClass = function(...) fakeNow = fakeNow + 0.050 return saved(...) end
        local doc = bodyDoc(path("SK_TimedBody"), bones("t_", 10))
        doc.components[2] = { kind = "SK", mesh = hair, follow = -1, parent = -1, socket = "head", materials = {},
            visible = true, shadow = true, physics = "", animClass = anim }
        local remotes = RemotePlayers.new(s.native, s.log, function(id, name) return Puppet.new(id, name, s.deps) end)
        remotes:onJoin(7, "Eve7")
        local p = remotes._peers[7]
        p.doc, p.docDirty = doc, true
        p.lastPose = { seq = 1, location = AT.location, rotation = AT.rotation, scale = AT.scale }
        local okTick, errTick = pcall(remotes.tick, remotes, 1000, s.world, nil, false, false, nil)
        Component.SetAnimClass = saved
        if not okTick then error(errTick, 0) end
        local built
        for _, l in ipairs(s.lines) do if l:find("copy built in", 1, true) then built = l end end
        truthy(built, "the build was logged")
        eq(built, "Eve7: copy built in 200 ms (1 build(s) so far; first look; slowest: LoadAsset SK_SlowHair 120.0 ms, "
            .. "SetAnimClass 50.0 ms, pose array probe 30.0 ms)", "the log line")
    end)
    os.clock = realClock
    if not ok then error(err, 0) end
end)

-- ---- byte-identical: what a build does and hands over is the 1.2.27 build's ---------------------

local function indexOf(list, item)
    for i, x in ipairs(list) do if x == item then return i end end
    return "-"
end

local function v3(t, a, b, c) return t and string.format("%.2f,%.2f,%.2f", t[a] or 0, t[b] or 0, t[c] or 0) or "-" end

-- Everything a build leaves on the engine side and hands the DLL, as text.
local function trace(s, actor)
    local out = { "beats " .. table.concat(s.beats, ">"), "loads " .. table.concat(s.loads, ","),
        "location " .. v3(actor.location, "X", "Y", "Z") .. " rotation " .. v3(actor.rotation, "Pitch", "Yaw", "Roll") }
    for _, r in ipairs(s.remaps) do out[#out + 1] = string.format("remap %d/%d %s", r.id, r.t, r.remap) end
    local comps = actor.components
    for i, c in ipairs(comps) do
        local mats = {}
        for slot, m in ipairs(c.materials or {}) do
            local parent = rawget(m, "Parent")
            local params = {}
            for k, v in pairs(rawget(m, "_scalars") or {}) do params[#params + 1] = k .. "=" .. tostring(v) end
            for k, v in pairs(rawget(m, "_vectors") or {}) do params[#params + 1] = k .. "=" .. v3(v, "R", "G", "B") end
            for k, v in pairs(rawget(m, "_textures") or {}) do params[#params + 1] = k .. "=" .. rawget(v, "_path") end
            table.sort(params)
            mats[#mats + 1] = slot .. ":" .. (parent and ("MID(" .. rawget(parent, "_path") .. ")") or rawget(m, "_path"))
                .. "[" .. table.concat(params, ";") .. "]"
        end
        local slots = {}
        for slot in pairs(c.hiddenSlots or {}) do slots[#slots + 1] = tostring(slot) end
        table.sort(slots)
        local calls = {}
        for _, call in ipairs(c.calls or {}) do calls[#calls + 1] = tostring(call[1]) end
        local lc = c.LightingChannels
        out[#out + 1] = table.concat({
            "c" .. i, c._class.short,
            "mesh=" .. tostring(c.SkeletalMesh and rawget(c.SkeletalMesh, "_path") or c.StaticMesh and rawget(c.StaticMesh, "_path")),
            "parent=" .. indexOf(comps, c.attachParent), "socket=" .. tostring(c.socket),
            "master=" .. indexOf(comps, c.MasterPoseComponent),
            "anim=" .. tostring(c.AnimClass and rawget(c.AnimClass, "_path")),
            "physics=" .. tostring(c.physics and rawget(c.physics, "_path")),
            "visible=" .. tostring(c.visible), "hiddenInGame=" .. tostring(c.bHiddenInGame), "shadow=" .. tostring(c.CastShadow),
            "rel=" .. v3(c.relLocation, "X", "Y", "Z") .. "/" .. v3(c.relRotation, "Pitch", "Yaw", "Roll"),
            "scale=" .. v3(c.relScale, "X", "Y", "Z"),
            "light=" .. tostring(lc.bChannel0) .. tostring(lc.bChannel1) .. tostring(lc.bChannel2),
            "depth=" .. tostring(c.bRenderCustomDepth) .. "/" .. tostring(c.CustomDepthStencilValue),
            "cloth=" .. tostring(c.bDisableClothSimulation), "hiddenSlots=" .. table.concat(slots, ","),
            "mats=" .. table.concat(mats, " "), "calls=" .. table.concat(calls, ","),
        }, " ")
    end
    return table.concat(out, "\n")
end

local function goldenDoc()
    local P = ROOT .. "G/"
    local body, modBody = P .. "SK_GBody.SK_GBody", P .. "SK_GModBody.SK_GModBody"
    local hair, sword, earring = P .. "SK_GHair.SK_GHair", "/Game/Art/Weapon/SK_GSword.SK_GSword", P .. "SM_GEar.SM_GEar"
    local skin, dress, tex = P .. "MI_GSkin.MI_GSkin", P .. "MI_GDress.MI_GDress", P .. "T_GPat.T_GPat"
    local anim, pa = P .. "ABP_GHair.ABP_GHair_C", P .. "PA_GHair.PA_GHair"
    Fake.material(skin)
    Fake.material(dress)
    Fake.texture(tex)
    Fake.animClass(anim)
    Fake.physicsAsset(pa)
    Fake.skeletalMesh(body, { "root", "pelvis", "spine", "head", "hand_r" }, { Fake.assets[skin], Fake.assets[dress] })
    Fake.skeletalMesh(modBody, { "root", "pelvis", "spine", "head", "hand_r", "skirt_1" }, {})
    Fake.skeletalMesh(hair, { "h_root", "h_1", "h_2" }, {})
    Fake.skeletalMesh(sword, { "Root", "Blade" }, {})
    Fake.staticMesh(earring, {})
    local function mat(p, dynamic)
        return { path = p, dynamic = dynamic, scalars = dynamic and { { name = "Gloss", value = 0.5 } } or {},
            vectors = dynamic and { { name = "Tint", R = 1, G = 0.5, B = 0.25, A = 1 } } or {},
            textures = dynamic and { { name = "Pattern", path = tex } } or {} }
    end
    local doc = {
        tracks = {
            -- the stock body sent for a mod body's bones: remapped by name (skirt_1 has no match; HEAD only by case)
            [0] = { mesh = body, bones = { "root", "pelvis", "spine", "HEAD", "hand_r", "skirt_1" } },
            [1] = { mesh = hair, bones = { "h_root", "h_1", "h_2" } },
            [2] = { mesh = sword, bones = { "Root", "Blade" } },
        },
        components = {
            { kind = "SK", mesh = body, follow = 0, parent = -1, socket = "", materials = { [0] = mat(skin, false), [1] = mat(dress, true) },
                visible = true, shadow = true, physics = "",
                render = { channels = { true, true, false }, customDepth = true, stencil = 10 }, hiddenSections = { 1 } },
            { kind = "SK", mesh = hair, follow = 1, parent = 1, socket = "head", location = { X = 1, Y = 2, Z = 3 },
                rotation = { Pitch = 0, Yaw = 90, Roll = 0 }, scale = { X = 1, Y = 1, Z = 1 }, materials = {},
                visible = true, shadow = false, physics = pa, clothOff = true },
            { kind = "SK", mesh = hair, follow = -1, parent = 1, socket = "head", materials = {}, visible = true,
                shadow = true, physics = "", animClass = anim },
            { kind = "SK", mesh = sword, follow = 2, parent = 1, socket = "hand_r", materials = {}, visible = false,
                shadow = true, physics = "" },
            { kind = "SM", mesh = earring, follow = -1, parent = 1, socket = "head", location = { X = 0, Y = 1, Z = 0 },
                materials = {}, visible = true, shadow = true, physics = "" },
        },
    }
    return doc, { [hair] = true, [anim] = true, [tex] = true }
end

-- 1.2.27's trace of the build below (two builds: the first look, then a rebuild of the same doc), taken before any
-- 1.2.28 change. Only the time a build takes may differ.
local GOLDEN = [==[
beats SpawnActor>AddComponentByClass>SetSkeletalMesh>LoadAsset SK_GHair>AddComponentByClass>SetSkeletalMesh>attach>AddComponentByClass>SetSkeletalMesh>attach>AddComponentByClass>SetSkeletalMesh>attach>SetMasterPoseComponent>AddComponentByClass>SetSkeletalMesh>SetPhysicsAsset>attach>SetMasterPoseComponent>AddComponentByClass>SetSkeletalMesh>LoadAsset ABP_GHair>attach>SetAnimClass>AddComponentByClass>SetSkeletalMesh>attach>SetMasterPoseComponent>AddComponentByClass>SetStaticMesh>attach>SetMaterial>CreateDynamicMaterialInstance>material parameters>LoadAsset T_GPat>lighting channels>ShowMaterialSection>cloth simulation>visibility>move actor
loads /Game/PerfCopies/G/SK_GHair.SK_GHair,/Game/PerfCopies/G/ABP_GHair.ABP_GHair_C,/Game/PerfCopies/G/T_GPat.T_GPat
location 1.00,2.00,3.00 rotation 0.00,0.00,0.00
remap 3/0 0,1,2,-1,4,-1
remap 3/1 nil
remap 3/2 nil
c1 PoseableMeshComponent mesh=/Game/PerfCopies/G/SK_GBody.SK_GBody parent=- socket=nil master=- anim=nil physics=nil visible=true hiddenInGame=nil shadow=false rel=-/- scale=1.00,1.00,1.00 light=truefalsefalse depth=false/0 cloth=false hiddenSlots= mats=1:/Game/PerfCopies/G/MI_GSkin.MI_GSkin[] 2:/Game/PerfCopies/G/MI_GDress.MI_GDress[] calls=
c2 PoseableMeshComponent mesh=/Game/PerfCopies/G/SK_GHair.SK_GHair parent=1 socket=head master=- anim=nil physics=nil visible=true hiddenInGame=nil shadow=false rel=1.00,2.00,3.00/0.00,90.00,0.00 scale=1.00,1.00,1.00 light=truefalsefalse depth=false/0 cloth=false hiddenSlots= mats= calls=
c3 PoseableMeshComponent mesh=/Game/Art/Weapon/SK_GSword.SK_GSword parent=1 socket=hand_r master=- anim=nil physics=nil visible=true hiddenInGame=nil shadow=false rel=0.00,0.00,0.00/0.00,0.00,0.00 scale=1.00,1.00,1.00 light=truefalsefalse depth=false/0 cloth=false hiddenSlots= mats= calls=
c4 SkeletalMeshComponent mesh=/Game/PerfCopies/G/SK_GBody.SK_GBody parent=1 socket=None master=1 anim=nil physics=nil visible=true hiddenInGame=nil shadow=true rel=0.00,0.00,0.00/0.00,0.00,0.00 scale=1.00,1.00,1.00 light=truetruefalse depth=true/10 cloth=false hiddenSlots=1 mats=1:/Game/PerfCopies/G/MI_GSkin.MI_GSkin[] 2:MID(/Game/PerfCopies/G/MI_GDress.MI_GDress)[Gloss=0.5;Pattern=/Game/PerfCopies/G/T_GPat.T_GPat;Tint=1.00,0.50,0.25] calls=SetLightingChannels,ShowMaterialSection
c5 SkeletalMeshComponent mesh=/Game/PerfCopies/G/SK_GHair.SK_GHair parent=2 socket=None master=2 anim=nil physics=/Game/PerfCopies/G/PA_GHair.PA_GHair visible=true hiddenInGame=nil shadow=false rel=0.00,0.00,0.00/0.00,0.00,0.00 scale=1.00,1.00,1.00 light=truefalsefalse depth=false/0 cloth=true hiddenSlots= mats= calls=
c6 SkeletalMeshComponent mesh=/Game/PerfCopies/G/SK_GHair.SK_GHair parent=1 socket=head master=- anim=/Game/PerfCopies/G/ABP_GHair.ABP_GHair_C physics=nil visible=true hiddenInGame=nil shadow=true rel=0.00,0.00,0.00/0.00,0.00,0.00 scale=1.00,1.00,1.00 light=truefalsefalse depth=false/0 cloth=false hiddenSlots= mats= calls=SetAnimClass
c7 SkeletalMeshComponent mesh=/Game/Art/Weapon/SK_GSword.SK_GSword parent=3 socket=None master=3 anim=nil physics=nil visible=false hiddenInGame=nil shadow=true rel=0.00,0.00,0.00/0.00,0.00,0.00 scale=1.00,1.00,1.00 light=truefalsefalse depth=false/0 cloth=false hiddenSlots= mats= calls=
c8 StaticMeshComponent mesh=/Game/PerfCopies/G/SM_GEar.SM_GEar parent=4 socket=head master=- anim=nil physics=nil visible=true hiddenInGame=nil shadow=true rel=0.00,1.00,0.00/0.00,0.00,0.00 scale=1.00,1.00,1.00 light=truefalsefalse depth=false/0 cloth=false hiddenSlots= mats= calls=
--- rebuild
beats destroy actor>SpawnActor>AddComponentByClass>SetSkeletalMesh>AddComponentByClass>SetSkeletalMesh>attach>AddComponentByClass>SetSkeletalMesh>attach>AddComponentByClass>SetSkeletalMesh>attach>SetMasterPoseComponent>AddComponentByClass>SetSkeletalMesh>SetPhysicsAsset>attach>SetMasterPoseComponent>AddComponentByClass>SetSkeletalMesh>attach>SetAnimClass>AddComponentByClass>SetSkeletalMesh>attach>SetMasterPoseComponent>AddComponentByClass>SetStaticMesh>attach>SetMaterial>CreateDynamicMaterialInstance>material parameters>lighting channels>ShowMaterialSection>cloth simulation>visibility>move actor
loads /Game/PerfCopies/G/SK_GHair.SK_GHair,/Game/PerfCopies/G/ABP_GHair.ABP_GHair_C,/Game/PerfCopies/G/T_GPat.T_GPat
location 1.00,2.00,3.00 rotation 0.00,0.00,0.00
remap 3/0 0,1,2,-1,4,-1
remap 3/1 nil
remap 3/2 nil
c1 PoseableMeshComponent mesh=/Game/PerfCopies/G/SK_GBody.SK_GBody parent=- socket=nil master=- anim=nil physics=nil visible=true hiddenInGame=nil shadow=false rel=-/- scale=1.00,1.00,1.00 light=truefalsefalse depth=false/0 cloth=false hiddenSlots= mats=1:/Game/PerfCopies/G/MI_GSkin.MI_GSkin[] 2:/Game/PerfCopies/G/MI_GDress.MI_GDress[] calls=
c2 PoseableMeshComponent mesh=/Game/PerfCopies/G/SK_GHair.SK_GHair parent=1 socket=head master=- anim=nil physics=nil visible=true hiddenInGame=nil shadow=false rel=1.00,2.00,3.00/0.00,90.00,0.00 scale=1.00,1.00,1.00 light=truefalsefalse depth=false/0 cloth=false hiddenSlots= mats= calls=
c3 PoseableMeshComponent mesh=/Game/Art/Weapon/SK_GSword.SK_GSword parent=1 socket=hand_r master=- anim=nil physics=nil visible=true hiddenInGame=nil shadow=false rel=0.00,0.00,0.00/0.00,0.00,0.00 scale=1.00,1.00,1.00 light=truefalsefalse depth=false/0 cloth=false hiddenSlots= mats= calls=
c4 SkeletalMeshComponent mesh=/Game/PerfCopies/G/SK_GBody.SK_GBody parent=1 socket=None master=1 anim=nil physics=nil visible=true hiddenInGame=nil shadow=true rel=0.00,0.00,0.00/0.00,0.00,0.00 scale=1.00,1.00,1.00 light=truetruefalse depth=true/10 cloth=false hiddenSlots=1 mats=1:/Game/PerfCopies/G/MI_GSkin.MI_GSkin[] 2:MID(/Game/PerfCopies/G/MI_GDress.MI_GDress)[Gloss=0.5;Pattern=/Game/PerfCopies/G/T_GPat.T_GPat;Tint=1.00,0.50,0.25] calls=SetLightingChannels,ShowMaterialSection
c5 SkeletalMeshComponent mesh=/Game/PerfCopies/G/SK_GHair.SK_GHair parent=2 socket=None master=2 anim=nil physics=/Game/PerfCopies/G/PA_GHair.PA_GHair visible=true hiddenInGame=nil shadow=false rel=0.00,0.00,0.00/0.00,0.00,0.00 scale=1.00,1.00,1.00 light=truefalsefalse depth=false/0 cloth=true hiddenSlots= mats= calls=
c6 SkeletalMeshComponent mesh=/Game/PerfCopies/G/SK_GHair.SK_GHair parent=1 socket=head master=- anim=/Game/PerfCopies/G/ABP_GHair.ABP_GHair_C physics=nil visible=true hiddenInGame=nil shadow=true rel=0.00,0.00,0.00/0.00,0.00,0.00 scale=1.00,1.00,1.00 light=truefalsefalse depth=false/0 cloth=false hiddenSlots= mats= calls=SetAnimClass
c7 SkeletalMeshComponent mesh=/Game/Art/Weapon/SK_GSword.SK_GSword parent=3 socket=None master=3 anim=nil physics=nil visible=false hiddenInGame=nil shadow=true rel=0.00,0.00,0.00/0.00,0.00,0.00 scale=1.00,1.00,1.00 light=truefalsefalse depth=false/0 cloth=false hiddenSlots= mats= calls=
c8 StaticMeshComponent mesh=/Game/PerfCopies/G/SM_GEar.SM_GEar parent=4 socket=head master=- anim=nil physics=nil visible=true hiddenInGame=nil shadow=true rel=0.00,1.00,0.00/0.00,0.00,0.00 scale=1.00,1.00,1.00 light=truefalsefalse depth=false/0 cloth=false hiddenSlots= mats= calls=]==]

test("byte-identical: a build and a rebuild do and hand over exactly what 1.2.27 did", function()
    local doc, hidden = goldenDoc()
    local s = setup({ hidden = hidden })
    local puppet = s.puppet(3)
    truthy(puppet:build(s.world, doc, AT, nil), "first build")
    local first = trace(s, puppet._actor)
    s.beats, s.remaps = {}, {}
    truthy(puppet:build(s.world, doc, AT, nil), "rebuild")
    local text = first .. "\n--- rebuild\n" .. trace(s, puppet._actor)
    if GOLDEN == nil then error("GOLDEN not set; this build's trace:\n" .. text, 0) end
    eq(text, GOLDEN, "the build's trace")
end)
