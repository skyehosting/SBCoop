-- A fake of the UE4SS v3.0.1 Lua surface and of the engine objects SBCoop touches, strict about
-- the conventions the real one enforces: FName userdata for names, tables for out-params, flat
-- struct tables, check(!MasterPoseComponent) on SetBone*, invalid objects instead of nil.
local Fake = {}

local nextAddress = 0x100000
local function newAddress()
    nextAddress = nextAddress + 0x1000
    return nextAddress
end

local function copy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, x in pairs(v) do out[k] = copy(x) end
    return out
end
Fake.copy = copy

-- ---- FName / FString ---------------------------------------------------------------------
local FNameMT = {}
-- GetComparisonIndex: a name's index in the game's name table (Fake.nameIndices, set by a test); 0 (None) when the
-- name is not there, as FNAME_Find gives
Fake.nameIndices = {}
FNameMT.__index = { ToString = function(self) return self._s end,
    GetComparisonIndex = function(self) return Fake.nameIndices[self._s] or 0 end }
FNameMT.__tostring = function(self) return self._s end
Fake.EFindName = { FNAME_Find = 0, FNAME_Add = 1 }
Fake.fnameAdds = 0
Fake.findLog = {}
function Fake.FName(s, mode)
    mode = mode or Fake.EFindName.FNAME_Add
    if mode == Fake.EFindName.FNAME_Add then Fake.fnameAdds = Fake.fnameAdds + 1 else Fake.findLog[tostring(s)] = true end
    return setmetatable({ _s = tostring(s), _mode = mode }, FNameMT)
end
function Fake.isFName(v) return getmetatable(v) == FNameMT end
local function FString(s) return { ToString = function() return s end } end

-- ---- classes ---------------------------------------------------------------------------------
Fake.classes = {}
local ClassMethods = {}
ClassMethods.__index = ClassMethods
function ClassMethods:IsValid() return true end
function ClassMethods:GetFName() return Fake.FName(self.short) end
function ClassMethods:GetAddress() return self._address end
function ClassMethods:GetFullName() return (self.path:sub(1, 6) == "/Game/" and "BlueprintGeneratedClass " or "Class ") .. self.path end
-- the parent class (UStruct::GetSuperStruct), an invalid object above the root
function ClassMethods:GetSuperStruct() return self.parent or Fake.invalid end

local function defineClass(path, parentPath)
    local c = setmetatable({
        path = path,
        short = path:match("%.([%w_]+)$"),
        parent = parentPath and Fake.classes[parentPath],
        _address = newAddress(),
    }, ClassMethods)
    Fake.classes[path] = c
    return c
end

local E = "/Script/Engine."
defineClass(E .. "Actor")
defineClass(E .. "ActorComponent")
defineClass(E .. "SceneComponent", E .. "ActorComponent")
defineClass(E .. "PrimitiveComponent", E .. "SceneComponent")
defineClass(E .. "MeshComponent", E .. "PrimitiveComponent")
defineClass(E .. "SkinnedMeshComponent", E .. "MeshComponent")
defineClass(E .. "SkeletalMeshComponent", E .. "SkinnedMeshComponent")
defineClass(E .. "PoseableMeshComponent", E .. "SkinnedMeshComponent")
defineClass(E .. "StaticMeshComponent", E .. "MeshComponent")
defineClass(E .. "SkeletalMesh")
defineClass(E .. "StaticMesh")
defineClass(E .. "MaterialInterface")
defineClass(E .. "Material", E .. "MaterialInterface")
defineClass(E .. "MaterialInstanceConstant", E .. "MaterialInterface")
defineClass(E .. "MaterialInstanceDynamic", E .. "MaterialInterface")
defineClass(E .. "Texture")
defineClass(E .. "Texture2D", E .. "Texture")
defineClass(E .. "PhysicsAsset")
defineClass(E .. "World")
-- (1.3.0) the engine's Character above the game's: enemy streaming finds characters by it (GetAllActorsOfClass)
defineClass(E .. "Pawn", E .. "Actor")
defineClass(E .. "Character", E .. "Pawn")
defineClass("/Script/SB.SBCharacter", E .. "Character")
-- Eve's Blueprint class (a BlueprintGeneratedClass under /Game, a child of the game's native character class) and the
-- per-frame function it implements, ReceiveTick: a Blueprint function, which the engine calls on the game thread
-- every frame (client_builder's tick does). FrameHook finds it on the pawn and hooks it.
Fake.EVE_CLASS = "/Game/Art/Character/PC/CH_P_EVE_01/Blueprints/CH_P_EVE_01_Blueprint.CH_P_EVE_01_Blueprint_C"
defineClass(Fake.EVE_CLASS, "/Script/SB.SBCharacter")
Fake.functions = {} -- path -> UFunction (StaticFindObject finds them)
local FUNC_NATIVE = 0x00000400
function Fake.defineFunction(path, native)
    local fn = { path = path, native = native == true }
    function fn:IsValid() return true end
    function fn:GetFunctionFlags() return self.native and FUNC_NATIVE or 0 end
    Fake.functions[path] = fn
    return fn
end
Fake.EVE_TICK = Fake.EVE_CLASS .. ":ReceiveTick"
-- (1.3.0) an enemy's Blueprint class (an SBCharacter, like the one coop_enemyprobe saw fight Eve)
Fake.ENEMY_CLASS = "/Game/Art/Character/Monster/CH_M_NA_34/CH_M_NA_34_Blueprint.CH_M_NA_34_Blueprint_C"
defineClass(Fake.ENEMY_CLASS, "/Script/SB.SBCharacter")
Fake.defineFunction(Fake.EVE_TICK)
defineClass("/Script/Engine.AnimInstance")
defineClass(E .. "Class")
defineClass(E .. "AnimBlueprintGeneratedClass", E .. "Class")
defineClass(E .. "Controller", E .. "Actor")
defineClass(E .. "PlayerController", E .. "Controller")
defineClass(E .. "SaveGame")
defineClass("/Script/SB.SBSaveBase", E .. "SaveGame")
defineClass("/Script/SB.SBSaveGame", "/Script/SB.SBSaveBase")
defineClass(E .. "DataTable")

local function isChild(c, ancestor)
    while c do
        if c == ancestor then return true end
        c = c.parent
    end
    return false
end

-- ---- objects ---------------------------------------------------------------------------------
local Object = {}
Object.__index = Object
function Object:IsValid() return self._valid == true end
function Object:GetAddress() return self._address end
function Object:GetFullName() return self._class.short .. " " .. self._path end
function Object:GetClass() return self._class end
function Object:IsA(class) return isChild(self._class, class) end
function Object:GetFName() return Fake.FName(self._path:match("([^%.:]+)$")) end

-- Every object by address, for SBPose_ObjectPrint (fake_net): Fake.printOf.
Fake.byAddress = {}

local function newObject(methods, classPath, path, fields)
    local o = fields or {}
    o._valid = true
    o._address = newAddress()
    o._class = assert(Fake.classes[classPath], classPath)
    o._path = path
    Fake.byAddress[o._address] = o
    return setmetatable(o, methods)
end

-- What SBPose_ObjectPrint reads at `address`: the same text while the object there lives (destroyed, not yet
-- freed, included), nil once it was freed or for an address no object has.
function Fake.printOf(address)
    local o = Fake.byAddress[address]
    if o == nil or rawget(o, "_freed") then return nil end
    return string.format("%s|%s|%d", rawget(o, "_class").path, rawget(o, "_path"), address)
end

local invalidMT = { __index = function(_, k)
    if k == "IsValid" then return function() return false end end
    return function() error("call on an invalid object: " .. tostring(k), 2) end
end }
Fake.invalid = setmetatable({}, invalidMT)

-- ---- freed objects ---------------------------------------------------------------------------
-- A world keeps the actors, components and itself the engine still has (world.live, by path: what
-- StaticFindObject finds; Fake.find). A level change frees the old world and everything in it (the
-- engine's garbage collection at a map load is a full purge). Touching a freed object crashes the
-- real game, even :IsValid(), which reads the object's own memory (1.2.9, at the main menu): every
-- touch here is recorded, and the runner fails the test (TEST_AFTER_EACH). Only :GetAddress() is safe
-- (UE4SS hands back the pointer it holds). Fields stay readable for the tests themselves.
Fake.freedTouches = {}

local function touched(path, key)
    Fake.freedTouches[#Fake.freedTouches + 1] = path .. ":" .. tostring(key)
end

local function freedMT(path, address)
    return {
        __index = function(_, k)
            if k == "GetAddress" then return function() return address end end
            touched(path, k)
            return function() error("use after free: " .. path .. ":" .. tostring(k), 2) end
        end,
        __newindex = function(_, k)
            touched(path, tostring(k) .. "=")
            error("use after free: " .. path .. ":" .. tostring(k), 2)
        end,
    }
end

local function register(world, o)
    if type(world) == "table" and type(rawget(world, "live")) == "table" then world.live[o._path] = o end
end

-- The live object at `path` in `world` (nil once freed, or never there).
function Fake.find(world, path)
    local live = type(world) == "table" and rawget(world, "live")
    local o = live and live[path] or nil
    if o and rawget(o, "_freed") then return nil end
    return o
end

function Fake.free(o)
    rawset(o, "_freed", true)
    setmetatable(o, freedMT(rawget(o, "_path"), rawget(o, "_address")))
end

-- A level change: the world, its actors and their components are freed.
function Fake.freeWorld(world)
    for _, a in ipairs(rawget(world, "actors")) do
        for _, c in ipairs(rawget(a, "components")) do Fake.free(c) end
        Fake.free(a)
    end
    rawset(world, "live", {})
    Fake.free(world)
end

-- ---- assets ----------------------------------------------------------------------------------
Fake.assets = {}
Fake.loads = {}
local Asset = setmetatable({}, { __index = Object })
Asset.__index = Asset
-- USkeletalMesh::FindSocket: a socket of the mesh (mesh.meshSockets: name -> its transform on its bone), else invalid
function Asset:FindSocket(name)
    assert(Fake.isFName(name), "FindSocket(FName)")
    local sockets = rawget(self, "meshSockets")
    local at = sockets and sockets[name._s]
    if not at then return Fake.invalid end
    return { IsValid = function() return true end, transform = at }
end

function Fake.skeletalMesh(path, bones, materials)
    local a = newObject(Asset, E .. "SkeletalMesh", path, { _bones = bones, _materials = materials or {} })
    Fake.assets[path] = a
    return a
end
function Fake.staticMesh(path, materials)
    local a = newObject(Asset, E .. "StaticMesh", path, { _materials = materials or {} })
    Fake.assets[path] = a
    return a
end
function Fake.material(path)
    local a = newObject(Asset, E .. "MaterialInstanceConstant", path)
    Fake.assets[path] = a
    return a
end
-- An animation blueprint's generated class ("/Game/X/ABP_X.ABP_X_C"), as SetAnimClass takes it.
function Fake.animClass(path)
    local a = newObject(Asset, E .. "AnimBlueprintGeneratedClass", path)
    Fake.assets[path] = a
    return a
end
function Fake.texture(path)
    local a = newObject(Asset, E .. "Texture2D", path)
    Fake.assets[path] = a
    return a
end
-- Sound sharing (1.2.24): a sound cue and an attenuation asset; SpawnSoundAttached records into Fake.soundsPlayed.
defineClass(E .. "SoundBase")
defineClass(E .. "SoundCue", E .. "SoundBase")
defineClass(E .. "SoundAttenuation")
Fake.soundsPlayed = {}
function Fake.sound(path)
    local a = newObject(Asset, E .. "SoundCue", path)
    Fake.assets[path] = a
    return a
end
function Fake.attenuation(path)
    local a = newObject(Asset, E .. "SoundAttenuation", path)
    Fake.assets[path] = a
    return a
end
function Fake.physicsAsset(path)
    local a = newObject(Asset, E .. "PhysicsAsset", path)
    Fake.assets[path] = a
    return a
end
-- Simulates an asset this install does not have.
function Fake.remove(path) Fake.assets[path] = nil end

local function TArray(items)
    return {
        ForEach = function(self, fn)
            for i, v in ipairs(items) do fn(i, { get = function() return v end }) end
        end,
        GetArrayNum = function() return #items end,
    }
end
Fake.TArray = TArray

local MID = setmetatable({}, { __index = Object })
MID.__index = MID
local midCount = 0
function Fake.mid(parent, scalars, vectors, textures)
    midCount = midCount + 1
    local m = newObject(MID, E .. "MaterialInstanceDynamic", "/Game/Maps/F02.F02:PersistentLevel.MID_" .. midCount,
        { Parent = parent, _scalars = {}, _vectors = {}, _textures = {} })
    local s, v, t = {}, {}, {}
    for name, value in pairs(scalars or {}) do
        s[#s + 1] = { ParameterInfo = { Name = Fake.FName(name) }, ParameterValue = value }
        m._scalars[name] = value
    end
    for name, c in pairs(vectors or {}) do
        v[#v + 1] = { ParameterInfo = { Name = Fake.FName(name) }, ParameterValue = c }
        m._vectors[name] = c
    end
    for name, tex in pairs(textures or {}) do
        t[#t + 1] = { ParameterInfo = { Name = Fake.FName(name) }, ParameterValue = tex }
        m._textures[name] = tex
    end
    m.ScalarParameterValues, m.VectorParameterValues, m.TextureParameterValues = TArray(s), TArray(v), TArray(t)
    return m
end
-- A material instance an outfit mod made at runtime (a MaterialInstanceConstant in /Engine/Transient, which no other
-- game has), with `parent` (an asset or another runtime instance) and parameters set on it.
local runtimeCount = 0
function Fake.runtimeInstance(parent, scalars, vectors, textures)
    runtimeCount = runtimeCount + 1
    local m = Fake.mid(parent, scalars, vectors, textures)
    m._class = Fake.classes[E .. "MaterialInstanceConstant"]
    m._path = "/Engine/Transient.GT02_00_Skin_" .. runtimeCount
    return m
end
function MID:SetScalarParameterValue(name, value)
    assert(Fake.isFName(name), "parameter name must be an FName")
    self._scalars[name._s] = value
end
function MID:SetVectorParameterValue(name, value)
    assert(Fake.isFName(name), "parameter name must be an FName")
    assert(value.R and value.A, "FLinearColor table")
    self._vectors[name._s] = value
end
function MID:SetTextureParameterValue(name, value)
    assert(Fake.isFName(name), "parameter name must be an FName")
    self._textures[name._s] = value
end

-- ---- pose memory (what SBCoopNet would read and write) ---------------------------------------
Fake.LIVE_OFFSET = 0x2A0   -- BoneSpaceTransforms: updated synchronously
Fake.STALE_OFFSET = 0x400  -- a component-space cache: only updated on tick
Fake.pose = {}             -- address -> { n, live = {bone transforms}, stale = {...} }
-- A SkeletalMeshComponent's own arrays (USkeletalMeshComponent, another class than the poseable): its local pose
-- (BoneSpaceTransforms: the component's animPose), its two component-space buffers (USkinnedMeshComponent's
-- ComponentSpaceTransformsArray[2], 16 bytes apart: each bone summed with the ones before it, its parent being the
-- bone before it) with the editable and the read index after them (+0xC8, +0xCC, as this game's build has them; stock
-- 4.26 has +0x40, +0x44), and the engine's cached copy of the local pose (the same values, declared later).
-- The pose the engine has finished and draws is the component's drawnPose when set (else animPose): between the
-- frame's animation evaluation and its physics step the local array holds the animation's pose only for bones that
-- physics blends in, while the read buffer still holds the last finished pose (UE 4.26 PhysAnim.cpp). Its read index
-- is c.readBuffer (default 1); the other buffer holds animPose (the frame being evaluated).
-- Fake.noSourceArrays hides them all from SBPose_FindArrays (a game where the scan finds nothing).
Fake.SK_CS_OFFSET = 0x700
Fake.SK_LIVE_OFFSET = 0x8F0
Fake.SK_CACHE_OFFSET = 0xA40
Fake.SK_EDITABLE_INDEX = Fake.SK_CS_OFFSET + 0xC8
Fake.SK_READ_INDEX = Fake.SK_CS_OFFSET + 0xCC
Fake.noSourceArrays = false

-- Each bone in component space: places summed down the chain (the fake's skeleton is a chain), rotations composed down
-- it (a bone's component-space rotation is its parent's times its own, as the engine's), its scale kept.
local IDENTITY_Q = { X = 0, Y = 0, Z = 0, W = 1 }
local function componentSpace(pose)
    local Quat = require("Quat")
    local cs, sum, q = {}, { X = 0, Y = 0, Z = 0 }, IDENTITY_Q
    for i, b in ipairs(pose) do
        q = Quat.multiply(q, b.Q or IDENTITY_Q)
        sum = { X = sum.X + b.X, Y = sum.Y + b.Y, Z = sum.Z + b.Z, tag = b.tag, Q = q, S = b.S }
        cs[i] = sum
    end
    return cs
end
Fake.componentSpace = componentSpace

-- The pose a skeletal mesh component has finished (what it draws): drawnPose, else its local array.
function Fake.drawnPose(c) return rawget(c, "drawnPose") or rawget(c, "animPose") end

-- The bone array SBCoopNet would see at address + offset, and the bone count it must hold; nil when none.
function Fake.boneArray(address, offset)
    local p = Fake.pose[address]
    if p then return (offset == Fake.LIVE_OFFSET and p.live) or (offset == Fake.STALE_OFFSET and p.stale) or nil, p.n end
    local c = Fake.byAddress[address]
    if c == nil or rawget(c, "_freed") or not rawget(c, "bones") or not rawget(c, "animPose") then return nil end
    local pose, n = rawget(c, "animPose"), #rawget(c, "bones")
    if offset == Fake.SK_LIVE_OFFSET or offset == Fake.SK_CACHE_OFFSET then return pose, n end
    if offset == Fake.SK_CS_OFFSET or offset == Fake.SK_CS_OFFSET + 16 then
        local read = rawget(c, "readBuffer") or 1
        local k = offset == Fake.SK_CS_OFFSET and 0 or 1
        if rawget(c, "csEmpty") == k then return {}, n end -- taken down for a moment
        return componentSpace(k == read and Fake.drawnPose(c) or pose), n
    end
    return nil, n
end

-- The int32 SBCoopNet would read at address + offset: a skeletal component's buffer indices (and c.ints[offset],
-- other fields a test puts there), else nil.
function Fake.readInt32(address, offset)
    local c = Fake.byAddress[address]
    if c == nil or rawget(c, "_freed") or not rawget(c, "bones") then return nil end
    local ints = rawget(c, "ints")
    if ints and ints[offset] ~= nil then return ints[offset] end
    local read = rawget(c, "readBuffer") or 1
    if offset == Fake.SK_READ_INDEX then return read end
    if offset == Fake.SK_EDITABLE_INDEX then return 1 - read end
    return nil
end

-- The offsets SBPose_FindArrays lists for `address` with `n` bones, highest first.
function Fake.arraysAt(address, n)
    local p = Fake.pose[address]
    if p then return p.n == n and { Fake.STALE_OFFSET, Fake.LIVE_OFFSET } or {} end
    if Fake.noSourceArrays then return {} end
    local out = {}
    for _, offset in ipairs({ Fake.SK_CACHE_OFFSET, Fake.SK_LIVE_OFFSET, Fake.SK_CS_OFFSET + 16, Fake.SK_CS_OFFSET }) do
        local arr, count = Fake.boneArray(address, offset)
        if arr and count == n and #arr == n then out[#out + 1] = offset end
    end
    return out
end

local function identityPose(n)
    local p = {}
    for i = 1, n do p[i] = { X = 0, Y = 0, Z = 0, tag = "ref" } end
    return p
end

-- ---- components ------------------------------------------------------------------------------
local Component = setmetatable({}, { __index = Object })
Component.__index = Component
Fake.Component = Component

local IDENTITY = { Translation = { X = 0, Y = 0, Z = 0 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } }

function Fake.component(classShort, owner, fields)
    local c = newObject(Component, E .. classShort, owner._path .. "." .. classShort .. "_" .. newAddress(), fields or {})
    c.owner = owner
    c.visible = c.visible ~= false
    c.materials = c.materials or {}
    c.calls = {}
    -- UPrimitiveComponent's defaults: lighting channel 0 only, no custom depth
    c.LightingChannels = c.LightingChannels or { bChannel0 = true, bChannel1 = false, bChannel2 = false }
    c.bRenderCustomDepth = c.bRenderCustomDepth or false
    c.CustomDepthStencilValue = c.CustomDepthStencilValue or 0
    c.hiddenSlots = c.hiddenSlots or {}        -- material sections hidden at LOD 0 (ShowMaterialSection)
    c.bDisableClothSimulation = c.bDisableClothSimulation or false
    register(type(owner) == "table" and rawget(owner, "world"), c) -- (a component's own `world` is its transform)
    return c
end

local function record(self, name, ...) self.calls[#self.calls + 1] = { name, ... } end
Fake.callsOf = function(c, name)
    local out = {}
    for _, call in ipairs(c.calls) do if call[1] == name then out[#out + 1] = call end end
    return out
end

function Component:SetRelativeScale3D(v) assert(v.X, "FVector") self.relScale = v end
function Component:SetCollisionEnabled(n) assert(type(n) == "number") self.collisionEnabled = n end
function Component:SetGenerateOverlapEvents(b) self.overlaps = b end
function Component:K2_AttachToComponent(parent, socket, l, r, s, weld)
    assert(Fake.isFName(socket), "socket must be an FName")
    assert(type(l) == "number" and type(r) == "number" and type(s) == "number" and type(weld) == "boolean")
    self.attachParent, self.socket, self.attachRule = parent, socket._s, l
end
function Component:K2_SetRelativeLocationAndRotation(loc, rot, sweep, hit, teleport)
    assert(type(hit) == "table", "FHitResult out-param must be a table")
    assert(loc.X and rot.Pitch and type(sweep) == "boolean" and type(teleport) == "boolean")
    self.relLocation, self.relRotation = loc, rot
end
function Component:GetAttachParent() return self.attachParent or Fake.invalid end
function Component:GetAttachSocketName() return Fake.FName(self.socket or "None") end
function Component:IsVisible() return self.visible end
function Component:SetVisibility(v, propagate)
    assert(type(propagate) == "boolean")
    self.visible = v
end
function Component:SetHiddenInGame(h) self.bHiddenInGame = h end
function Component:GetOwner() return self.owner end
function Component:K2_GetComponentToWorld() return copy(self.world or IDENTITY) end
function Component:GetSocketTransform(name, space)
    assert(Fake.isFName(name), "socket must be an FName")
    assert(space == 0 or space == 2 or space == 3, "RTS_World, RTS_Component or RTS_ParentBoneSpace")
    if space == 2 or space == 3 then
        -- a socket of the mesh by that name wins over a bone (UE 4.26): in parent-bone space it is the socket's own
        -- transform on its bone
        local mesh = rawget(self, "SkeletalMesh")
        local sockets = mesh and rawget(mesh, "meshSockets")
        if space == 3 and sockets and sockets[name._s] then return copy(sockets[name._s]) end
        local socketAt = space == 2 and sockets and sockets[name._s] and sockets[name._s].Translation or nil
        -- a bone relative to its parent bone or to the component (the sum down its chain), as the engine has it: from
        -- the read buffer, the pose it has finished (Fake.drawnPose), whatever the local array holds this moment;
        -- self.engineSkew[bone] (cm) moves the engine's parent-space figure (a disagreement)
        local drawn = self.animPose and Fake.drawnPose(self)
        for i, b in ipairs(self.bones or {}) do
            if b == name._s and drawn and drawn[i] then
                local l = drawn[i]
                if space == 2 then l = componentSpace(drawn)[i] end
                local skew = space == 3 and self.engineSkew and self.engineSkew[b] or 0
                local s = socketAt or { X = 0, Y = 0, Z = 0 } -- the socket's offset on its bone (no rotation here)
                return { Translation = { X = l.X + skew + s.X, Y = l.Y + s.Y, Z = l.Z + s.Z },
                    Rotation = copy(l.Q or { X = 0, Y = 0, Z = 0, W = 1 }),
                    Scale3D = { X = 1, Y = 1, Z = 1 } }
            end
        end
        return copy(IDENTITY)
    end
    return copy((self.sockets and self.sockets[name._s]) or self.world or IDENTITY)
end
function Component:SetCastShadow(b) self.CastShadow = b end
function Component:SetAnimClass(class)
    assert(class and class:IsA(Fake.classes[E .. "AnimBlueprintGeneratedClass"]), "SetAnimClass(AnimBlueprintGeneratedClass)")
    assert(self:IsA(Fake.classes[E .. "SkeletalMeshComponent"]), "a skeletal mesh function")
    record(self, "SetAnimClass", class)
    self.AnimClass = class
    self.anim = { IsValid = function() return true end, class = class }
end
function Component:IsMaterialSectionShown(slot, lod)
    assert(math.type(slot) == "integer" and math.type(lod) == "integer", "IsMaterialSectionShown(int32, int32)")
    assert(self:IsA(Fake.classes[E .. "SkinnedMeshComponent"]), "a skinned mesh function")
    return not (lod == 0 and self.hiddenSlots[slot])
end
function Component:ShowMaterialSection(slot, section, show, lod)
    assert(math.type(slot) == "integer" and math.type(section) == "integer" and type(show) == "boolean"
        and math.type(lod) == "integer", "ShowMaterialSection(int32, int32, bool, int32)")
    assert(self:IsA(Fake.classes[E .. "SkinnedMeshComponent"]), "a skinned mesh function")
    record(self, "ShowMaterialSection", slot, section, show, lod)
    if lod == 0 then self.hiddenSlots[slot] = (not show) or nil end
end
function Component:SetLightingChannels(c0, c1, c2)
    assert(type(c0) == "boolean" and type(c1) == "boolean" and type(c2) == "boolean", "SetLightingChannels(bool, bool, bool)")
    record(self, "SetLightingChannels", c0, c1, c2)
    self.LightingChannels = { bChannel0 = c0, bChannel1 = c1, bChannel2 = c2 }
end
function Component:SetRenderCustomDepth(b)
    assert(type(b) == "boolean", "SetRenderCustomDepth(bool)")
    self.bRenderCustomDepth = b
end
function Component:SetCustomDepthStencilValue(v)
    assert(math.type(v) == "integer", "SetCustomDepthStencilValue(int32)")
    self.CustomDepthStencilValue = v
end
function Component:SetRenderInMainPass(b) self.mainPass = b end
function Component:GetNumMaterials() return #self.materials end
function Component:GetMaterial(slot) return self.materials[slot + 1] or Fake.invalid end
function Component:SetMaterial(slot, m)
    record(self, "SetMaterial", slot, m)
    self.materials[slot + 1] = m
end
function Component:CreateDynamicMaterialInstance(slot, parent, name)
    assert(Fake.isFName(name))
    local m = Fake.mid(parent)
    self.materials[slot + 1] = m
    return m
end

-- skinned
local function initBones(self, mesh)
    self.SkeletalMesh = mesh
    self.bones = mesh._bones
    self.materials = {}
    for i, m in ipairs(mesh._materials) do self.materials[i] = m end
    if self:IsA(Fake.classes[E .. "PoseableMeshComponent"]) then
        Fake.pose[self._address] = { n = #mesh._bones, live = identityPose(#mesh._bones), stale = identityPose(#mesh._bones) }
    end
end
function Component:SetSkeletalMesh(mesh, reinit)
    assert(mesh and mesh:IsValid(), "SetSkeletalMesh(nil)")
    assert(type(reinit) == "boolean")
    initBones(self, mesh)
end
function Component:GetNumBones() return self.bones and #self.bones or 0 end
function Component:GetBoneName(i) return Fake.FName(self.bones[i + 1] or "None") end
function Component:GetBoneIndex(name)
    assert(Fake.isFName(name))
    for i, b in ipairs(self.bones or {}) do if b == name._s then return i - 1 end end
    return -1
end
-- The fake skeleton is a chain: each bone's parent is the bone before it (componentSpace sums down it).
function Component:GetParentBone(name)
    assert(Fake.isFName(name), "GetParentBone(FName)")
    for i, b in ipairs(self.bones or {}) do
        if b == name._s then return Fake.FName(i > 1 and self.bones[i - 1] or "None") end
    end
    return Fake.FName("None")
end
function Component:ForceClothNextUpdateTeleportAndReset()
    assert(self:IsA(Fake.classes[E .. "SkeletalMeshComponent"]), "a skeletal mesh function")
    record(self, "ForceClothNextUpdateTeleportAndReset")
end
function Component:IsSimulatingPhysics(name)
    assert(Fake.isFName(name), "IsSimulatingPhysics(FName)")
    return (self.simulating and self.simulating[name._s]) == true
end
function Component:SetMasterPoseComponent(master, force)
    assert(master:IsValid() and type(force) == "boolean")
    self.MasterPoseComponent = master
end
function Component:GetAnimInstance() return self.anim or Fake.invalid end
function Component:SetPhysicsAsset(asset, force) self.physics = asset end
function Component:SetStaticMesh(mesh)
    self.StaticMesh = mesh
    self.materials = {}
    for i, m in ipairs(mesh._materials) do self.materials[i] = m end
end
-- The engine's two dangerous cases are counted (and played out) so tests can prove the mod never reaches them:
-- a source with another mesh takes the slow path, which reads the source's bone array by the source mesh's
-- bone count (an empty array: the 1.2.6 crash, reading address 0); a source that follows another mesh (master
-- pose) has an empty bone array, which the fast path copies (the poseable would crash at its next refresh).
Fake.dangerousCopies = 0
function Component:CopyPoseFromSkeletalComponent(source)
    local mine = assert(Fake.pose[self._address], "copy into a non-poseable")
    -- a third: a source whose own array is empty (taken down for a moment while it keeps its mesh): the fast path
    -- copies it and reads bone 0 of the result, address 0 (1.2.13, when the player jumped)
    if source.SkeletalMesh ~= self.SkeletalMesh or source.MasterPoseComponent or (source.animPose and #source.animPose == 0) then
        Fake.dangerousCopies = Fake.dangerousCopies + 1
        mine.live = {}
        return
    end
    mine.live = copy(source.animPose or identityPose(mine.n))
end
function Component:SetBoneLocationByName(name, loc, space)
    assert(Fake.isFName(name), "bone name must be an FName")
    assert(space == 1, "component space expected")
    assert(not self.MasterPoseComponent, "check(!MasterPoseComponent.IsValid()) failed")
    local pose = Fake.pose[self._address]
    if name._s == self.bones[1] then pose.live[1] = { X = loc.X, Y = loc.Y, Z = loc.Z, tag = pose.live[1].tag } end
    self.dirty = (self.dirty or 0) + 1
end

-- ---- actors and worlds -----------------------------------------------------------------------
local Actor = setmetatable({}, { __index = Object })
Actor.__index = Actor

function Fake.actor(world, classPath, name)
    local a = newObject(Actor, classPath or (E .. "Actor"), world._path .. ":PersistentLevel." .. (name or ("Actor_" .. newAddress())),
        { world = world, components = {}, collision = true, attached = {} })
    world.actors[#world.actors + 1] = a
    register(world, a)
    return a
end

function Actor:SetActorEnableCollision(b) self.collision = b end
function Actor:SetActorHiddenInGame(b) self.hidden = b end
function Actor:GetWorld() return self.world end
function Actor:K2_DestroyActor()
    self._valid = false
    for _, c in ipairs(self.components) do c._valid = false end
end
function Actor:K2_SetActorLocationAndRotation(loc, rot, sweep, hit, teleport)
    assert(type(hit) == "table", "FHitResult out-param must be a table")
    assert(loc.X and rot.Yaw and type(sweep) == "boolean" and type(teleport) == "boolean")
    self.location, self.rotation, self.moves = loc, rot, (self.moves or 0) + 1
end
-- the actor's own place (tp, 1.2.19): `location` / `rotation` fields, set by the moves above and below
function Actor:K2_GetActorLocation() return copy(self.location or { X = 0, Y = 0, Z = 0 }) end
function Actor:K2_GetActorRotation() return copy(self.rotation or { Pitch = 0, Yaw = 0, Roll = 0 }) end
-- AActor::TeleportTo: false when there is no room at the spot (a test sets `teleportBlocked`)
function Actor:K2_TeleportTo(loc, rot)
    assert(type(loc) == "table" and loc.X and loc.Y and loc.Z, "K2_TeleportTo(FVector, FRotator)")
    assert(type(rot) == "table" and rot.Pitch and rot.Yaw and rot.Roll, "K2_TeleportTo(FVector, FRotator)")
    if self.teleportBlocked then return false end
    self.location, self.rotation, self.teleports = copy(loc), copy(rot), (self.teleports or 0) + 1
    return true
end
function Actor:AddComponentByClass(class, manual, transform, deferred)
    assert(type(transform) == "table", "FTransform must be a table")
    assert(next(transform) == nil, "nested struct tables are broken in UE4SS v3.0.1")
    assert(type(manual) == "boolean" and type(deferred) == "boolean")
    local c = Fake.component(class.short, self)
    if not manual and not self.root then self.root = c end
    self.components[#self.components + 1] = c
    return c
end
function Actor:K2_GetComponentsByClass(class)
    local items = {}
    for _, c in ipairs(self.components) do if c:IsA(class) then items[#items + 1] = c end end
    return TArray(items)
end
function Actor:GetAttachedActors(out, reset)
    assert(type(out) == "table" and type(reset) == "boolean")
    local list = {}
    for i, a in ipairs(self.attached) do list[i] = { get = function() return a end } end
    out.OutActors = list
end

local World = setmetatable({}, { __index = Object })
World.__index = World
function Fake.world(map)
    local w = newObject(World, E .. "World", "/Game/Maps/" .. map .. "." .. map, { actors = {}, map = map, live = {} })
    register(w, w)
    return w
end
function World:SpawnActor(class, loc, rot)
    assert(type(loc) == "table" and type(rot) == "table", "SpawnActor needs table location/rotation")
    local a = Fake.actor(self, class.path)
    a.location, a.rotation = loc, rot
    Fake.spawned[#Fake.spawned + 1] = a
    return a
end
Fake.spawned = {}

-- The local player's controller: an actor of its world, so a level change frees it with the world (UE4's
-- non-seamless travel spawns a new one in the new world). `fields` sets Player, Pawn and the like;
-- fields._onMessage(text) receives what ClientMessage prints.
local PlayerController = setmetatable({}, { __index = Actor })
PlayerController.__index = PlayerController
function PlayerController:IsLocalPlayerController() return true end
function PlayerController:SetControlRotation(rot)
    assert(type(rot) == "table" and rot.Yaw, "SetControlRotation(FRotator)")
    self.controlRotation = copy(rot)
end
function PlayerController:ClientMessage(text, kind, lifetime)
    assert(type(text) == "string" and Fake.isFName(kind) and type(lifetime) == "number", "ClientMessage(FString, FName, float)")
    if self._onMessage then self._onMessage(text) end
end

function Fake.playerController(world, fields)
    local c = Fake.actor(world, E .. "PlayerController", "SBPlayerController_C_" .. newAddress())
    for k, v in pairs(fields or {}) do c[k] = v end
    return setmetatable(c, PlayerController)
end

function Fake.liveActors(world)
    local out = {}
    for _, a in ipairs(world.actors) do if a._valid and a._class.path == E .. "Actor" then out[#out + 1] = a end end
    return out
end

-- ---- the game's save data and item tables -------------------------------------------------------
-- A TMap as this UE4SS build gives it: ForEach(function(key, value)) with both wrapped in :get(). `pairsList`
-- is { { key, value }, ... } in iteration order.
function Fake.tmap(pairsList)
    return { ForEach = function(_, fn)
        for _, p in ipairs(pairsList) do fn({ get = function() return p[1] end }, { get = function() return p[2] end }) end
    end }
end

-- A USBSaveGame whose DataMap_SBActor["PlayerActor"].Equipment has `equipment` ({ [slot] = { alias, matVar } }).
function Fake.saveGame(path, equipment)
    local entries = {}
    local slots = {}
    for slot in pairs(equipment) do slots[#slots + 1] = slot end
    table.sort(slots)
    for _, slot in ipairs(slots) do
        local e = equipment[slot]
        entries[#entries + 1] = { slot, { ItemAlias = Fake.FName(e.alias), MatVarIndex = e.matVar or 0, Equiped = e.equiped ~= false } }
    end
    return newObject(Object, "/Script/SB.SBSaveGame", path, {
        DataMap_SBActor = Fake.tmap({ { Fake.FName("PlayerActor"), { ActorDataAlias = "Player", Equipment = Fake.tmap(entries) } } }),
    })
end

-- A DataTable asset: `rows` is { { name, { [column] = text } }, ... } in row order.
function Fake.dataTable(path, rows)
    local t = newObject(Object, E .. "DataTable", path, { _rows = rows })
    Fake.assets[path] = t
    return t
end

Fake.DATA_TABLE_LIBRARY = "/Script/Engine.Default__DataTableFunctionLibrary"
local dataTableLibrary = {
    IsValid = function() return true end,
    GetDataTableRowNames = function(_, dataTable, out)
        assert(type(out) == "table", "GetDataTableRowNames(Table, OutRowNames): out-param table")
        local names = {}
        for i, row in ipairs(dataTable._rows) do
            local name = Fake.FName(row[1])
            names[i] = { get = function() return name end }
        end
        out.OutRowNames = names
    end,
    GetDataTableColumnAsString = function(_, dataTable, column)
        assert(Fake.isFName(column), "GetDataTableColumnAsString(Table, FName)")
        local values = {}
        for i, row in ipairs(dataTable._rows) do values[i] = row[2][tostring(column)] or "" end
        return values
    end,
}

-- ---- UE4SS globals -----------------------------------------------------------------------------
function Fake.StaticFindObject(path)
    return Fake.assets[path] or Fake.classes[path] or Fake.functions[path] or (Fake.cdos and Fake.cdos[path]) or Fake.invalid
end
function Fake.LoadAsset(path)
    Fake.loads[#Fake.loads + 1] = path
    local a = Fake.assets[path]
    return a or Fake.invalid, a ~= nil, a ~= nil
end

-- KismetSystemLibrary's default object, one per fake game (client_builder serves it as
-- /Script/Engine.Default__KismetSystemLibrary): the engine's animation threading console variables at their
-- defaults, every command ExecuteConsoleCommand ran, and `stuck` names that ignore a command.
Fake.KISMET = "/Script/Engine.Default__KismetSystemLibrary"
function Fake.kismetLibrary()
    local lib = { cvars = { ["a.ParallelAnimEvaluation"] = 1, ["a.ParallelAnimUpdate"] = 1, ["a.ForceParallelAnimUpdate"] = 0 },
        commands = {}, stuck = {} }
    function lib:IsValid() return true end
    -- GFrameCounter: the client moves it once per tick (one rendered frame each)
    lib.frame = 0
    function lib:GetFrameCount() return self.frame end
    function lib:GetConsoleVariableIntValue(name)
        assert(type(name) == "string", "GetConsoleVariableIntValue(FString)")
        return self.cvars[name] or 0
    end
    function lib:ExecuteConsoleCommand(context, command, controller)
        assert(context and type(command) == "string" and controller,
            "ExecuteConsoleCommand(WorldContextObject, FString, PlayerController)")
        self.commands[#self.commands + 1] = command
        local name, value = command:match("^(%S+) (%-?%d+)$")
        if name and self.cvars[name] ~= nil and not self.stuck[name] then self.cvars[name] = math.tointeger(tonumber(value)) end
    end
    return lib
end

-- GameplayStatics default object: level name per world.
Fake.cdos = {
    ["/Script/Engine.Default__AudioComponent"] = { IsValid = function() return true end, GetAddress = function() return 4242 end },
    ["/Script/Engine.Default__GameplayStatics"] = {
        IsValid = function() return true end,
        SpawnSoundAttached = function(_, sound, target, name, location, rotation, locationType, stopWithParent, volume, pitch,
                                      startTime, attenuation, concurrency, autoDestroy)
            assert(type(sound) == "table" and type(target) == "table" and Fake.isFName(name), "SpawnSoundAttached(Sound, Component, FName, ...)")
            assert(location.X and rotation.Yaw and math.type(locationType) == "integer" and type(stopWithParent) == "boolean")
            assert(type(volume) == "number" and type(pitch) == "number" and type(startTime) == "number" and autoDestroy == true)
            Fake.soundsPlayed[#Fake.soundsPlayed + 1] = { sound = sound, target = target, socket = name._s, volume = volume,
                pitch = pitch, attenuation = attenuation }
            return { IsValid = function() return true end }
        end,
        GetCurrentLevelName = function(_, context, removePrefix)
            assert(type(removePrefix) == "boolean")
            return FString(context.world.map)
        end,
        -- (1.3.0) UGameplayStatics::GetAllActorsOfClass(WorldContextObject, ActorClass, OutActors): the world's live
        -- actors of that class, in OutActors as UE4SS 3.0.1 gives an out-param array (elements wrapped in :get());
        -- Fake.actorScans counts the calls
        GetAllActorsOfClass = function(_, world, class, out)
            assert(type(world) == "table" and type(class) == "table" and type(out) == "table",
                "GetAllActorsOfClass(WorldContextObject, UClass, out-param table)")
            Fake.actorScans = (Fake.actorScans or 0) + 1
            local list = {}
            for _, a in ipairs(rawget(world, "actors") or {}) do
                if not rawget(a, "_freed") and rawget(a, "_valid") and a:IsA(class) then
                    list[#list + 1] = { get = function() return a end }
                end
            end
            out.OutActors = list
        end,
        -- the world's real time, which the engine advances once per frame (Fake.realTime: set by the tests)
        GetRealTimeSeconds = function(_, context)
            assert(context ~= nil, "GetRealTimeSeconds(WorldContextObject)")
            return Fake.realTime or 0
        end,
    },
    [Fake.DATA_TABLE_LIBRARY] = dataTableLibrary,
}

-- The runner calls this after every test: a test fails when the mod touched a freed object in it.
TEST_AFTER_EACH = function()
    local touches = Fake.freedTouches
    Fake.freedTouches = {}
    if #touches > 0 then
        error(string.format("the mod touched freed objects %d time(s): %s", #touches,
            table.concat(touches, ", ", 1, math.min(#touches, 6))), 0)
    end
end

return Fake
