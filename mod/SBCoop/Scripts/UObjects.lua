-- The few UE4SS v3.0.1 object conventions the mod relies on, in one place:
--   * a UObject is usable only when :IsValid() is true;
--   * FName parameters must be FName userdata (plain strings are rejected);
--   * arrays come back as TArray userdata (:ForEach with :get()) or, inside out-params, as Lua
--     tables of element wrappers;
--   * GetFullName() is "<Class> <path>", and asset paths are "/Game/Dir/Asset.Asset".
local UObjects = {}
UObjects.__index = UObjects

local MAX_NAMES = 4096
local MAX_PATH = 256
UObjects.MAX_PATH = MAX_PATH -- peerName's limit; Puppet's bone-name cache matches it (1.2.28)
-- Which engine class an asset must be for each use (a peer could name any object).
local ASSET_CLASSES = {
    SkeletalMesh = "/Script/Engine.SkeletalMesh",
    StaticMesh = "/Script/Engine.StaticMesh",
    Material = "/Script/Engine.MaterialInterface",
    Texture = "/Script/Engine.Texture",
    PhysicsAsset = "/Script/Engine.PhysicsAsset",
    AnimClass = "/Script/Engine.AnimBlueprintGeneratedClass",
    Sound = "/Script/Engine.SoundBase",              -- 1.2.24: sound sharing
    Attenuation = "/Script/Engine.SoundAttenuation",
}

---@param env table  UE4SS globals (FName, EFindName, StaticFindObject, LoadAsset), beat (the freeze recorder's
---                   breadcrumb before each LoadAsset; optional) and objectPrint (address -> print or nil:
---                   PoseLink:objectPrint, for hold/live); tests pass fakes
function UObjects.new(env)
    return setmetatable({ _env = env, _names = {}, _nameCount = 0, _classes = {} }, UObjects)
end

-- (1.2.28) Module-level functions called as pcall(fn, object): the same calls, still made inside the pcall so every
-- error is caught as before, without a new closure at each call (dozens a frame on the capture path).
local function isValidOf(object) return object:IsValid() end
local function getAddressOf(object) return object:GetAddress() end
local function getOf(value) return value:Get() end

function UObjects.valid(object)
    if object == nil or type(object) == "number" or type(object) == "string" or type(object) == "boolean" then
        return false
    end
    local ok, result = pcall(isValidOf, object)
    return ok and result == true
end

local function addressOf(object)
    local ok, address = pcall(getAddressOf, object)
    return ok and type(address) == "number" and address or 0
end

-- An engine object kept past the current tick, as { object, address, print }: nil for anything not valid now, or
-- when no print can be read for it. The engine can destroy a kept object later and free its memory (a level
-- change frees the old world and all of it at once), and a freed object must never be touched again, not even with
-- :IsValid(), which reads the object's own memory: the 1.2.9 game crashed in there, at the main menu and loading
-- a level. live() reads the object's print again first (env.objectPrint: SBPose_ObjectPrint, the header bytes that
-- last as long as the object, read without faulting) and touches the object only while it is unchanged. Only
-- :GetAddress() is safe on a freed object. (1.2.10-1.2.11 found it again by path with StaticFindObject, which in
-- this UE4SS build cannot find spawned actors.)
function UObjects:hold(object)
    if not UObjects.valid(object) or not self._env.objectPrint then return nil end
    local address = addressOf(object)
    if address == 0 then return nil end
    local print = self._env.objectPrint(address)
    if type(print) ~= "string" then return nil end
    return { object = object, address = address, print = print }
end

-- The held object while it is still the same live object: its print unchanged, then valid. Nil once it was
-- destroyed and freed (the held object itself is never touched then).
function UObjects:live(held)
    if type(held) ~= "table" or type(held.print) ~= "string" or not self._env.objectPrint then return nil end
    if self._env.objectPrint(held.address) ~= held.print then return nil end
    if not UObjects.valid(held.object) then return nil end
    return held.object
end

-- Unwraps a RemoteUnrealParam/LocalUnrealParam element (has :get()) into its value.
function UObjects.unwrap(value)
    if type(value) == "userdata" or type(value) == "table" then
        local ok, inner = pcall(function() return value.get and value:get() end)
        if ok and inner ~= nil then return inner end
    end
    return value
end

-- Calls fn(element) for each element of a TArray userdata or a Lua table of elements.
function UObjects.each(array, fn)
    if array == nil then return end
    if type(array) == "table" and array.ForEach == nil then
        for _, element in ipairs(array) do fn(UObjects.unwrap(element)) end
        return
    end
    local ok = pcall(function()
        array:ForEach(function(_, element) fn(UObjects.unwrap(element)) end)
    end)
    if not ok and type(array) == "table" then
        for _, element in ipairs(array) do fn(UObjects.unwrap(element)) end
    end
end

-- A weak object pointer property (e.g. MasterPoseComponent) as a UObject, or nil.
function UObjects.weak(value)
    if value == nil then return nil end
    if UObjects.valid(value) then return value end
    local ok, object = pcall(getOf, value)
    if ok and UObjects.valid(object) then return object end
    return nil
end

-- The same answer as weak() for a TWeakObjectPtr property (MasterPoseComponent), asked the way the value really comes:
-- UE4SS hands it over as an FWeakObjectPtr userdata, which has Get() and no IsValid(), so weak() raised and caught an
-- error at every call before reaching Get() (once per pose track per capture). Get() first: a null pointer gives an
-- invalid object (nil), a set one the object. Only when Get() itself fails (a plain UObject, the fakes' form) the old
-- path answers. (1.2.28)
function UObjects.weakPtr(value)
    if value == nil then return nil end
    local ok, object = pcall(getOf, value)
    if ok then return UObjects.valid(object) and object or nil end
    return UObjects.weak(value)
end

function UObjects.text(value)
    if value == nil then return "" end
    if type(value) == "string" then return value end
    local ok, s = pcall(function() return value:ToString() end)
    if ok and type(s) == "string" then return s end
    return tostring(value)
end

-- "/Game/Dir/Asset.Asset" for an asset object, "" when none or transient: a subobject, or an object made at
-- runtime in /Engine/Transient (an outfit mod's material copies), which exists only in the game that made it.
function UObjects.assetPath(object)
    if not UObjects.valid(object) then return "" end
    local ok, full = pcall(function() return object:GetFullName() end)
    if not ok or type(full) ~= "string" then return "" end
    local path = full:match("^%S+%s+(.+)$") or full
    if path:sub(1, 1) ~= "/" or path:find(":", 1, true) then return "" end -- subobjects
    if path:sub(1, 18) == "/Engine/Transient." then return "" end
    return path
end

function UObjects.className(object)
    if not UObjects.valid(object) then return "" end
    local ok, name = pcall(function() return object:GetClass():GetFName():ToString() end)
    return ok and name or ""
end

-- FName userdata for one of the mod's own names (cached, bounded).
function UObjects:name(text)
    local cached = self._names[text]
    if cached ~= nil then return cached end
    cached = self._env.FName(text)
    if self._nameCount < MAX_NAMES then
        self._names[text] = cached
        self._nameCount = self._nameCount + 1
    end
    return cached
end

-- The comparison index of an existing name, or 0 (FNAME_Find: never adds a name to the game's table; 1.2.24).
function UObjects:findIndex(text)
    local env = self._env
    if not (env.FName and env.EFindName and env.EFindName.FNAME_Find ~= nil) then return 0 end
    local ok, index = pcall(function() return env.FName(text, env.EFindName.FNAME_Find):GetComparisonIndex() end)
    return (ok and math.type(index) == "integer") and index or 0
end

function UObjects:cachedNames()
    return self._nameCount
end

-- FName for a name another player sent (bone, socket, material parameter): looked up only, never
-- added to the engine's name pool, so a peer cannot grow it. An unknown name becomes None, which
-- matches nothing, as it should.
function UObjects:peerName(text)
    if type(text) ~= "string" or text == "" or #text > MAX_PATH then text = "None" end
    local find = self._env.EFindName and self._env.EFindName.FNAME_Find
    if find == nil then return self:name(text) end
    return self._env.FName(text, find)
end

-- "/Game/..." or "/Engine/..." object paths of plain characters only, without "..".
function UObjects.validAssetPath(path)
    if type(path) ~= "string" or #path == 0 or #path > MAX_PATH then return false end
    if not (path:sub(1, 6) == "/Game/" or path:sub(1, 8) == "/Engine/") then return false end
    return path:match("^[%w_/%-%.]+$") ~= nil and not path:find("..", 1, true)
end

-- A budget of LoadAsset calls (synchronous and slow) for one piece of work.
function UObjects:loadBudget(count)
    return { left = count }
end

-- "CH_P_EVE_09" for "/Game/Art/Character/PC/CH_P_EVE_09/CH_P_EVE_09.CH_P_EVE_09".
function UObjects.shortName(path)
    local last = path:match("([^/]+)$") or path
    return last:match("^([^%.]+)") or last
end

-- A /Script class by path, cached: a native class is never freed, so keeping it is safe. Anything else (a
-- Blueprint _C class, an asset) could be unloaded and is refused.
-- (1.2.28) Validated once, when found: it is not asked IsValid again at every use (it cannot stop being valid).
function UObjects:class(path)
    if type(path) ~= "string" or path:sub(1, 8) ~= "/Script/" then return nil end
    local cached = self._classes[path]
    if cached then return cached end
    cached = self._env.StaticFindObject(path)
    self._classes[path] = UObjects.valid(cached) and cached or nil
    return self._classes[path]
end

-- An asset of class `kind` (an ASSET_CLASSES key) by "/Game/Dir/Asset.Asset" path: already loaded,
-- else loaded now (game thread only) while `budget` lasts. Nil when the path is not allowed, the
-- object is of another class, or it cannot be found.
-- Not cached: an asset nobody references can be garbage-collected and its memory reused.
function UObjects:asset(path, kind, budget)
    if not UObjects.validAssetPath(path) then return nil end
    local object = self._env.StaticFindObject(path)
    if not UObjects.valid(object) and self._env.LoadAsset then
        if budget then
            if budget.left <= 0 then return nil end
            budget.left = budget.left - 1
        end
        if self._env.beat then self._env.beat("LoadAsset " .. UObjects.shortName(path)) end
        local ok, loaded = pcall(self._env.LoadAsset, path)
        object = ok and loaded or nil
        if not UObjects.valid(object) then object = self._env.StaticFindObject(path) end
    end
    if not UObjects.valid(object) then return nil end
    local classPath = kind and ASSET_CLASSES[kind]
    if classPath then
        local class = self:class(classPath)
        local ok, isA = pcall(function() return object:IsA(class) end)
        if not class or not ok or not isA then return nil end
    end
    return object
end

return UObjects
