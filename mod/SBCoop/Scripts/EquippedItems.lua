-- What the player has equipped in the game's own equipment menu (Escape), whatever outfit mods show on the
-- character, as the game's own meshes per character slot (look()):
--   1. what the game itself put on each slot of this character (GameMeshWatch: its NotifyBP_SetMesh), live;
--   2. for the slots it did not show yet (the mod loaded after she was dressed), the save being played on disk
--      (SaveFileEquipment): its items per ESBEquipType slot (5 nano suit, 8 hair, 10-14 accessories: 10 earrings,
--      11 glasses), each made the game's mesh by the item catalog (VanillaCatalog).
-- The in-memory save objects UE4SS can find (the controller's CurrentSaveContext / CurrentLoadContext.SaveGameData,
-- FindAllOf("SBSaveGame")) are only shown by coop_dump: in game they held nothing, or a title-screen leftover
-- (BS_Green_Suit while the menu and the save file said BS_02, 1.2.13). Game thread only.
local UObjects = require("UObjects")

local EquippedItems = {}
EquippedItems.__index = EquippedItems

EquippedItems.SLOTS = { [5] = "suit", [8] = "hair", [9] = "ponytail", [10] = "accessory 1", [11] = "accessory 2",
    [12] = "accessory 3", [13] = "accessory 4", [14] = "accessory 5" }
-- equipment slot (the save) -> character mesh slot (ESBSkelMeshSlot: 0 body, 2 hair, 9-13 SBAccSlot1-5)
EquippedItems.LOOK = { { equip = 5, mesh = 0, name = "suit" }, { equip = 8, mesh = 2, name = "hair" },
    { equip = 10, mesh = 9, name = "accessory 1" }, { equip = 11, mesh = 10, name = "accessory 2" },
    { equip = 12, mesh = 11, name = "accessory 3" }, { equip = 13, mesh = 12, name = "accessory 4" },
    { equip = 14, mesh = 13, name = "accessory 5" } }
EquippedItems.SAVE_EVERY_MS = 5000 -- the save on disk is read again at most this often
-- (1.2.28) FindAllOf("SBSaveBase") walks (every object in the game, on the game thread) that find no account id, per
-- character: then none until the next character (a level load). 1.2.27 walked again every 30 s all session.
EquippedItems.ACCOUNT_TRIES = 3
EquippedItems.ACCOUNT_RETRY_MS = 300000

local MAX_ENTRIES = 64

---@param env { FindAllOf: (fun(className: string): table|nil)|nil, GetPlayerController: (fun(): any)|nil,
---             watch: table|nil, saves: table|nil, catalog: table|nil, getenv: (fun(name: string): string|nil)|nil,
---             clock: (fun(): number)|nil }
function EquippedItems.new(env)
    return setmetatable({ _env = env, _account = nil, _accountTriedAt = -math.huge, _accountTries = 0,
        _accountCharacter = nil, _saved = nil, _savedAt = -math.huge, _savedFrom = nil }, EquippedItems)
end

local function short(path) return UObjects.shortName(path) end

local function addressOf(object)
    local ok, address = pcall(function() return object:GetAddress() end)
    return ok and address or 0
end

-- The folder of this account's saves (%LOCALAPPDATA%/SB/Saved/SaveGames/<online account id>/), or nil. The id is
-- read once from the game's save objects (as the CustomNanosuitSystem mod does).
-- (1.2.28) `character` (look()'s, or nil): a new one gives a look-up that found nothing its tries again.
function EquippedItems:_saveFolder(now, character)
    local env = self._env
    if not self._account and env.FindAllOf and character ~= nil then
        local a = addressOf(character)
        if a ~= self._accountCharacter then self._accountCharacter, self._accountTries = a, 0 end
    end
    -- past the tries, one more every ACCOUNT_RETRY_MS: a new character at the old one's address is not seen as new
    -- (review of 1.2.28), and the id is then still found, a few minutes late at most
    local due = self._accountTries < EquippedItems.ACCOUNT_TRIES and now - self._accountTriedAt >= 30000
        or now - self._accountTriedAt >= EquippedItems.ACCOUNT_RETRY_MS
    if not self._account and env.FindAllOf and due then
        self._accountTriedAt = now
        self._accountTries = self._accountTries + 1
        local ok, all = pcall(env.FindAllOf, "SBSaveBase")
        for _, save in ipairs(ok and type(all) == "table" and all or {}) do
            local id = UObjects.text(select(2, pcall(function() return save.OnlineAccountInfo.OnlineAccountID end)))
            if id:match("^%w+$") then
                self._account = id
                break
            end
        end
    end
    local local_ = env.getenv and env.getenv("LOCALAPPDATA")
    if not self._account or type(local_) ~= "string" or local_ == "" then return nil end
    return local_:gsub("[\\/]$", "") .. "/SB/Saved/SaveGames/" .. self._account .. "/"
end

-- The save slot the game names (the controller's load or save context), or nil.
function EquippedItems:_slotName()
    local controller = self._env.GetPlayerController and select(2, pcall(self._env.GetPlayerController))
    if not UObjects.valid(controller) then return nil end
    for _, field in ipairs({ "CurrentLoadContext", "CurrentSaveContext" }) do
        local context = select(2, pcall(function() return controller[field] end))
        local name = context ~= nil and UObjects.text(select(2, pcall(function() return context.SlotName end))) or ""
        if name:match("^[%w_]+$") then return name end
    end
    return nil
end

-- The save being played: slots by equipment slot and its name, or nil and why. Read at most every SAVE_EVERY_MS.
function EquippedItems:_fromSave(now, character)
    if now - self._savedAt < EquippedItems.SAVE_EVERY_MS then return self._saved, self._savedFrom end
    self._savedAt = now
    local saves = self._env.saves
    local folder = saves and self:_saveFolder(now, character)
    if not folder then
        self._saved, self._savedFrom = nil, "the save folder is not known yet"
    else
        self._saved, self._savedFrom = saves:current(folder, self:_slotName())
    end
    return self._saved, self._savedFrom
end

-- The file of the save being played (the travel dry run reads its camps), or nil and why.
function EquippedItems:savePath(now)
    local _, name = self:_fromSave(now)
    local folder = self:_saveFolder(now)
    if not folder then return nil, "the save folder is not known yet" end
    if type(name) ~= "string" or not name:match("^[%w_]+$") then return nil, tostring(name or "no save found") end
    return folder .. name .. ".sav"
end

-- The save being played (coop_dump): its slots and name, or nil and why.
function EquippedItems:saved(now) return self:_fromSave(now) end

-- The look the game's equipment menu has on `character`: { [mesh slot] = { mesh, animClass, label } }, where it
-- came from, and the items no catalog knew (sent as worn); or nil and why.
function EquippedItems:look(character, now)
    local env = self._env
    local watched = env.watch and env.watch:meshes(character)
    local saved, savedFrom = self:_fromSave(now or (env.clock and env.clock()) or 0, character)
    local look, unknown, from = {}, {}, {}
    for _, s in ipairs(EquippedItems.LOOK) do
        local seen = watched and watched[s.mesh]
        local item = saved and saved[s.equip]
        if seen then
            look[s.mesh] = { mesh = seen.mesh, animClass = seen.animClass, label = s.name .. " " .. short(seen.mesh) }
            from.game = true
        elseif item then
            local entry = env.catalog and env.catalog:item(item.alias)
            if entry then
                look[s.mesh] = { mesh = entry.mesh, animClass = entry.animClass, label = s.name .. " " .. item.alias }
                from.save = true
            else
                unknown[#unknown + 1] = s.name .. " " .. item.alias
            end
        end
    end
    if next(look) == nil then
        if not saved and not watched then return nil, tostring(savedFrom) end
        if #unknown > 0 then return nil, "no item catalog entry for " .. table.concat(unknown, ", ") end
        return nil, "nothing equipped found"
    end
    local where = {}
    if from.game then where[#where + 1] = "the game dressing you" end
    if from.save then where[#where + 1] = "the save " .. tostring(savedFrom) end
    return look, table.concat(where, " and "), unknown
end

-- Calls fn(key, value) for each pair of a TMap (this UE4SS build's TMap:ForEach, key and value wrapped in :get()).
local function eachPair(map, fn)
    local count = 0
    local ok = pcall(function()
        map:ForEach(function(key, value)
            count = count + 1
            if count <= MAX_ENTRIES then fn(UObjects.unwrap(key), UObjects.unwrap(value)) end
        end)
    end)
    return ok
end

-- { [slot] = { alias, matVar } } of the appearance slots in a USBSaveGame, or nil and why.
function EquippedItems.slotsOf(saveGame)
    if not UObjects.valid(saveGame) then return nil, "no save object" end
    local actors = select(2, pcall(function() return saveGame.DataMap_SBActor end))
    if actors == nil then return nil, "no DataMap_SBActor" end
    local slots
    local walked = eachPair(actors, function(key, actor)
        if slots or UObjects.text(key) ~= "PlayerActor" then return end
        slots = {}
        local equipment = select(2, pcall(function() return actor.Equipment end))
        if equipment == nil or not eachPair(equipment, function(slot, item)
            slot = math.tointeger(slot)
            if slot and EquippedItems.SLOTS[slot] then
                local alias = UObjects.text(select(2, pcall(function() return item.ItemAlias end)))
                local matVar = select(2, pcall(function() return item.MatVarIndex end))
                if alias ~= "" and alias ~= "None" then
                    slots[slot] = { alias = alias, matVar = math.tointeger(matVar) or 0 }
                end
            end
        end) then
            slots = nil
        end
    end)
    if not walked then return nil, "cannot walk DataMap_SBActor" end
    if not slots then return nil, "no PlayerActor equipment" end
    return slots
end

-- Every place a USBSaveGame was found, in order of preference: { name, saveGame }.
function EquippedItems:sources()
    local out = {}
    local controller = self._env.GetPlayerController and select(2, pcall(self._env.GetPlayerController))
    if UObjects.valid(controller) then
        for _, field in ipairs({ "CurrentSaveContext", "CurrentLoadContext" }) do
            local context = select(2, pcall(function() return controller[field] end))
            local saveGame = context ~= nil and select(2, pcall(function() return context.SaveGameData end)) or nil
            if UObjects.valid(saveGame) then out[#out + 1] = { name = field, saveGame = saveGame } end
        end
    end
    if self._env.FindAllOf then
        local ok, all = pcall(self._env.FindAllOf, "SBSaveGame")
        if ok and type(all) == "table" then
            for _, saveGame in ipairs(all) do
                local name = UObjects.valid(saveGame) and select(2, pcall(function() return saveGame:GetFullName() end))
                if type(name) == "string" and not name:find("Default__", 1, true) then
                    out[#out + 1] = { name = "FindAllOf " .. name, saveGame = saveGame }
                end
            end
        end
    end
    return out
end

-- The equipped appearance slots from the first source that has them: slots, source name; or nil, why.
function EquippedItems:read()
    local reasons = {}
    for _, source in ipairs(self:sources()) do
        local slots, why = EquippedItems.slotsOf(source.saveGame)
        if slots then return slots, source.name end
        reasons[#reasons + 1] = source.name .. ": " .. tostring(why)
    end
    return nil, #reasons > 0 and table.concat(reasons, "; ") or "no save object found"
end

-- "5 suit=BS_08, 8 hair=Hair_000 (colour 2)" for a dump.
function EquippedItems.describe(slots)
    local ids = {}
    for slot in pairs(slots) do ids[#ids + 1] = slot end
    table.sort(ids)
    local parts = {}
    for _, slot in ipairs(ids) do
        local s = slots[slot]
        parts[#parts + 1] = string.format("%d %s=%s%s", slot, EquippedItems.SLOTS[slot], s.alias,
            s.matVar ~= 0 and (" (colour " .. s.matVar .. ")") or "")
    end
    return #parts > 0 and table.concat(parts, ", ") or "(none)"
end

return EquippedItems
