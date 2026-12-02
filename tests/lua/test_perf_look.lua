-- 1.2.28 hitch pass: tests for the look group (each test fails against 1.2.27 and passes with the fix).
--
-- What players see must not change: the look's signature and document are compared byte for byte with the 1.2.27
-- reader (kept below, verbatim) on the same fake character, step by step, while engine calls are counted.
local Fake = require("fake_ue")
local Appearance = require("Appearance")
local AppearanceReader = require("AppearanceReader")
local EquippedItems = require("EquippedItems")
local LocalAvatar = require("LocalAvatar")
local LocalBroadcast = require("LocalBroadcast")
local Protocol = require("Protocol")
local SaveFileEquipment = require("SaveFileEquipment")
local UObjects = require("UObjects")
local VanillaCatalog = require("VanillaCatalog")

-- ---- the 1.2.27 reader (git 03fde7e, mod/SBCoop/Scripts/AppearanceReader.lua), verbatim: the reference -----------
local Reader127 = (function()
-- Reads what the local player looks like into an Appearance document: every mesh component on
-- the character and on actors attached to her (outfit, hair, eyes, earrings, glasses, the sword
-- when it is drawn...), with its mesh, socket, offset, visibility, cloth physics asset and
-- materials, plus the skeletons that are streamed as pose tracks.
--
-- Nothing here is specific to one outfit: it mirrors whatever components the game (or an outfit
-- mod) has put on the character, so new costumes and accessories replicate without code changes.
local Appearance = require("Appearance")
local Quat = require("Quat")
local UObjects = require("UObjects")

local AppearanceReader = {}
AppearanceReader.__index = AppearanceReader

local CLASS_MESH = "/Script/Engine.MeshComponent"
local CLASS_SKINNED = "/Script/Engine.SkinnedMeshComponent"
local CLASS_STATIC = "/Script/Engine.StaticMeshComponent"
local RTS_WORLD = 0
-- The game's own character components by mesh slot (ESBSkelMeshSlot from SB-Win64-Shipping.exe: 0 body, 1 face,
-- 2 hair, 3 ponytail, 4 short ponytail, 5-8 weapons, 9-13 accessories, 14-15 extra): ASBCharacter's
-- GetSBSkeletalMeshComponent(slot), and for what it does not give, the game's component names.
local LAST_MESH_SLOT = 15
local SLOT_NAMES = { CharacterMesh0 = 0, Mesh_Face = 1, SBHair = 2, SBPonytail = 3, SBPonytailShort = 4,
    SBAccSlot1 = 9, SBAccSlot2 = 10, SBAccSlot3 = 11, SBAccSlot4 = 12, SBAccSlot5 = 13 }

local function noBeat() end

---@param beat fun(step: string)|nil  the freeze recorder's breadcrumb before a read (Bootstrap)
function AppearanceReader.new(objects, log, maxTracks, beat)
    return setmetatable({
        _objects = objects,
        _log = log,
        _maxTracks = maxTracks or 4,
        _beat = beat or noBeat,
        _boneNames = {}, -- mesh path -> { names }
        _tracked = {},   -- the parts that had a pose track at the last read: "address|mesh" -> its track (1.2.23)
    }, AppearanceReader)
end

local function call(fn, ...)
    local ok, result = pcall(fn, ...)
    if ok then return result end
    return nil
end

local function address(object)
    if not UObjects.valid(object) then return 0 end
    return call(function() return object:GetAddress() end) or 0
end

-- Mesh components of the character and of actors attached to it, without duplicates.
function AppearanceReader:components(character)
    local out, seen = {}, {}
    local meshClass = self._objects:class(CLASS_MESH)
    if not meshClass then return out end
    local function addFrom(actor)
        local array = call(function() return actor:K2_GetComponentsByClass(meshClass) end)
        UObjects.each(array, function(component)
            local a = address(component)
            if a ~= 0 and not seen[a] and #out < Appearance.MAX_COMPONENTS then
                seen[a] = true
                out[#out + 1] = component
            end
        end)
    end
    addFrom(character)
    local params = {}
    if call(function() character:GetAttachedActors(params, true) return true end) then
        UObjects.each(params.OutActors, function(actor)
            if UObjects.valid(actor) then addFrom(actor) end
        end)
    end
    return out
end

function AppearanceReader:_kind(component)
    if call(function() return component:IsA(self._objects:class(CLASS_SKINNED)) end) then return "SK" end
    if call(function() return component:IsA(self._objects:class(CLASS_STATIC)) end) then return "SM" end
    return nil
end

local function meshOf(component, kind)
    if kind == "SK" then return call(function() return component.SkeletalMesh end) end
    return call(function() return component.StaticMesh end)
end

-- How the component is lit and marked: its lighting channels (a light lights only the parts that share one of
-- its channels; a game can light its heroine with her own channel), custom depth and its stencil (post-process
-- effects can pick out such parts). Nil when it cannot be read.
local function renderOf(component)
    local channels = call(function() return component.LightingChannels end)
    if channels == nil then return nil end
    local c0 = call(function() return channels.bChannel0 end)
    local c1 = call(function() return channels.bChannel1 end)
    local c2 = call(function() return channels.bChannel2 end)
    if type(c0) ~= "boolean" or type(c1) ~= "boolean" or type(c2) ~= "boolean" then return nil end
    local stencil = math.tointeger(tonumber(call(function() return component.CustomDepthStencilValue end)))
    return {
        channels = { c0, c1, c2 },
        customDepth = call(function() return component.bRenderCustomDepth end) == true,
        stencil = (stencil and stencil >= 0 and stencil <= 255) and stencil or 0,
    }
end

-- Material sections hidden at LOD 0 (IsMaterialSectionShown): outfit mods hide pieces of one mesh this way, the
-- Floria dress its unworn panel variants for one. Nil when none is hidden or it cannot be read.
local function hiddenSections(component)
    local n = call(function() return component:GetNumMaterials() end) or 0
    local hidden = {}
    for slot = 0, math.min(n, Appearance.MAX_SLOTS) - 1 do
        if call(function() return component:IsMaterialSectionShown(slot, 0) end) == false then hidden[#hidden + 1] = slot end
    end
    return #hidden > 0 and hidden or nil
end

local function visible(component)
    local shown = call(function() return component:IsVisible() end)
    if shown == false then return false end
    if call(function() return component.bHiddenInGame end) == true then return false end
    local owner = call(function() return component:GetOwner() end)
    if UObjects.valid(owner) and call(function() return owner.bHidden end) == true then return false end
    return true
end

-- A cheap fingerprint of the look: changes when a mesh, material, visibility or attachment changes.
function AppearanceReader:signature(character)
    self._beat("appearance signature")
    local parts = {}
    for _, c in ipairs(self:components(character)) do
        local kind = self:_kind(c)
        if kind then
            local mats = {}
            local n = call(function() return c:GetNumMaterials() end) or 0
            for slot = 0, math.min(n, Appearance.MAX_SLOTS) - 1 do
                mats[#mats + 1] = address(call(function() return c:GetMaterial(slot) end))
            end
            parts[#parts + 1] = table.concat({
                address(c), address(meshOf(c, kind)), visible(c) and 1 or 0,
                address(call(function() return c:GetAttachParent() end)),
                UObjects.text(call(function() return c:GetAttachSocketName() end)),
                table.concat(mats, ","),
            }, ":")
        end
    end
    return table.concat(parts, "|")
end

function AppearanceReader:_bones(component, meshPath)
    local cached = self._boneNames[meshPath]
    if cached then return cached end
    local n = call(function() return component:GetNumBones() end) or 0
    if n <= 0 or n > Appearance.MAX_BONES then return nil end
    local names = {}
    for i = 0, n - 1 do
        names[i + 1] = UObjects.text(call(function() return component:GetBoneName(i) end))
    end
    self._boneNames[meshPath] = names
    return names
end

function AppearanceReader:_materials(component)
    local out = {}
    local n = call(function() return component:GetNumMaterials() end) or 0
    for slot = 0, math.min(n, Appearance.MAX_SLOTS) - 1 do
        local m = call(function() return component:GetMaterial(slot) end)
        if UObjects.valid(m) then
            local entry = self:_material(m)
            if entry then out[slot] = entry end
        end
    end
    return out
end

function AppearanceReader:_material(m)
    local path = UObjects.assetPath(m)
    if path ~= "" then return { path = path, dynamic = false, scalars = {}, vectors = {}, textures = {} } end
    -- A runtime material (a MaterialInstanceDynamic, or a material instance an outfit mod made at runtime, under
    -- /Engine/Transient: no other game has it): send its asset parent plus the parameters set on it and on every
    -- runtime instance between them, the nearest one's value winning.
    if not UObjects.className(m):find("MaterialInstance", 1, true) then return nil end
    local entry = { path = "", dynamic = true, scalars = {}, vectors = {}, textures = {} }
    local seen = { scalars = {}, vectors = {}, textures = {} }
    local budget = Appearance.MAX_PARAMS
    local function nameOf(p)
        return UObjects.text(call(function() return p.ParameterInfo.Name end))
    end
    local function keep(kind, name, value)
        if budget <= 0 or name == "" or seen[kind][name] then return end
        seen[kind][name] = true
        budget = budget - 1
        value.name = name
        entry[kind][#entry[kind] + 1] = value
    end
    local level = m
    for _ = 1, 5 do
        UObjects.each(call(function() return level.ScalarParameterValues end), function(p)
            local v = call(function() return p.ParameterValue end)
            if type(v) == "number" then keep("scalars", nameOf(p), { value = v }) end
        end)
        UObjects.each(call(function() return level.VectorParameterValues end), function(p)
            local c = call(function() return p.ParameterValue end)
            local r = c ~= nil and call(function() return { R = c.R, G = c.G, B = c.B, A = c.A } end)
            if r and type(r.R) == "number" then keep("vectors", nameOf(p), r) end
        end)
        UObjects.each(call(function() return level.TextureParameterValues end), function(p)
            local texture = UObjects.assetPath(call(function() return p.ParameterValue end))
            if texture ~= "" then keep("textures", nameOf(p), { path = texture }) end
        end)
        local parent = call(function() return level.Parent end)
        if not UObjects.valid(parent) then return nil end
        entry.path = UObjects.assetPath(parent)
        if entry.path ~= "" then return entry end
        if not UObjects.className(parent):find("MaterialInstance", 1, true) then return nil end
        level = parent
    end
    return nil
end

-- { [component address] = mesh slot } for the character's own game components (see SLOT_NAMES).
function AppearanceReader:_slots(character, list)
    local slotOf = {}
    for slot = 0, LAST_MESH_SLOT do
        local c = call(function() return character:GetSBSkeletalMeshComponent(slot) end)
        local a = address(c)
        if a ~= 0 and slotOf[a] == nil then slotOf[a] = slot end
    end
    for _, c in ipairs(list) do
        local a = address(c)
        if slotOf[a] == nil then
            local slot = SLOT_NAMES[UObjects.text(call(function() return c:GetFName() end))]
            if slot then slotOf[a] = slot end
        end
    end
    return slotOf
end

-- Reads the full document. Returns doc, sources (track -> source skeletal component) and parts (component index
-- -> { slot = the game's mesh slot or nil, own = it is the character's, not an attached actor's }), or nil.
function AppearanceReader:read(character, body)
    self._beat("appearance read")
    if not UObjects.valid(character) or not UObjects.valid(body) then return nil end
    local list = self:components(character)
    local bodyAddress = address(body)
    local byAddress, entries = {}, {}
    for _, c in ipairs(list) do
        local kind = self:_kind(c)
        local mesh = kind and meshOf(c, kind)
        local path = UObjects.assetPath(mesh)
        if kind and path ~= "" then
            local e = { component = c, kind = kind, mesh = path, address = address(c) }
            entries[#entries + 1] = e
            byAddress[e.address] = e
        end
    end
    if not byAddress[bodyAddress] then return nil end

    -- Nearest listed ancestor and the socket of the link into it.
    for _, e in ipairs(entries) do
        if e.address ~= bodyAddress then
            local socket = UObjects.text(call(function() return e.component:GetAttachSocketName() end))
            local parent = call(function() return e.component:GetAttachParent() end)
            for _ = 1, 8 do
                if not UObjects.valid(parent) or byAddress[address(parent)] then break end
                socket = UObjects.text(call(function() return parent:GetAttachSocketName() end))
                parent = call(function() return parent:GetAttachParent() end)
            end
            e.parentEntry = UObjects.valid(parent) and byAddress[address(parent)] or nil
            e.socket = socket == "None" and "" or socket
        end
    end

    -- Order: body first, then every entry after its parent.
    local ordered, placed = { byAddress[bodyAddress] }, { [bodyAddress] = true }
    local progress = true
    while progress and #ordered < #entries do
        progress = false
        for _, e in ipairs(entries) do
            if not placed[e.address] and (e.parentEntry == nil or placed[e.parentEntry.address]) then
                ordered[#ordered + 1] = e
                placed[e.address] = true
                progress = true
            end
        end
    end
    for i, e in ipairs(ordered) do e.index = i end

    -- Pose tracks: the body, then parts that animate on their own (not following another mesh).
    local doc = Appearance.newDocument()
    local sources = {}
    local function addTrack(e)
        local bones = self:_bones(e.component, e.mesh)
        if not bones then return nil end
        local t = 0
        while doc.tracks[t] do t = t + 1 end
        doc.tracks[t] = { mesh = e.mesh, bones = bones }
        sources[t] = e.component
        e.track = t
        return t
    end
    if not addTrack(ordered[1]) then return nil end
    -- Parts that animate on their own get a track while there is room: the visible ones first, so a hidden part
    -- (an earring the game hides) never takes the place of one that shows (a drawn sword). Parents still come
    -- before their children within each pass.
    -- 1.2.23: a part that had a track at the last read keeps it, while it is there, so parts hiding and showing again
    -- (a Bayonetta-outfit dodge hides all of Eve for a moment) never reshuffle the tracks: a reshuffle is a new
    -- structure, which every receiver rebuilt the copy for (108 rebuilds in an evening, up to 3 in 4 s: frame drops).
    -- The tracks are handed out afresh only when a visible part would otherwise have none while a hidden one has one.
    local own = {}
    for i = 2, #ordered do
        local e = ordered[i]
        if e.kind == "SK" then
            e.master = UObjects.weak(call(function() return e.component.MasterPoseComponent end))
            local ownAnim = call(function() return e.component:GetAnimInstance() end)
            if not e.master and UObjects.valid(ownAnim) then
                own[#own + 1] = e
                -- its animation blueprint: receivers can run it themselves (hair physics from the copy's movement)
                e.animClass = UObjects.assetPath(call(function() return e.component.AnimClass end))
            end
        end
    end
    local function keyOf(e) return tostring(e.address) .. "|" .. tostring(e.mesh) end
    local function trackCount()
        local n = 0
        for _ in pairs(doc.tracks) do n = n + 1 end
        return n
    end
    local function assign(sticky)
        if sticky then -- last read's tracked parts first, in their old track order
            local kept = {}
            for _, e in ipairs(own) do
                if self._tracked[keyOf(e)] then kept[#kept + 1] = e end
            end
            table.sort(kept, function(x, y) return self._tracked[keyOf(x)] < self._tracked[keyOf(y)] end)
            for _, e in ipairs(kept) do
                if trackCount() < self._maxTracks then addTrack(e) end
            end
        end
        for pass = 1, 2 do
            for _, e in ipairs(own) do
                if not e.track and (pass == 1) == visible(e.component) and trackCount() < self._maxTracks then
                    addTrack(e)
                end
            end
        end
    end
    assign(true)
    local starved, hiddenHolds = false, false
    for _, e in ipairs(own) do
        if e.track and not visible(e.component) then hiddenHolds = true end
        if not e.track and visible(e.component) then starved = true end
    end
    if starved and hiddenHolds then -- a part that shows would go without: hand the tracks out afresh, visible first
        for t in pairs(doc.tracks) do
            if t ~= 0 then doc.tracks[t], sources[t] = nil, nil end
        end
        for _, e in ipairs(own) do e.track = nil end
        assign(false)
    end
    self._tracked = {}
    for _, e in ipairs(own) do
        if e.track then self._tracked[keyOf(e)] = e.track end
    end

    local bodyWorld = call(function() return body:K2_GetComponentToWorld() end)
    for i, e in ipairs(ordered) do
        local follow = -1
        if e.kind == "SK" then
            if e.track then
                follow = e.track
            elseif e.master then
                local m = byAddress[address(e.master)]
                follow = (m and m.track) or 0 -- following a mesh we do not stream: the body is closest
            elseif e.parentEntry == ordered[1] and (e.socket or "") == "" then
                follow = 0 -- sits on the body with no socket: shares its skeleton
            end
            -- otherwise (own small skeleton on a socket, e.g. a sword): rigid, ref pose
        end
        local rel = { location = { X = 0, Y = 0, Z = 0 }, rotation = { X = 0, Y = 0, Z = 0, W = 1 }, scale = { X = 1, Y = 1, Z = 1 } }
        if i > 1 then
            local world = call(function() return e.component:K2_GetComponentToWorld() end)
            local frame = bodyWorld
            if e.parentEntry then
                local socketName = self._objects:name(e.socket ~= "" and e.socket or "None")
                frame = call(function() return e.parentEntry.component:GetSocketTransform(socketName, RTS_WORLD) end)
            end
            if type(world) == "table" and type(frame) == "table" and world.Rotation and frame.Rotation then
                rel = Quat.relativeTransform(frame, world)
            end
        end
        local physics = ""
        if e.kind == "SK" then
            physics = UObjects.assetPath(call(function() return e.component.PhysicsAssetOverride end))
        end
        doc.components[i] = {
            kind = e.kind,
            parent = e.parentEntry and e.parentEntry.index or -1,
            socket = e.socket or "",
            mesh = e.mesh,
            visible = visible(e.component),
            location = rel.location,
            rotation = Quat.toRotator(rel.rotation),
            scale = rel.scale,
            follow = follow,
            physics = physics,
            shadow = call(function() return e.component.CastShadow end) ~= false,
            materials = self:_materials(e.component),
            render = renderOf(e.component),
            hiddenSections = e.kind == "SK" and hiddenSections(e.component) or nil,
            clothOff = e.kind == "SK" and call(function() return e.component.bDisableClothSimulation end) == true or nil,
            animClass = e.animClass ~= "" and e.animClass or nil,
        }
    end
    -- which of the game's own slots each part is (GameOutfit swaps and hides by them)
    local slotOf = self:_slots(character, list)
    local characterAddress = address(character)
    local parts = {}
    for i, e in ipairs(ordered) do
        local owner = call(function() return e.component:GetOwner() end)
        parts[i] = { slot = slotOf[e.address], own = address(owner) == characterAddress, address = e.address }
    end
    return doc, sources, parts
end

return AppearanceReader
end)()

-- ---- counting the engine calls the fakes answer (method calls on objects, components, actors, MIDs) -------------
local counts, counting = {}, false
local function countMethods(t)
    local names = {}
    for name, fn in pairs(t) do
        if type(fn) == "function" then names[#names + 1] = name end
    end
    for _, name in ipairs(names) do
        local fn = t[name]
        t[name] = function(...)
            if counting then counts[name] = (counts[name] or 0) + 1 end
            return fn(...)
        end
    end
end

local probeWorld = Fake.world("Probe")
local Object = getmetatable(Fake.Component).__index
countMethods(Object)
countMethods(Fake.Component)
countMethods(getmetatable(Fake.actor(probeWorld)))
countMethods(getmetatable(Fake.mid(Fake.material("/Game/Perf/Probe/MI_Probe.MI_Probe"))))

-- Runs fn with the calls counted: the counts, then fn's results.
local function measure(fn)
    counts, counting = {}, true
    local results = table.pack(fn())
    counting = false
    local c = counts
    counts = {}
    return c, table.unpack(results, 1, results.n)
end

local function total(c)
    local n = 0
    for _, v in pairs(c) do n = n + v end
    return n
end

-- ---- a fake Eve ---------------------------------------------------------------------------------------------------
local P = "/Game/Art/Character/PC/Perf/"
local BONES = { "root", "pelvis", "spine", "head", "hand_r", "pony_root" }
local ANIM = { IsValid = function() return true end }

local function at(x, y, z)
    return { Translation = { X = x, Y = y, Z = z }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
end

Fake.material(P .. "MI_Dress.MI_Dress")
Fake.material(P .. "MI_Skin.MI_Skin")
Fake.material(P .. "MI_Red.MI_Red")
Fake.texture(P .. "T_Pattern.T_Pattern")
Fake.skeletalMesh(P .. "Body.Body", BONES, { Fake.assets[P .. "MI_Dress.MI_Dress"], Fake.assets[P .. "MI_Skin.MI_Skin"] })
Fake.skeletalMesh(P .. "Hair.Hair", { "root", "head", "pony_1", "pony_2" }, {})
Fake.skeletalMesh(P .. "Eyes.Eyes", { "root", "head", "eye_l", "eye_r" }, {})
Fake.skeletalMesh(P .. "Ribbon.Ribbon", { "root", "r_1" }, { Fake.assets[P .. "MI_Skin.MI_Skin"] })
Fake.skeletalMesh(P .. "Sword.Sword", { "Root", "Blade" }, {})
Fake.skeletalMesh(P .. "Cape.Cape", { "root", "c_1", "c_2" }, {})
Fake.staticMesh(P .. "Earring.Earring", { Fake.assets[P .. "MI_Red.MI_Red"] })
Fake.physicsAsset(P .. "PA_Pony.PA_Pony")
Fake.animClass(P .. "ABP_Hair.ABP_Hair_C")

-- Body (an MID with params, an empty slot, an asset material), hair with its own anim, physics and anim class, eyes
-- following the body, an earring on a socket, a ribbon on a scene component (its parent is no mesh), a cape with its
-- own anim, and a sword on an attached weapon actor (sheathed: hidden).
local function eve(map)
    local world = Fake.world(map or "F02")
    local ch = Fake.actor(world, Fake.EVE_CLASS, "CH_P_EVE_01_Blueprint_C_" .. (map or "F02"))
    local body = Fake.component("SkeletalMeshComponent", ch, { anim = ANIM, world = at(100, 200, 50) })
    body:SetSkeletalMesh(Fake.assets[P .. "Body.Body"], true)
    body.sockets = { ear_l = at(100, 210, 210), weapon_r = at(140, 200, 120), back = at(90, 200, 150), spine_s = at(95, 200, 120) }
    body.materials = { Fake.mid(Fake.assets[P .. "MI_Dress.MI_Dress"], { Gloss = 0.5 }, { Tint = { R = 1, G = 0.2, B = 0.1, A = 1 } },
        { Pattern = Fake.assets[P .. "T_Pattern.T_Pattern"] }), Fake.invalid, Fake.assets[P .. "MI_Skin.MI_Skin"] }
    body.hiddenSlots = { [2] = true }
    ch.Mesh = body
    local hair = Fake.component("SkeletalMeshComponent", ch, { anim = ANIM, world = at(100, 200, 52), attachParent = body })
    hair:SetSkeletalMesh(Fake.assets[P .. "Hair.Hair"], true)
    hair.PhysicsAssetOverride = Fake.assets[P .. "PA_Pony.PA_Pony"]
    hair.AnimClass = Fake.assets[P .. "ABP_Hair.ABP_Hair_C"]
    local eyes = Fake.component("SkeletalMeshComponent", ch, { world = at(100, 200, 50), attachParent = body })
    eyes:SetSkeletalMesh(Fake.assets[P .. "Eyes.Eyes"], true)
    eyes.MasterPoseComponent = body
    local earring = Fake.component("StaticMeshComponent", ch, { world = at(100, 212, 205), attachParent = body, socket = "ear_l" })
    earring:SetStaticMesh(Fake.assets[P .. "Earring.Earring"])
    local holder = Fake.component("SceneComponent", ch, { attachParent = body, socket = "spine_s" })
    local ribbon = Fake.component("SkeletalMeshComponent", ch, { world = at(95, 201, 121), attachParent = holder })
    ribbon:SetSkeletalMesh(Fake.assets[P .. "Ribbon.Ribbon"], true)
    ribbon.materials = { Fake.runtimeInstance(Fake.runtimeInstance(Fake.assets[P .. "MI_Skin.MI_Skin"], { A = 1 },
        { C = { R = 0, G = 1, B = 0, A = 1 } }), { B = 2 }, {}, { T = Fake.assets[P .. "T_Pattern.T_Pattern"] }) }
    local cape = Fake.component("SkeletalMeshComponent", ch, { anim = ANIM, world = at(90, 200, 150), attachParent = body,
        socket = "back" })
    cape:SetSkeletalMesh(Fake.assets[P .. "Cape.Cape"], true)
    local weapon = Fake.actor(world, "/Script/Engine.Actor", "BP_Weapon_" .. (map or "F02"))
    local sword = Fake.component("SkeletalMeshComponent", weapon, { anim = ANIM, world = at(90, 200, 150), attachParent = body,
        socket = "back", visible = false })
    sword:SetSkeletalMesh(Fake.assets[P .. "Sword.Sword"], true)
    weapon.components = { sword }
    ch.components = { body, hair, eyes, earring, holder, ribbon, cape }
    ch.attached = { weapon }
    ch.slots = { [0] = body, [2] = hair }
    ch.GetSBSkeletalMeshComponent = function(self, slot)
        local c = self.slots[slot]
        return c or Fake.invalid
    end
    return world, ch, { body = body, hair = hair, eyes = eyes, earring = earring, holder = holder, ribbon = ribbon,
        cape = cape, sword = sword, weapon = weapon }
end

local function objectsFor(withPrint)
    return UObjects.new({ FName = Fake.FName, EFindName = Fake.EFindName, StaticFindObject = Fake.StaticFindObject,
        objectPrint = withPrint ~= false and Fake.printOf or nil })
end

-- Everything a read gives, as text: the encoded document (what goes on the wire), a dump of the whole document, the
-- track sources and the parts.
local function dump(v)
    if type(v) ~= "table" then return tostring(v) end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local out = {}
    for _, k in ipairs(keys) do out[#out + 1] = tostring(k) .. "=" .. dump(v[k]) end
    return "{" .. table.concat(out, ",") .. "}"
end

local function snapshot(doc, sources, parts)
    if not doc then return "nil" end
    local s = { Appearance.encode(doc), dump(doc) }
    local ts = {}
    for t, c in pairs(sources) do ts[#ts + 1] = t .. "=" .. tostring(c:GetAddress()) end
    table.sort(ts)
    s[#s + 1] = table.concat(ts, ",")
    for i, p in ipairs(parts) do
        s[#s + 1] = string.format("%d:%s:%s:%s", i, tostring(p.slot), tostring(p.own), tostring(p.address))
    end
    return table.concat(s, "\n")
end

-- A 1.2.27 reader and two new ones (one reads with its signature's pass, one without), always asked together.
local function trio(objects, maxTracks)
    return Reader127.new(objects, nil, maxTracks), AppearanceReader.new(objects, nil, maxTracks),
        AppearanceReader.new(objects, nil, maxTracks)
end

local function same(old, withPass, alone, ch, body, what)
    local s127 = old:signature(ch)
    local s, pass = withPass:signature(ch)
    eq(s, s127, (what or "") .. ": the signature")
    eq(alone:signature(ch), s127, (what or "") .. ": the signature (no read after it)")
    local want = snapshot(old:read(ch, body))
    eq(snapshot(withPass:read(ch, body, pass)), want, (what or "") .. ": the read with its signature's pass")
    eq(snapshot(alone:read(ch, body)), want, (what or "") .. ": the read on its own")
    return want
end

test("1.2.28 look: the signature and the read give the 1.2.27 bytes in every case", function()
    local objects = objectsFor()
    local old, withPass, alone = trio(objects, 3)
    local _, ch, p = eve("Same")
    same(old, withPass, alone, ch, p.body, "as dressed")
    p.sword.visible, p.sword.socket = true, "weapon_r" -- drawn
    same(old, withPass, alone, ch, p.body, "sword drawn")
    p.weapon.bHidden = true -- the weapon actor hides: the sword with it
    same(old, withPass, alone, ch, p.body, "the weapon actor hidden")
    p.weapon.bHidden, p.sword.visible, p.sword.socket = false, false, "back" -- sheathed
    same(old, withPass, alone, ch, p.body, "sword sheathed")
    p.hair.bHiddenInGame = true -- a hidden part keeps its track (sticky), a visible one takes the free one
    same(old, withPass, alone, ch, p.body, "hair hidden in game")
    p.sword.visible = true
    same(old, withPass, alone, ch, p.body, "a visible part starved while a hidden one holds a track")
    p.hair.bHiddenInGame = false
    ch.bHidden = true -- the character itself hidden
    same(old, withPass, alone, ch, p.body, "the character hidden")
    ch.bHidden = false
    p.body.materials[1]._scalars.Gloss = 0.9 -- a parameter changes in place (the MID's array as the engine has it)
    p.body.materials[1].ScalarParameterValues = Fake.TArray({ { ParameterInfo = { Name = Fake.FName("Gloss") }, ParameterValue = 0.9 } })
    p.body.materials[3] = Fake.assets[P .. "MI_Red.MI_Red"] -- another asset material in a slot
    same(old, withPass, alone, ch, p.body, "material changes")
    p.body.LightingChannels = { bChannel0 = true, bChannel1 = true, bChannel2 = false }
    p.body.CustomDepthStencilValue = 7
    p.hair.bDisableClothSimulation = true
    p.hair.hiddenSlots = { [0] = true }
    p.earring.CastShadow = false
    same(old, withPass, alone, ch, p.body, "render, cloth, sections, shadow")
    -- an asset is renamed where it lives (its print changes): its new path is read, not an old one kept
    local red = Fake.assets[P .. "MI_Red.MI_Red"]
    rawset(red, "_path", P .. "MI_Red2.MI_Red2")
    same(old, withPass, alone, ch, p.body, "a renamed asset")
    rawset(red, "_path", P .. "MI_Red.MI_Red")
    p.ribbon.attachParent = p.cape -- the ribbon moves onto the cape (a listed parent)
    same(old, withPass, alone, ch, p.body, "a part moves to another parent")
    p.cape.MasterPoseComponent = p.body
    same(old, withPass, alone, ch, p.body, "a part follows the body now")
    p.eyes.SkeletalMesh = Fake.assets[P .. "Cape.Cape"]
    same(old, withPass, alone, ch, p.body, "a mesh swapped")
    p.eyes._valid = false -- a part being destroyed
    same(old, withPass, alone, ch, p.body, "a part going away")
    -- without object prints (no SBCoopNet): nothing kept, the same bytes
    local bare = objectsFor(false)
    local o2, w2, a2 = trio(bare, 3)
    same(o2, w2, a2, ch, p.body, "no prints")
    same(o2, w2, a2, ch, p.body, "no prints, again")
end)

local function kinded(ch)
    local n = 0
    local mesh = Fake.classes["/Script/Engine.MeshComponent"]
    for _, c in ipairs(ch.components) do if c:IsA(mesh) then n = n + 1 end end
    for _, a in ipairs(ch.attached) do
        for _, c in ipairs(a.components) do if c:IsA(mesh) then n = n + 1 end end
    end
    return n
end

test("the look check's signature asks each part's visibility once, its owner never, its address once", function()
    local objects = objectsFor()
    local _, ch = eve("Sig")
    local n = kinded(ch)
    local old = Reader127.new(objects, nil, 3)
    local new = AppearanceReader.new(objects, nil, 3)
    local c127, s127 = measure(function() return old:signature(ch) end)
    local c, s = measure(function() return new:signature(ch) end)
    eq(s, s127, "the same signature")
    eq(c.IsVisible, n, "IsVisible once per part")
    eq(c.GetOwner, nil, "the owner is the actor the part was listed from: never asked")
    eq(c.GetNumMaterials, n, "GetNumMaterials once per part")
    truthy(total(c) < total(c127), string.format("fewer engine calls: %d, 1.2.27 %d", total(c), total(c127)))
end)

test("a read in the same pass as its signature reads no part list, kind, material slot or visibility again", function()
    local objects = objectsFor()
    local _, ch, p = eve("Pass")
    local new = AppearanceReader.new(objects, nil, 3)
    local _, pass = new:signature(ch)
    truthy(pass, "the signature hands its pass over")
    local c, doc = measure(function() return new:read(ch, p.body, pass) end)
    truthy(doc, "a document")
    eq(c.K2_GetComponentsByClass, nil, "the part list is the signature's")
    -- (the fake's IsMaterialSectionShown checks its own class with IsA: those are the only ones left)
    eq(c.IsA, c.IsMaterialSectionShown, "the kinds are the signature's")
    eq(c.GetMaterial, nil, "the material slots are the signature's")
    eq(c.GetNumMaterials, nil, "the slot counts are the signature's")
    eq(c.IsVisible, nil, "the visibility is the signature's")
    eq(c.GetOwner, nil, "whose part it is: from the list")
end)

test("a read on its own asks each part's visibility and material count once", function()
    local objects = objectsFor()
    local _, ch, p = eve("Alone")
    local new = AppearanceReader.new(objects, nil, 3)
    local old = Reader127.new(objects, nil, 3)
    local c127 = measure(function() return old:read(ch, p.body) end)
    local c, doc = measure(function() return new:read(ch, p.body) end)
    eq(#doc.components, kinded(ch), "every part")
    eq(c.IsVisible, #doc.components, "IsVisible once per part")
    eq(c.GetNumMaterials, #doc.components, "GetNumMaterials once per part")
    eq(c.GetOwner, nil, "whose part it is: from the list")
    truthy(total(c) < total(c127), string.format("fewer engine calls: %d, 1.2.27 %d", total(c), total(c127)))
end)

test("asset paths and material class names are read once per live object, again when its print changes", function()
    local objects = objectsFor()
    local _, ch, p = eve("Paths")
    local new = AppearanceReader.new(objects, nil, 3)
    local old = Reader127.new(objects, nil, 3)
    local first = measure(function() return new:read(ch, p.body) end)
    truthy((first.GetFullName or 0) > 0, "read the first time")
    local again, doc = measure(function() return new:read(ch, p.body) end)
    eq(again.GetFullName, nil, "not again while the same objects live")
    eq(again.GetClass, nil, "the runtime materials' classes neither")
    eq(snapshot(doc, {}, {}), snapshot((old:read(ch, p.body)), {}, {}), "the same document")
    -- kept as text only: no engine object in the reader's memory
    for _, entry in pairs(new._known or {}) do
        for _, v in pairs(entry) do truthy(type(v) ~= "userdata" and type(v) ~= "table", "plain values only") end
    end
    -- another object at the same address (its print differs): read afresh
    local hairMesh = Fake.assets[P .. "Hair.Hair"]
    rawset(hairMesh, "_path", P .. "Hair_B.Hair_B")
    local c, doc2 = measure(function() return new:read(ch, p.body) end)
    eq(c.GetFullName, 1, "only the changed one")
    eq(doc2.components[2].mesh, P .. "Hair_B.Hair_B")
    rawset(hairMesh, "_path", P .. "Hair.Hair")
    -- a new character (a level change): everything is read afresh
    new:forget()
    local after = measure(function() return new:read(ch, p.body) end)
    eq(after.GetFullName, first.GetFullName, "read again after forget()")
end)

-- Real prints are the 40 header bytes as hex (object_print.cpp): the outer's address is bytes 0x20..0x27.
local function hexPrint(tag, outer)
    local bytes = {}
    for i = 0, 39 do bytes[i] = (tag * 7 + i) % 251 + 1 end
    for i = 0, 7 do bytes[0x20 + i] = (outer >> (8 * i)) & 0xFF end
    local out = {}
    for i = 0, 39 do out[#out + 1] = string.format("%02x", bytes[i]) end
    return table.concat(out)
end

test("1.2.28 look: an asset at the same address with the same header but another package is read afresh", function()
    local objects = objectsFor()
    local _, ch, p = eve("Outer")
    local hairMesh = Fake.assets[P .. "Hair.Hair"]
    local hairAddress = hairMesh:GetAddress()
    local PACKAGE = 0x7FF612340000
    local packagePrint = hexPrint(901, 0)
    local env = objects._env
    env.objectPrint = function(a)
        if a == hairAddress then return hexPrint(1, PACKAGE) end
        if a == PACKAGE then return packagePrint end
        return Fake.printOf(a)
    end
    local new = AppearanceReader.new(objects, nil, 3)
    new:read(ch, p.body)
    local again = measure(function() return new:read(ch, p.body) end)
    eq(again.GetFullName, nil, "kept while the object and its package are the same")
    -- the package was freed and another one (another folder) took its address: the mesh's own header is unchanged
    packagePrint = hexPrint(902, 0)
    rawset(hairMesh, "_path", P .. "Other/Hair.Hair")
    local c, doc = measure(function() return new:read(ch, p.body) end)
    eq(c.GetFullName, 1, "the mesh's path is read again")
    eq(doc.components[2].mesh, P .. "Other/Hair.Hair")
    rawset(hairMesh, "_path", P .. "Hair.Hair")
end)

test("a level change frees everything the look was read from: the next character is read without touching it", function()
    local objects = objectsFor()
    local world, ch, p = eve("Old")
    local new = AppearanceReader.new(objects, nil, 3)
    local _, pass = new:signature(ch)
    new:read(ch, p.body, pass)
    Fake.freeWorld(world)
    new:forget()
    local _, ch2, p2 = eve("New")
    local old = Reader127.new(objects, nil, 3)
    local s, pass2 = new:signature(ch2)
    eq(s, old:signature(ch2))
    eq(snapshot(new:read(ch2, p2.body, pass2)), snapshot(old:read(ch2, p2.body)))
    -- (the runner fails this test if a freed object was touched)
end)

-- ---- LocalBroadcast: the pass lives only inside one look check --------------------------------------------------
test("the look check hands its signature's pass to the read of the same tick, and forgets asset paths per character", function()
    local objects = objectsFor()
    local world, ch, p = eve("Tick")
    local reader = AppearanceReader.new(objects, nil, 3)
    local seen = { forgot = 0 }
    local signature, read, forget = reader.signature, reader.read, reader.forget
    reader.signature = function(self, c)
        local s, pass = signature(self, c)
        seen.pass = pass
        return s, pass
    end
    reader.read = function(self, c, body, pass)
        seen.readPass = pass
        return read(self, c, body, pass)
    end
    reader.forget = function(self)
        seen.forgot = seen.forgot + 1
        if forget then return forget(self) end
    end
    local sent = {}
    local broadcast = LocalBroadcast.new({
        avatar = { levelName = function() return "F02" end, body = function() return p.body end,
            world = function() return world end, bodyTransform = function() return nil end },
        reader = reader,
        capture = { sync = function() end, capture = function() return {} end },
        remotes = { count = function() return 0 end, onAppearance = function() end },
        config = { LevelCheckSeconds = 1, AppearanceCheckSeconds = 0.75, ExcludedLevels = {}, PoseSendHz = 60, KeyframeSeconds = 1 },
        log = { info = function() end, debug = function() end },
    })
    broadcast:tick(0, ch, true, function(text) sent[#sent + 1] = text return true end)
    truthy(seen.pass, "a pass")
    eq(seen.readPass, seen.pass, "the read of the same tick got it")
    for k, v in pairs(broadcast) do truthy(v ~= seen.pass, "not kept by the broadcast (" .. tostring(k) .. ")") end
    local old = Reader127.new(objects, nil, 3)
    eq(sent[#sent], Protocol.appearance(Appearance.encode((old:read(ch, p.body)))), "the 1.2.27 message on the wire")
    eq(seen.forgot, 1, "a new character: asset paths forgotten")
    broadcast:tick(16, ch, true, function(text) sent[#sent + 1] = text return true end)
    eq(seen.forgot, 1, "the same character: kept")
    local _, ch2 = eve("Tick2")
    broadcast:tick(32, ch2, true, function(text) sent[#sent + 1] = text return true end)
    eq(seen.forgot, 2, "another character: forgotten again")
end)

-- ---- LocalAvatar: the body the pose path reads -------------------------------------------------------------------
-- A character whose Mesh reads are counted.
local function countedCharacter(map)
    local world, ch, p = eve(map)
    local base = getmetatable(ch)
    local reads = { mesh = 0 }
    rawset(ch, "Mesh", nil)
    rawset(ch, "_mesh", p.body)
    setmetatable(ch, { __index = function(t, k)
        if k == "Mesh" then
            reads.mesh = reads.mesh + 1
            return rawget(t, "_mesh")
        end
        return base[k]
    end })
    return world, ch, p, reads
end

test("bodyTransform asks the character for its Mesh once while it is the same live character", function()
    local objects = objectsFor()
    local world, ch, p, reads = countedCharacter("Avatar")
    local pawn = ch
    local avatar = LocalAvatar.new(function() return pawn end, function() end, objects)
    eq(avatar:refresh(), ch)
    p.body.world = at(5, 6, 7)
    for frame = 1, 10 do
        local t = avatar:bodyTransform()
        eq(t.location.X, 5, "frame " .. frame)
        eq(t.location.Z, 7)
        if frame % 3 == 0 then avatar:refresh() end -- the session ticks between frames
    end
    eq(reads.mesh, 1, "Mesh read once")
    eq(avatar:body(), p.body, "body() as before")
    -- destroyed: gone, as before
    ch:K2_DestroyActor()
    eq(avatar:bodyTransform(), nil, "a destroyed character has no body transform")
    -- another pawn: its own body
    local world2, ch2, p2 = countedCharacter("Avatar2")
    pawn = ch2
    avatar:refresh()
    p2.body.world = at(9, 9, 9)
    eq(avatar:bodyTransform().location.X, 9, "the new character's body")
    -- a level change frees it all: nil, nothing freed touched (the runner checks)
    Fake.freeWorld(world2)
    eq(avatar:bodyTransform(), nil, "freed: nil")
    pawn = nil
    eq(avatar:refresh(), nil)
    eq(avatar:bodyTransform(), nil)
    Fake.freeWorld(world)
end)

-- ---- VanillaCatalog: read at launch -----------------------------------------------------------------------------
local CATALOG = "C:/fake/perf/cns/"
local function catalogFiles(all)
    local files = {
        [CATALOG .. "DekCNS-DefaultOutfitsEve.dekcns.json"] = '[{"UniqueFitID": "BS_08", "CharacterID": "Eve", "FitMeshType": "Body", '
            .. '"OutfitPaths": ["/Game/Art/A/CH_P_EVE_16.CH_P_EVE_16"], "PonyPhysics": "/Game/Art/A/PP.PP"}]',
        [CATALOG .. "DekCNS-DefaultHairs.dekcns.json"] = '[{"UniqueFitID": "Hair_000", "FitMeshType": "Hair", '
            .. '"OutfitPaths": ["/Game/Art/H/EVE_HR_01.EVE_HR_01"], "AnimationBP": "/Game/Art/H/ABP.ABP"}]',
        [CATALOG .. "DekCNS-DefaultEarrings.dekcns.json"] = '[{"UniqueFitID": "Earring_001", "FitMeshType": "Ears", '
            .. '"OutfitPaths": ["/Game/Art/E/EAR.EAR"]}]',
    }
    if all then
        files[CATALOG .. "DekCNS-DefaultAccessories.dekcns.json"] = '[{"UniqueFitID": "Glasses_1", "FitMeshType": "Eyes", '
            .. '"OutfitPaths": ["/Game/Art/G/GL.GL"]}]'
    end
    return files
end

local function opener(files)
    local opened = {}
    return function(path)
        opened[#opened + 1] = path
        local text = files[path]
        if not text then return nil, path .. ": No such file or directory" end
        return { lines = function() return text:gmatch("[^\n]+") end, close = function() return true end }
    end, opened
end

local quiet = { info = function() end, warnOnce = function() end, debug = function() end }

test("the item catalog is read when the mod loads, not at the first full read in play", function()
    local files = catalogFiles(true)
    local open, opened = opener(files)
    local catalog = VanillaCatalog.new(CATALOG, open, quiet):preload()
    eq(#opened, 4, "read at launch (Bootstrap.start builds it)")
    local suit = catalog:item("BS_08")
    eq(#opened, 4, "nothing read in play")
    eq(suit.mesh, "/Game/Art/A/CH_P_EVE_16.CH_P_EVE_16")
    eq(suit.ponyPhysics, "/Game/Art/A/PP.PP")
    eq(catalog:item("Hair_000").animClass, "/Game/Art/H/ABP.ABP_C")
    eq(catalog:item("Glasses_1").kind, "glasses")
    eq(catalog:load(), 4)
    -- the outfit's look takes it from there: no file opened
    local items = EquippedItems.new({ watch = { meshes = function() return nil end }, catalog = catalog,
        saves = { current = function() return { [5] = { alias = "BS_08" } }, "StellarBladeSave01" end },
        FindAllOf = function() return { { OnlineAccountInfo = { OnlineAccountID = "123" } } } end,
        getenv = function() return "C:/L" end })
    local look = items:look({}, 0)
    eq(look[0].mesh, "/Game/Art/A/CH_P_EVE_16.CH_P_EVE_16")
    eq(#opened, 4, "still nothing read in play")
end)

test("a catalog not all there at launch is read at its first use in play, as before", function()
    local files = {}
    local open, opened = opener(files)
    local catalog = VanillaCatalog.new(CATALOG, open, quiet):preload()
    eq(#opened, 4, "tried at launch")
    for k, v in pairs(catalogFiles(false)) do files[k] = v end -- written since (three of the four)
    eq(catalog:item("BS_08").mesh, "/Game/Art/A/CH_P_EVE_16.CH_P_EVE_16", "read in play")
    eq(#opened, 8)
    eq(catalog:item("Earring_001").kind, "earrings")
    eq(catalog:item("Nope"), nil)
    eq(#opened, 8, "once")
    -- a launch read of three files, as a play read of them
    local open2, opened2 = opener(catalogFiles(false))
    local partial = VanillaCatalog.new(CATALOG, open2, quiet):preload()
    eq(partial:load(), 3)
    eq(#opened2, 8, "not kept from launch while a file was missing: read again at the first use")
    eq(partial:load(), 3)
    eq(#opened2, 8)
    eq(VanillaCatalog.new(nil, open2, quiet):load(), 0, "no folder: nothing")
    -- a launch read that raises: the mod still loads, and the first use reads it
    local broken = VanillaCatalog.new(CATALOG, function() error("disk gone") end, quiet):preload()
    eq(broken:load(), 0)
end)

-- ---- EquippedItems: the account id look-up ------------------------------------------------------------------------
local function addressed(address)
    return { GetAddress = function() return address end, IsValid = function() return true end }
end

test("1.2.28 look: an account id that reads late on the same character is still found, within 5 minutes", function()
    local walks, readable = 0, false
    local items = EquippedItems.new({
        FindAllOf = function(name)
            if name == "SBSaveBase" then walks = walks + 1 end
            return { { OnlineAccountInfo = { OnlineAccountID = readable and "765" or "" } } }
        end,
        saves = { current = function(_, folder) return { [5] = { alias = "BS_02" } }, folder end },
        getenv = function() return "C:/L" end })
    local eve = addressed(0x1000) -- a new character at the old one's address looks the same as this
    for now = 0, 600000, 15000 do items:look(eve, now) end
    readable = true
    local foundAt
    for now = 615000, 1200000, 15000 do
        items:look(eve, now)
        if not foundAt and select(2, items:saved(now)) then foundAt = now end
    end
    truthy(foundAt and foundAt <= 615000 + EquippedItems.ACCOUNT_RETRY_MS, "found: " .. tostring(foundAt))
    truthy(walks <= EquippedItems.ACCOUNT_TRIES + 1200000 // EquippedItems.ACCOUNT_RETRY_MS + 1,
        "still rare: " .. walks .. " walks in 20 minutes")
end)

test("an account id that never reads: FindAllOf runs a few times per character, not every 30 s all session", function()
    local walks = 0
    local items = EquippedItems.new({
        FindAllOf = function(name)
            if name == "SBSaveBase" then walks = walks + 1 end
            return { { OnlineAccountInfo = { OnlineAccountID = "" } } }
        end,
        saves = SaveFileEquipment.new(function() return nil end),
        getenv = function() return "C:/L" end })
    local eveA = addressed(0x1000)
    local _, why
    for now = 0, 600000, 15000 do _, why = items:look(eveA, now) end
    eq(why, "the save folder is not known yet", "the same answer")
    eq(walks, EquippedItems.ACCOUNT_TRIES + 1, "a few tries, then one every ACCOUNT_RETRY_MS (5 min)")
    local eveB = addressed(0x2000) -- a level change: a new character tries again
    items:look(eveB, 630000)
    eq(walks, EquippedItems.ACCOUNT_TRIES + 2)
    for now = 645000, 1200000, 15000 do items:look(eveB, now) end
    eq(walks, 2 * EquippedItems.ACCOUNT_TRIES + 2)
    -- found late (at a new character): kept as before
    local found = EquippedItems.new({
        FindAllOf = function(name)
            if name == "SBSaveBase" then walks = walks + 1 end
            return { { OnlineAccountInfo = { OnlineAccountID = walks > 100 and "765" or "" } } }
        end,
        saves = { current = function(_, folder) return { [5] = { alias = "BS_02" } }, folder end },
        getenv = function() return "C:/L" end })
    walks = 0
    for now = 0, 300000, 15000 do found:look(eveA, now) end
    walks = 101
    local before = walks
    local _, from = found:look(eveB, 400000)
    eq(walks, before + 1, "the new character's try")
    eq(from, "no item catalog entry for suit BS_02", "the save was read (no catalog here)")
    eq(found:savePath(400000), nil)
    local saved, name = found:saved(406000)
    eq(saved[5].alias, "BS_02")
    eq(name, "C:/L/SB/Saved/SaveGames/765/", "the folder from the id found")
end)
