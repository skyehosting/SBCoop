-- The meshes the game itself puts on your character, slot by slot, whatever an outfit mod puts on afterwards.
--
-- The game calls Eve's NotifyBP_SetMesh(ESBSkelMeshSlot) every time it dresses her (a level load, a respawn, a change
-- in the equipment menu). The CustomNanosuitSystem mod hooks the same event but only marks the time there: it puts
-- its own mesh on later, from a poll every 0.25 s (research wf_088f3a3b-1c3: DekCNS main.lua:930-932, 841-868). So
-- right after the event (UE4SS runs a hook on a Blueprint function after it ran) the slot holds the game's own
-- choice. Kept only when it is a stock mesh (/Game/Art, /Game/DLC: an outfit mod's own mesh never is), per
-- character: the game dresses a new character while it spawns, before the tick sees it, so what is seen is kept by
-- character, and a character nothing was seen for (the mod loaded after it was dressed) falls back to the save file.
--
-- The hook's callback does as little as possible (two reads). It is registered once your character exists, and again
-- when a new character appears (the Blueprint class can be loaded again with a level). Config.WatchGameMeshes off:
-- nothing is registered.
local UObjects = require("UObjects")

local GameMeshWatch = {}
GameMeshWatch.__index = GameMeshWatch

GameMeshWatch.FUNCTION =
    "/Game/Art/Character/PC/CH_P_EVE_01/Blueprints/CH_P_EVE_01_Blueprint.CH_P_EVE_01_Blueprint_C:NotifyBP_SetMesh"
GameMeshWatch.RETRY_MS = 2000
local MAX_CHARACTERS = 4

local function addressOf(object)
    local ok, a = pcall(function() return object:GetAddress() end)
    return ok and type(a) == "number" and a or 0
end

local function stock(path)
    return type(path) == "string" and (path:sub(1, 10) == "/Game/Art/" or path:sub(1, 9) == "/Game/DLC")
end

---@param deps { registerHook: function|nil, unregisterHook: function|nil, log: table }
function GameMeshWatch.new(deps)
    return setmetatable({ _d = deps, _current = 0, _byCharacter = {}, _order = {}, _ids = nil, _triedAt = -math.huge,
        seen = 0 }, GameMeshWatch)
end

-- From the tick: registers the hook once a character exists, again for a new character. Cheap when nothing changed.
function GameMeshWatch:ensure(character, now)
    local address = addressOf(character)
    if address == 0 then return end
    if address ~= self._current then
        self._current = address
        -- only this character's are kept (the old ones went with their levels; it may have been dressed already)
        for i = #self._order, 1, -1 do
            if self._order[i] ~= address then
                self._byCharacter[self._order[i]] = nil
                table.remove(self._order, i)
            end
        end
        if self._ids then
            self:_unregister()
            self._triedAt = -math.huge
        end
    end
    if self._ids or type(self._d.registerHook) ~= "function" then return end
    if now - self._triedAt < GameMeshWatch.RETRY_MS then return end
    self._triedAt = now
    local ok, pre, post = pcall(self._d.registerHook, GameMeshWatch.FUNCTION, function(context, slot)
        self:_onSetMesh(context, slot)
    end)
    if ok then
        self._ids = { pre, post }
    else
        self._d.log:warnOnce("mesh-watch", "cannot watch the game dressing your character (%s); the save file stands in",
            tostring(pre))
    end
end

function GameMeshWatch:_unregister()
    local ids = self._ids
    self._ids = nil
    if ids and type(self._d.unregisterHook) == "function" and ids[1] ~= nil then
        pcall(self._d.unregisterHook, GameMeshWatch.FUNCTION, ids[1], ids[2])
    end
end

-- The hook: the game just put a mesh on `slot` of `context` (a character). Only reads.
function GameMeshWatch:_onSetMesh(context, slotParam)
    local character = UObjects.unwrap(context)
    local slot = math.tointeger(UObjects.unwrap(slotParam))
    local address = addressOf(character)
    if slot == nil or address == 0 then return end
    local ok, component = pcall(function() return character:GetSBSkeletalMeshComponent(slot) end)
    if not ok or not UObjects.valid(component) then return end
    local path = UObjects.assetPath(select(2, pcall(function() return component.SkeletalMesh end)))
    if not stock(path) then return end -- an outfit mod's mesh: not the game's choice
    local animClass = UObjects.assetPath(select(2, pcall(function() return component.AnimClass end)))
    local meshes = self._byCharacter[address]
    if not meshes then
        meshes = {}
        self._byCharacter[address] = meshes
        self._order[#self._order + 1] = address
        while #self._order > MAX_CHARACTERS do
            self._byCharacter[table.remove(self._order, 1)] = nil
        end
    end
    meshes[slot] = { mesh = path, animClass = animClass ~= "" and animClass or nil }
    self.seen = self.seen + 1
end

-- { [mesh slot] = { mesh, animClass } } the game put on `character`, or nil (nothing seen for it).
function GameMeshWatch:meshes(character)
    local meshes = self._byCharacter[addressOf(character)]
    if meshes == nil or next(meshes) == nil then return nil end
    return meshes
end

function GameMeshWatch:registered() return self._ids ~= nil end

return GameMeshWatch
