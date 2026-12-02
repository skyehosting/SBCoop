-- A Stellar Blade save file as the game writes it: UE 4.26 tagged properties (GVAS) behind "EVAS" + uint32 1, its
-- first property NewGameCreateTime, then the player's Equipment map (slot -> ItemAlias, Equiped, a struct, MatVarIndex),
-- as SaveFileEquipment reads it (checked there against the operator's real save).
local FakeSave = {}

local function fstr(s) return string.pack("<i4", #s + 1) .. s .. "\0" end
FakeSave.fstring = fstr

-- An FString saved as UTF-16 (negative length), as the game does for text that is not ASCII.
local function utf16(s) return string.pack("<i4", -(#s + 1)) .. s:gsub(".", "%0\0") .. "\0\0" end

local function tagged(name, kind, value)
    return fstr(name) .. fstr(kind) .. string.pack("<i8", #value) .. "\0" .. value
end

-- a struct property: its struct's name and a 16-byte guid come before the guid flag
local function struct(name, structName, value)
    return fstr(name) .. fstr("StructProperty") .. string.pack("<i8", #value) .. fstr(structName) .. string.rep("\0", 16)
        .. "\0" .. value
end

-- a bool property: no value bytes (size 0), the value in its header
local function boolean(name, on)
    return fstr(name) .. fstr("BoolProperty") .. string.pack("<i8", 0) .. (on and "\1" or "\0") .. "\0"
end

---@param created integer  NewGameCreateTime (when the playthrough was started)
---@param entries table    { { slot, alias, equiped, matVar }, ... }
---@param wide boolean|nil the aliases saved as UTF-16
-- The camp records a save holds (1.2.21, SaveCamps): the camp screens' red-dot entries { { alias, parent }, ... }
-- (parent CampIndicator or TeleportCamp) and zone env rows { { alias, state }, ... } (state Active, None, Deactive).
function FakeSave.camps(dots, envs)
    local out = ""
    for _, d in ipairs(dots or {}) do
        out = out .. tagged("DotAlias", "NameProperty", fstr(d[1]))
            .. fstr("DotState") .. fstr("EnumProperty") .. string.pack("<i8", 4) .. fstr("ESBRedDotState") .. "\0"
            .. fstr("ESBRedDotState_New") .. tagged("ParentDotAlias", "NameProperty", fstr(d[2])) .. fstr("None")
    end
    for _, e in ipairs(envs or {}) do
        out = out .. tagged("EnvStateSlotTag", "IntProperty", string.pack("<i4", 0))
            .. fstr("EnvActiveState") .. fstr("EnumProperty") .. string.pack("<i8", 4) .. fstr("ESBZoneEnvActiveState")
            .. "\0" .. fstr("ESBENV_State_" .. e[2]) .. tagged("EnvAlias", "NameProperty", fstr(e[1])) .. fstr("None")
    end
    return out
end

---@param extra string|nil  more properties (FakeSave.camps) before the end
function FakeSave.file(created, entries, wide, extra)
    local map = string.pack("<i4i4", 0, #entries)
    for _, e in ipairs(entries) do
        map = map .. string.pack("<i4", e[1]) .. tagged("ItemAlias", "NameProperty", wide and utf16(e[2]) or fstr(e[2]))
            .. boolean("Equiped", e[3]) .. struct("SomeStruct", "Guid", string.rep("\7", 24))
            .. tagged("MatVarIndex", "IntProperty", string.pack("<i4", e[4] or 0)) .. fstr("None")
    end
    local equipment = fstr("Equipment") .. fstr("MapProperty") .. string.pack("<i8", #map) .. fstr("IntProperty")
        .. fstr("StructProperty") .. "\0" .. map
    return "EVAS" .. string.pack("<I4", 1) .. "GVAS" .. string.rep("\0", 40) .. fstr("/Script/SB.SBSaveGame")
        .. fstr("NewGameCreateTime") .. fstr("Int64Property") .. string.pack("<i8Bi8", 8, 0, created)
        .. tagged("PlayTime", "FloatProperty", string.pack("<f", 12.5)) .. equipment .. (extra or "") .. fstr("None")
end

-- The entries of FakeSave.file from an equipment table { [slot] = { alias, equiped, matVar } } (Builder.EQUIPPED).
function FakeSave.entries(equipment)
    local slots = {}
    for slot in pairs(equipment) do slots[#slots + 1] = slot end
    table.sort(slots)
    local out = {}
    for _, slot in ipairs(slots) do
        local e = equipment[slot]
        out[#out + 1] = { slot, e.alias, e.equiped ~= false, e.matVar }
    end
    return out
end

return FakeSave
