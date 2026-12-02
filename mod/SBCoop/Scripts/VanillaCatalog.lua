-- The game's own mesh for each item alias (BS_08 -> its nano suit mesh), from the vanilla catalog the
-- CustomNanosuitSystem mod (DekCNS) keeps beside the game: SB/Content/Paks/~mods/CustomNanosuitSystem/Cosmetics/
-- DekCNS-Default*.dekcns.json, where UniqueFitID is the game's item alias, OutfitPaths[1] the stock mesh,
-- PonyPhysics a suit's ponytail physics asset and AnimationBP a hair's or earring's animation blueprint. Only
-- those fields are read. Without that mod nothing is known, and the outfit goes out as worn.
local Json = require("Json")
local UObjects = require("UObjects")

local VanillaCatalog = {}
VanillaCatalog.__index = VanillaCatalog

VanillaCatalog.FILES = { "DekCNS-DefaultOutfitsEve.dekcns.json", "DekCNS-DefaultHairs.dekcns.json",
    "DekCNS-DefaultEarrings.dekcns.json", "DekCNS-DefaultAccessories.dekcns.json" }
VanillaCatalog.MAX_BYTES = 4 * 1024 * 1024 -- per file
local KINDS = { Body = "suit", Hair = "hair", Ears = "earrings", Eyes = "glasses", Face = "face" }

-- The catalog folder of a game install, from the mod's own folder (...\SB\Binaries\Win64\ue4ss\Mods\SBCoop\), or nil.
function VanillaCatalog.folderFor(modDir)
    local sb = type(modDir) == "string" and modDir:match("^(.*[\\/])Binaries[\\/]") or nil
    return sb and (sb .. "Content/Paks/~mods/CustomNanosuitSystem/Cosmetics/") or nil
end

---@param folder string|nil  the catalog folder, ending with a separator (nil: no catalog)
---@param open fun(path: string, mode: string): any  opens a file for reading (io.open; tests pass a fake)
---@param log table
function VanillaCatalog.new(folder, open, log)
    local catalog = setmetatable({ _folder = folder, _open = open, _log = log, _items = nil, _count = 0, _files = 0 },
        VanillaCatalog)
    return catalog
end

local function readAll(file)
    local parts, size = {}, 0
    for line in file:lines() do
        size = size + #line + 1
        if size > VanillaCatalog.MAX_BYTES then return nil end
        parts[#parts + 1] = line
    end
    return table.concat(parts, "\n")
end

-- The launch read (1.2.28), from Bootstrap.start as the mod loads: the read and the pure-Lua decode of ~170 KB took
-- 11-87 ms on the game thread at the first full appearance read in play. Kept only when every file was there and
-- read, the result a later read would give. Else (a file missing, being written, unreadable, or the read failing) it
-- is dropped, and the first use in play reads the catalog as before 1.2.28. -> self.
function VanillaCatalog:preload()
    if not self._folder then return self end
    local ok = pcall(self.load, self)
    if ok and self._files == #VanillaCatalog.FILES then return self end
    self._items, self._count, self._files = nil, 0, 0
    return self
end

-- Reads the catalog the first time it is needed; the number of items known.
function VanillaCatalog:load()
    if self._items then return self._count end
    self._items = {}
    if not self._folder then return 0 end
    for _, name in ipairs(VanillaCatalog.FILES) do
        local ok, file = pcall(self._open, self._folder .. name, "r")
        if ok and file then
            local text = readAll(file)
            pcall(function() file:close() end)
            local list, why = Json.decode(text)
            if type(list) == "table" then
                self._files = self._files + 1
                for _, entry in ipairs(list) do self:_add(entry) end
            else
                self._log:warnOnce("catalog:" .. name, "cannot read the item catalog %s: %s", name, tostring(why or "too big"))
            end
        end
    end
    if self._count > 0 then
        self._log:info("item catalog: %d of the game's own items known (%d files)", self._count, self._files)
    end
    return self._count
end

function VanillaCatalog:_add(entry)
    if type(entry) ~= "table" or type(entry.UniqueFitID) ~= "string" then return end
    if entry.CharacterID ~= nil and entry.CharacterID ~= "Eve" then return end -- Lily's, Adam's, the drone's
    local mesh = type(entry.OutfitPaths) == "table" and entry.OutfitPaths[1]
    if type(mesh) ~= "string" or not UObjects.validAssetPath(mesh) then return end
    local item = { kind = KINDS[entry.FitMeshType] or "other", mesh = mesh }
    if type(entry.PonyPhysics) == "string" and UObjects.validAssetPath(entry.PonyPhysics) then
        item.ponyPhysics = entry.PonyPhysics
    end
    if type(entry.AnimationBP) == "string" and entry.AnimationBP ~= "" then
        local class = entry.AnimationBP:match("_C$") and entry.AnimationBP or (entry.AnimationBP .. "_C")
        if UObjects.validAssetPath(class) then item.animClass = class end
    end
    if not self._items[entry.UniqueFitID] then self._count = self._count + 1 end
    self._items[entry.UniqueFitID] = item
end

-- { kind, mesh, ponyPhysics?, animClass? } for an item alias, or nil.
function VanillaCatalog:item(alias)
    self:load()
    return self._items[alias]
end

return VanillaCatalog
