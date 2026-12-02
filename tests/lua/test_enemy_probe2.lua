-- 1.3.0: tests for the enemy_probe2 group (each fails before its feature and passes with it).
-- coop_enemyprobe v2 (spec section 6): GetAllActorsOfClass's out table and timing, each enemy class's material slots
-- with their Parent chain, parameters and blend mode, the runtime MIDs' scalars of enemies within 10 m, and whether
-- the finished-pose read works on each enemy mesh (read only). The probe is built here with small fakes of its own.
local EnemyProbe = require("EnemyProbe")
local Fake = require("fake_ue")

local function reflectedClass(name, parent, fns, props)
    return { IsValid = function() return true end, GetFName = function() return Fake.FName(name) end,
        GetSuperStruct = function() return parent or Fake.invalid end,
        ForEachFunction = function(_, fn)
            for _, n in ipairs(fns or {}) do fn({ GetFName = function() return Fake.FName(n) end }) end
        end,
        ForEachProperty = function(_, fn)
            for _, n in ipairs(props or {}) do fn({ GetFName = function() return Fake.FName(n) end }) end
        end }
end

local nextAddress = 0x10000
-- A valid object of class `className` at `fullPath` ("" for none), with `fields`.
local function object(className, fullPath, fields)
    nextAddress = nextAddress + 0x100
    local address = nextAddress
    local class = reflectedClass(className)
    local o = fields or {}
    o.IsValid = function() return true end
    o.GetAddress = function() return address end
    o.GetClass = o.GetClass or function() return class end
    o.GetFName = o.GetFName or function() return Fake.FName((fullPath:match("([^%./]+)$")) or className) end
    o.GetFullName = function() return className .. " " .. fullPath end
    return o
end

local function param(name, value)
    return { ParameterInfo = { Name = Fake.FName(name) }, ParameterValue = value }
end

-- An enemy body's materials: a runtime MID (scalar Dissolve = dissolve()) over an asset instance over a base material.
local function materials(dissolve)
    local base = object("Material", "/Game/Enemy/M_Monster.M_Monster", { GetBlendMode = function() return 2 end })
    local texture = object("Texture2D", "/Game/Enemy/T_Body.T_Body")
    local mic = object("MaterialInstanceConstant", "/Game/Enemy/MI_Body.MI_Body", {
        ScalarParameterValues = { param("Wet", 0.25) },
        VectorParameterValues = { param("Tint", { R = 1, G = 0.5, B = 0, A = 1 }) },
        TextureParameterValues = { param("BaseColor", texture) },
        Parent = base, GetBlendMode = function() return 2 end })
    local mid = object("MaterialInstanceDynamic", "/Engine/Transient.MaterialInstanceDynamic_12", {
        Parent = mic, GetBlendMode = function() return 2 end })
    setmetatable(mid, { __index = function(_, k)
        if k == "ScalarParameterValues" then return { param("Dissolve", dissolve()), param("Glow", 1) } end
    end })
    return { mid, mic }
end

-- A 3-bone skeletal mesh component (root < spine < head) wearing `slots`.
local function body(slots, calls)
    local bones = { "root", "spine", "head" }
    local parentOf = { root = "None", spine = "root", head = "spine" }
    local indexOf = { root = 0, spine = 1, head = 2 }
    calls = calls or {}
    return object("SBSkeletalMeshComponent", "/Game/Map.Map:PersistentLevel.Monster.CharacterMesh0", {
        GetFName = function() return Fake.FName("CharacterMesh0") end,
        SkeletalMesh = object("SkeletalMesh", "/Game/Enemy/SK_Monster.SK_Monster"),
        GetNumMaterials = function() return #slots end,
        GetMaterial = function(_, i)
            calls.GetMaterial = (calls.GetMaterial or 0) + 1
            return slots[i + 1]
        end,
        GetNumBones = function() return #bones end,
        GetBoneName = function(_, i) return Fake.FName(bones[i + 1]) end,
        GetParentBone = function(_, name) return Fake.FName(parentOf[name:ToString()]) end,
        GetBoneIndex = function(_, name) return indexOf[name:ToString()] end,
    })
end

local base = reflectedClass("SBCharacter", reflectedClass("Character"),
    { "IsBattle", "GetLookAtTargetCharacter", "GetController" }, { "Mesh" })

local function enemy(className, name, x, mesh, fields)
    local class = reflectedClass(className, base)
    local e = object(className, "/Game/Map.Map:PersistentLevel." .. name, fields)
    e.GetClass = function() return class end
    e.GetFName = function() return Fake.FName(name) end
    e.K2_GetActorLocation = function() return { X = x, Y = 0, Z = 0 } end
    e.IsBattle = function() return true end
    e.Mesh = mesh
    return e
end

-- A probe over `characters` (yours first), with the given optional deps; time is driven by probe.T.
local function probe(characters, extra)
    local h = { T = 0, files = {}, said = {}, statics = nil, worldCalls = 0 }
    local you = characters[1]
    local world = { IsValid = function() return true end }
    local characterClass = reflectedClass("Character")
    local deps = {
        avatar = { character = function() return you end },
        FindAllOf = function(name) return name == "Character" and characters or nil end,
        StaticFindObject = function(path)
            if path == "/Script/Engine.Character" then return characterClass end
            if path == "/Script/Engine.Default__GameplayStatics" then return h.statics end
            return nil
        end,
        open = function(path, mode)
            return { write = function(_, ...) h.files[path] = table.concat({ ... }) end, close = function() end }
        end,
        path = "Mods/SBCoop/enemyprobe.txt",
        clock = function() return h.T end,
        say = function(fmt, ...) h.said[#h.said + 1] = string.format(fmt, ...) end,
        log = { info = function() end, warn = function() end, warnOnce = function() end },
        world = function() h.worldCalls = h.worldCalls + 1; return world end,
    }
    for k, v in pairs(extra or {}) do deps[k] = v end
    h.probe = EnemyProbe.new(deps)
    h.world, h.characterClass = world, characterClass
    function h:run(seconds, untilMs)
        local said = self.probe:start(seconds)
        while self.T <= untilMs do
            self.probe:tick(self.T)
            self.T = self.T + 100
        end
        return said
    end
    function h:file() return self.files["Mods/SBCoop/enemyprobe.txt"] or "" end
    return h
end

local function you()
    local class = reflectedClass("CH_P_EVE_01_Blueprint_C", base)
    local me = object("CH_P_EVE_01_Blueprint_C", "/Game/Map.Map:PersistentLevel.Eve")
    me.GetClass = function() return class end
    me.K2_GetActorLocation = function() return { X = 0, Y = 0, Z = 0 } end
    me.IsBattle = function() return true end
    return me
end

local function count(text, pattern)
    local n = 0
    for _ in text:gmatch(pattern) do n = n + 1 end
    return n
end

test("enemyprobe v2 times GetAllActorsOfClass(world, Character) at start and every 10 s and writes its out table's shape",
    function()
        local me = you()
        local monster = enemy("CH_M_NA_34_Blueprint_C", "CH_M_NA_34_Blueprint_C_7", 500, nil)
        local hiRes, calls = 0, {}
        local h
        h = probe({ me, monster }, { now = function() hiRes = hiRes + 0.25; return hiRes end })
        h.statics = { IsValid = function() return true end,
            GetAllActorsOfClass = function(_, world, class, params)
                calls[#calls + 1] = { world = world, class = class, params = params }
                params.OutActors = { me, monster }
            end }
        h:run(25, 25000)
        eq(#calls, 3, "at start, at 10 s and at 20 s")
        eq(calls[1].world, h.world, "the world is its context")
        eq(calls[1].class, h.characterClass, "/Script/Engine.Character")
        eq(type(calls[1].params), "table", "a Lua table for the out param")
        local file = h:file()
        truthy(file:find("GetAllActorsOfClass(world, Character): 0.250 ms", 1, true), file)
        truthy(file:find("out table keys {OutActors=table}", 1, true), file)
        truthy(file:find("OutActors: table, 2 element(s), first CH_P_EVE_01_Blueprint_C", 1, true), file)
        eq(count(file, "GetAllActorsOfClass%(world, Character%)"), 3, file)
    end)

test("enemyprobe v2 says when GetAllActorsOfClass gives an unknown shape or cannot be called", function()
    local me = you()
    local h = probe({ me }, { now = function() return 0 end })
    h.statics = { IsValid = function() return true end, GetAllActorsOfClass = function(_, _, _, params)
        params[1] = me -- the elements in the table itself
    end }
    h:run(5, 5100)
    local file = h:file()
    truthy(file:find("out table keys {1=UObject CH_P_EVE_01_Blueprint_C}", 1, true), file)
    truthy(file:find("no OutActors", 1, true), file)
    local none = probe({ you() })
    none:run(5, 5100) -- no GameplayStatics found
    truthy(none:file():find("GetAllActorsOfClass: not called (no GameplayStatics)", 1, true), none:file())
    local failing = probe({ you() })
    failing.statics = { IsValid = function() return true end, GetAllActorsOfClass = function() error("bad arg") end }
    failing:run(5, 5100)
    truthy(failing:file():find("GetAllActorsOfClass(world, Character): failed", 1, true), failing:file())
end)

test("enemyprobe v2 writes each enemy class's material slots once: Parent chain, parameters and blend mode", function()
    local me = you()
    local calls = {}
    local a = enemy("CH_M_NA_34_Blueprint_C", "CH_M_NA_34_Blueprint_C_7", 2000, body(materials(function() return 0 end), calls))
    local b = enemy("CH_M_NA_34_Blueprint_C", "CH_M_NA_34_Blueprint_C_8", 2500, body(materials(function() return 0 end)))
    local h = probe({ me, a, b })
    h:run(5, 5100)
    local file = h:file()
    truthy(file:find("-- materials of CH_M_NA_34_Blueprint_C (CharacterMesh0, SBSkeletalMeshComponent, 2 slot(s))", 1, true),
        file)
    eq(count(file, "%-%- materials of CH_M_NA_34_Blueprint_C"), 1, "once per class: " .. file)
    truthy(file:find("  slot 0: MaterialInstanceDynamic /Engine/Transient.MaterialInstanceDynamic_12, blend mode 2", 1, true),
        file)
    truthy(file:find("    scalar Dissolve = 0", 1, true), file)
    truthy(file:find("    scalar Glow = 1", 1, true), file)
    truthy(file:find("    parent 1: MaterialInstanceConstant /Game/Enemy/MI_Body.MI_Body, blend mode 2", 1, true), file)
    truthy(file:find("    scalar Wet = 0.25", 1, true), file)
    truthy(file:find("    vector Tint = (1, 0.5, 0, 1)", 1, true), file)
    truthy(file:find("    texture BaseColor = /Game/Enemy/T_Body.T_Body", 1, true), file)
    truthy(file:find("    parent 2: Material /Game/Enemy/M_Monster.M_Monster, blend mode 2", 1, true), file)
    truthy(file:find("  slot 1: MaterialInstanceConstant /Game/Enemy/MI_Body.MI_Body", 1, true), file)
    falsy(file:find("materials of CH_P_EVE_01", 1, true), "your own character's materials are not listed")
end)

test("enemyprobe v2 writes the runtime MID scalars of enemies within 10 m once a second, when they change", function()
    local me = you()
    local dissolve = 0
    local close = enemy("CH_M_NA_34_Blueprint_C", "CH_M_NA_34_Blueprint_C_7", 500, body(materials(function() return dissolve end)))
    local farCalls = {}
    local far = enemy("CH_Drone_BP_C", "CH_Drone_BP_C_3", 2000, body(materials(function() return 0 end), farCalls))
    local h = probe({ me, close, far })
    h.probe:start(10)
    while h.T <= 10100 do
        if h.T == 3000 then dissolve = 0.5 end
        if h.T == 6000 then dissolve = 1 end
        h.probe:tick(h.T)
        h.T = h.T + 100
    end
    local file = h:file()
    truthy(file:find("MID CH_M_NA_34_Blueprint_C_7 slot 0 (MaterialInstanceDynamic): Dissolve=0 Glow=1", 1, true), file)
    truthy(file:find("MID CH_M_NA_34_Blueprint_C_7 slot 0 (MaterialInstanceDynamic): Dissolve=0.5 Glow=1", 1, true), file)
    truthy(file:find("MID CH_M_NA_34_Blueprint_C_7 slot 0 (MaterialInstanceDynamic): Dissolve=1 Glow=1", 1, true), file)
    eq(count(file, "MID CH_M_NA_34_Blueprint_C_7 slot 0"), 3, "a line only when the values change: " .. file)
    falsy(file:find("MID CH_M_NA_34_Blueprint_C_7 slot 1", 1, true), "an asset instance is not a runtime MID")
    falsy(file:find("MID CH_Drone_BP_C_3", 1, true), "20 m away: not watched")
end)

test("enemyprobe v2 checks the finished-pose read on each enemy mesh read only, with its bone count", function()
    local me = you()
    local monster = enemy("CH_M_NA_34_Blueprint_C", "CH_M_NA_34_Blueprint_C_7", 500, body({}))
    local checked = {}
    local finished = {
        offsets = function() return { cs = 0x5A8, index = 0x674 } end,
        agrees = function(_, component, parents, numBones)
            checked[#checked + 1] = { component = component, parents = parents, numBones = numBones }
            return true
        end,
        prepare = function() error("prepare sets an encoder track's parents: never from the probe") end,
        parentsFor = function() error("parentsFor fills the locator's cache: never from the probe") end,
        forget = function() error("forget changes the locator: never from the probe") end,
    }
    local h = probe({ me, monster }, { finished = finished })
    h:run(5, 5100)
    local file = h:file()
    eq(#checked, 1, "once per mesh")
    eq(checked[1].component, monster.Mesh)
    eq(checked[1].numBones, 3)
    eq(table.concat(checked[1].parents, ","), "-1,0,1", "the skeleton's parents, read from the engine")
    truthy(file:find("  finished pose CharacterMesh0 (SBSkeletalMeshComponent, /Game/Enemy/SK_Monster.SK_Monster, 3 bones): "
        .. "agrees with the game's bones", 1, true), file)

    local notYet = probe({ you(), enemy("CH_Drone_BP_C", "CH_Drone_BP_C_3", 500, body({})) },
        { finished = { offsets = function() return nil end,
            agrees = function() error("not asked before the drawn pose is found") end } })
    notYet:run(5, 5100)
    truthy(notYet:file():find("3 bones): not checked: the drawn pose is not found yet", 1, true), notYet:file())

    local disagree = probe({ you(), enemy("CH_Drone_BP_C", "CH_Drone_BP_C_3", 500, body({})) },
        { finished = { offsets = function() return { cs = 1, index = 2 } end,
            agrees = function() return false, "bone head: 3 cm off" end } })
    disagree:run(5, 5100)
    truthy(disagree:file():find("3 bones): does not agree: bone head: 3 cm off", 1, true), disagree:file())

    local unwired = probe({ you(), enemy("CH_Drone_BP_C", "CH_Drone_BP_C_3", 500, body({})) })
    unwired:run(5, 5100)
    truthy(unwired:file():find("3 bones): not checked: no finished-pose locator", 1, true), unwired:file())
end)

test("enemyprobe v2 spreads the heavy reads: one class's materials or one mesh's pose check per scan", function()
    local me = you()
    local callsA, callsB = {}, {}
    local a = enemy("CH_M_NA_34_Blueprint_C", "CH_M_NA_34_Blueprint_C_7", 500, body(materials(function() return 0 end), callsA))
    local b = enemy("CH_Drone_BP_C", "CH_Drone_BP_C_3", 2500, body(materials(function() return 0 end), callsB))
    local h = probe({ me, a, b })
    h.probe:start(10)
    h.probe:tick(0) -- the first scan: only the nearest class's materials
    truthy((callsA.GetMaterial or 0) > 0, "the nearest class first")
    eq(callsB.GetMaterial or 0, 0, "the other waits for a later scan")
    while h.T <= 10100 do
        h.probe:tick(h.T)
        h.T = h.T + 100
    end
    truthy((callsB.GetMaterial or 0) > 0, "done on a later scan")
    local file = h:file()
    truthy(file:find("-- materials of CH_Drone_BP_C", 1, true), file)
    truthy(file:find("finished pose CharacterMesh0", 1, true), file)
end)
