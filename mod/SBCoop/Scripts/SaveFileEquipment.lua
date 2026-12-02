-- What the game's equipment menu had on at the last save, from the save file on disk: the newest
-- StellarBladeSaveNN.sav's DataMap_SBActor["PlayerActor"].Equipment (slot -> ItemAlias, Equiped). The in-memory save
-- objects UE4SS can find are not the current state (1.2.13 sent BS_Green_Suit from a title-screen leftover while the
-- menu and the file said BS_02), so this is the fallback until the game dresses the character again (GameMeshWatch).
--
-- File layout (UE 4.26 GVAS behind "EVAS" + uint32 1; research wf_088f3a3b-1c3, checked on the operator's save): the
-- first "Equipment" property is the player's map: FString "Equipment", FString "MapProperty", int64 size, FString
-- key type, FString value type, a guid flag byte, then int32 removed, int32 count, and per entry an int32 slot and a
-- tagged property list (name, type, int64 size, the type's header, a guid flag, the value) ending with "None".
-- Only the first READ_BYTES of the file are read; unknown properties are skipped by their size.
local SaveFileEquipment = {}
SaveFileEquipment.__index = SaveFileEquipment

SaveFileEquipment.READ_BYTES = 64 * 1024
local MAX_ENTRIES = 64
local MAX_PROPERTIES = 64

---@param open fun(path: string, mode: string): any  io.open
function SaveFileEquipment.new(open)
    return setmetatable({ _open = open }, SaveFileEquipment)
end

local Reader = {}
Reader.__index = Reader

local function reader(data, pos) return setmetatable({ data = data, pos = pos }, Reader) end

function Reader:fail(what) error({ save = what .. " at byte " .. self.pos }, 0) end

function Reader:int32()
    if self.pos + 3 > #self.data then self:fail("past the end") end
    local v = string.unpack("<i4", self.data, self.pos)
    self.pos = self.pos + 4
    return v
end

function Reader:int64()
    if self.pos + 7 > #self.data then self:fail("past the end") end
    local v = string.unpack("<i8", self.data, self.pos)
    self.pos = self.pos + 8
    return v
end

function Reader:byte()
    if self.pos > #self.data then self:fail("past the end") end
    local v = self.data:byte(self.pos)
    self.pos = self.pos + 1
    return v
end

function Reader:skip(n)
    if n < 0 or self.pos + n - 1 > #self.data then self:fail("past the end") end
    self.pos = self.pos + n
end

-- An FString: int32 length with the NUL (negative: UTF-16 characters), then the characters.
function Reader:fstring()
    local n = self:int32()
    if n == 0 then return "" end
    if n > 0 then
        if n > 4096 or self.pos + n - 1 > #self.data then self:fail("bad string") end
        local s = self.data:sub(self.pos, self.pos + n - 2)
        self.pos = self.pos + n
        return s
    end
    n = -n
    if n > 4096 or self.pos + 2 * n - 1 > #self.data then self:fail("bad string") end
    local chars = {}
    for i = 0, n - 2 do
        local c = string.unpack("<I2", self.data, self.pos + 2 * i)
        chars[#chars + 1] = c < 128 and string.char(c) or "?"
    end
    self.pos = self.pos + 2 * n
    return table.concat(chars)
end

-- One tagged property: name, type, and (for the two it reads) its value; nil name at "None".
function Reader:property()
    local name = self:fstring()
    if name == "None" then return nil end
    local kind = self:fstring()
    local size = self:int64()
    if size < 0 or size > #self.data then self:fail("bad size") end
    local bool = nil
    if kind == "StructProperty" then
        self:fstring()
        self:skip(16)
    elseif kind == "BoolProperty" then
        bool = self:byte() ~= 0
    elseif kind == "ByteProperty" or kind == "EnumProperty" or kind == "ArrayProperty" or kind == "SetProperty" then
        self:fstring()
    elseif kind == "MapProperty" then
        self:fstring()
        self:fstring()
    end
    if self:byte() ~= 0 then self:skip(16) end -- a property guid
    local value = nil
    if kind == "NameProperty" or kind == "StrProperty" then
        local start = self.pos
        value = self:fstring()
        self.pos = start + size
    else
        self:skip(size)
    end
    return name, kind, bool ~= nil and bool or value
end

-- { [slot] = { alias, equiped } } from a save file's bytes, or nil and why.
function SaveFileEquipment.parse(data)
    if type(data) ~= "string" or data:sub(1, 4) ~= "EVAS" then return nil, "not a Stellar Blade save" end
    local at = data:find("\10\0\0\0Equipment\0\12\0\0\0MapProperty\0", 1, true)
    if not at then return nil, "no Equipment map in the first bytes" end
    local ok, result = pcall(function()
        local r = reader(data, at)
        r:fstring() -- Equipment
        r:fstring() -- MapProperty
        r:int64()
        r:fstring() -- the key type (IntProperty)
        local valueType = r:fstring()
        if valueType ~= "StructProperty" then r:fail("not a map of structs") end
        if r:byte() ~= 0 then r:skip(16) end
        r:int32() -- removed entries
        local count = r:int32()
        if count < 0 or count > MAX_ENTRIES then r:fail("bad entry count") end
        local slots = {}
        for _ = 1, count do
            local slot = r:int32()
            local entry = {}
            for _ = 1, MAX_PROPERTIES do
                local name, _, value = r:property()
                if not name then break end
                if name == "ItemAlias" then entry.alias = value end
                if name == "Equiped" then entry.equiped = value == true end
            end
            if type(entry.alias) == "string" and entry.alias ~= "" and entry.alias ~= "None" then slots[slot] = entry end
        end
        return slots
    end)
    if ok then return result end
    if type(result) == "table" and result.save then return nil, result.save end
    return nil, tostring(result)
end

-- "5=BS_02*, 8=Hair_000" (* where the save says equipped) for a dump.
function SaveFileEquipment.describe(slots)
    local ids = {}
    for slot in pairs(slots or {}) do ids[#ids + 1] = slot end
    table.sort(ids)
    local parts = {}
    for _, slot in ipairs(ids) do
        parts[#parts + 1] = string.format("%d=%s%s", slot, tostring(slots[slot].alias), slots[slot].equiped and "*" or "")
    end
    return #parts > 0 and table.concat(parts, ", ") or "(none)"
end

-- When the save's playthrough was started (NewGameCreateTime, int64 ticks: the save's first property), or nil.
function SaveFileEquipment.createdAt(data)
    if type(data) ~= "string" then return nil end
    local tag = "NewGameCreateTime\0\14\0\0\0Int64Property\0"
    local at = data:find(tag, 1, true)
    if not at then return nil end
    local ok, size, flag, value = pcall(string.unpack, "<i8Bi8", data, at + #tag)
    if ok and size == 8 and flag == 0 then return value end
    return nil
end

-- The first READ_BYTES of `path`, or nil.
function SaveFileEquipment:_head(path)
    local ok, file = pcall(self._open, path, "rb")
    if not ok or not file then return nil end
    local data = nil
    pcall(function() data = file:read(SaveFileEquipment.READ_BYTES) end)
    pcall(function() file:close() end)
    return type(data) == "string" and data or nil
end

-- Reads `path`; slots or nil and why.
function SaveFileEquipment:read(path)
    local data = self:_head(path)
    -- by its file name only: the folder holds your Windows user and account id
    if not data then return nil, "cannot read " .. tostring(tostring(path):match("[^\\/]*$")) end
    return SaveFileEquipment.parse(data)
end

SaveFileEquipment.MAX_SAVES = 20 -- StellarBladeSave00 .. 19

-- The equipment of the save being played, from `dir` (ending with a separator): the slot the game names
-- (`slotName`, from the player controller's save and load contexts) when it reads, else the save whose playthrough
-- was started last (StellarBladeSave00 is often an old one). Slots and the save's name, or nil and why.
function SaveFileEquipment:current(dir, slotName)
    if type(slotName) == "string" and slotName:match("^[%w_]+$") then
        local slots = self:read(dir .. slotName .. ".sav")
        if slots then return slots, slotName end
    end
    local best, bestTime, bestName = nil, nil, nil
    for i = 0, SaveFileEquipment.MAX_SAVES - 1 do
        local name = string.format("StellarBladeSave%02d", i)
        local data = self:_head(dir .. name .. ".sav")
        local created = data and SaveFileEquipment.createdAt(data)
        if created and (bestTime == nil or created > bestTime) then best, bestTime, bestName = data, created, name end
    end
    if not best then return nil, "no save found in your save folder" end
    local slots, why = SaveFileEquipment.parse(best)
    if not slots then return nil, bestName .. ": " .. tostring(why) end
    return slots, bestName
end

return SaveFileEquipment
