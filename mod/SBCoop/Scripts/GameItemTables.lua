-- The game's own item tables (/Game/Local/Data, names from SB-Win64-Shipping.exe), read through the engine's
-- DataTableFunctionLibrary: an ItemTable row (its name is the item alias, BS_08) names its EquipmentTable rows
-- (EquipmentAlias, EquipmentAlias2), and an EquipmentTable row has the mesh (MountingResourcePath), its animation
-- blueprint (AnimAssetPath), material group, socket and the slots it hides. Game thread only.
local UObjects = require("UObjects")

local GameItemTables = {}
GameItemTables.__index = GameItemTables

GameItemTables.ITEMS = "/Game/Local/Data/ItemTable.ItemTable"
GameItemTables.EQUIPMENT = "/Game/Local/Data/EquipmentTable.EquipmentTable"
GameItemTables.MATERIALS = "/Game/Local/Data/EquipmentMaterialTable.EquipmentMaterialTable"
GameItemTables.LIBRARY = "/Script/Engine.Default__DataTableFunctionLibrary"

---@param env { StaticFindObject: fun(path: string): any, LoadAsset: (fun(path: string): any)|nil }
---@param objects table  UObjects (FNames for the column names)
function GameItemTables.new(env, objects)
    return setmetatable({ _env = env, _objects = objects }, GameItemTables)
end

function GameItemTables:_table(path)
    local found = self._env.StaticFindObject(path)
    if UObjects.valid(found) or not self._env.LoadAsset then return UObjects.valid(found) and found or nil end
    local ok, loaded = pcall(self._env.LoadAsset, path)
    if ok and UObjects.valid(loaded) then return loaded end
    found = self._env.StaticFindObject(path)
    return UObjects.valid(found) and found or nil
end

-- { [rowName] = { [column] = text } } for the given columns, and the row count; or nil and why.
function GameItemTables:rows(path, columns)
    local lib = self._env.StaticFindObject(GameItemTables.LIBRARY)
    if not UObjects.valid(lib) then return nil, "no DataTableFunctionLibrary" end
    local dataTable = self:_table(path)
    if not dataTable then return nil, "table not loaded" end
    local params = {}
    if not pcall(function() lib:GetDataTableRowNames(dataTable, params) end) then return nil, "GetDataTableRowNames failed" end
    local names = {}
    UObjects.each(params.OutRowNames, function(n) names[#names + 1] = UObjects.text(n) end)
    local out = {}
    for _, name in ipairs(names) do out[name] = {} end
    for _, column in ipairs(columns) do
        local ok, values = pcall(function() return lib:GetDataTableColumnAsString(dataTable, self._objects:name(column)) end)
        if ok then
            local i = 0
            UObjects.each(values, function(v)
                i = i + 1
                if names[i] then out[names[i]][column] = UObjects.text(v) end
            end)
        end
    end
    return out, #names
end

-- "Type=Body MountingResourcePath=..." with the columns in the given order (absent and empty ones left out).
function GameItemTables.describe(row, columns)
    local parts = {}
    for _, column in ipairs(columns) do
        if row[column] ~= nil and row[column] ~= "" then parts[#parts + 1] = column .. "=" .. row[column] end
    end
    return table.concat(parts, " ")
end

return GameItemTables
