-- The camps a Stellar Blade save has found, per world (1.2.21, the cross-level travel dry run): read from the save
-- file on disk, never written. The save has no "visited" list (research 2026-11-30, .toolkit/plans/
-- cross-level-tp-research.md); the signals it does have:
--   * UIStorage.RedDotArray: the camp list's entries, DotAlias with ParentDotAlias CampIndicator or TeleportCamp
--     (e.g. DED10_Camp_03): the camps the game's own camp screens show;
--   * ZoneEnvStorage rows: EnvActiveState ESBENV_State_Active then EnvAlias (e.g. DED10_EnvS_084): the activated
--     objects, camps among them (what the game's own camp list reads).
-- Each alias names its world by its prefix (Xion_, DED10_, WLA_...). A save is UE 4.26 GVAS: a property is an FString
-- name, an FString type, an int64 size, a guid flag byte, then (for Name and Str properties) its FString value. Pure Lua.
local SaveCamps = {}

-- World alias by camp or env alias prefix, longest first where one prefix starts another (DEDA before DED, MET before ME).
SaveCamps.PREFIXES = {
    { "Xion", "Xion" }, { "DEDA", "DEDA" }, { "DED", "DrownedEidosDistrict" }, { "WLA", "WasteLandA" },
    { "WLB", "WasteLandB" }, { "MET", "Metropolitan" }, { "ME", "MatrixEleven" }, { "SE", "SpaceElevator" },
    { "ATL", "AltesLab" }, { "AYL", "AbyssLab" }, { "Nest", "Nest" }, { "ARD", "Arden" },
}
SaveCamps.CAMP_PARENTS = { CampIndicator = true, TeleportCamp = true }

-- The world an alias belongs to ("DED10_Camp_03" -> "DrownedEidosDistrict"), or nil.
function SaveCamps.worldOf(alias)
    for _, p in ipairs(SaveCamps.PREFIXES) do
        local rest = alias:sub(#p[1] + 1, #p[1] + 1)
        if alias:sub(1, #p[1]) == p[1] and (rest == "_" or rest:match("%d")) then return p[2] end
    end
    return nil
end

-- An FString at `pos`: its text (ASCII; UTF-16 ones are skipped) and the position after it, or nil.
local function fstring(data, pos)
    if pos + 3 > #data then return nil end
    local len = string.unpack("<i4", data, pos)
    pos = pos + 4
    if len == 0 then return "", pos end
    if len > 0 then
        if len > 1024 or pos + len - 1 > #data then return nil end
        return data:sub(pos, pos + len - 2), pos + len
    end
    len = -len
    if len > 1024 or pos + 2 * len - 1 > #data then return nil end
    return "", pos + 2 * len
end

-- The value of the Name or Str property whose name FString starts at `pos`, or nil.
local function stringValue(data, pos)
    local _, p = fstring(data, pos)
    if not p then return nil end
    local kind
    kind, p = fstring(data, p)
    if kind ~= "NameProperty" and kind ~= "StrProperty" then return nil end
    p = p + 8 + 1 -- int64 size, guid flag
    return (fstring(data, p))
end

-- Every position of the property named `name` (its FString's start), in file order.
local function positions(data, name)
    local tag = string.pack("<i4", #name + 1) .. name .. "\0"
    local list, at = {}, 1
    while true do
        local s = data:find(tag, at, true)
        if not s then break end
        list[#list + 1] = s
        at = s + #tag
    end
    return list
end

-- { camps = { alias, ... }, teleport = { [alias] = true }, active = { alias, ... }, worlds = { [world] = { camps =
-- {...}, active = n } } } from a save file's bytes, or nil and why.
function SaveCamps.parse(data)
    if type(data) ~= "string" or data:sub(1, 4) ~= "EVAS" then return nil, "not a Stellar Blade save" end
    local out = { camps = {}, teleport = {}, active = {}, worlds = {} }
    local function world(alias)
        local w = SaveCamps.worldOf(alias)
        if not w then return nil end
        out.worlds[w] = out.worlds[w] or { camps = {}, active = 0 }
        return out.worlds[w]
    end
    -- the camp screens' entries: each ParentDotAlias pairs with the DotAlias before it
    local dots, parents = positions(data, "DotAlias"), positions(data, "ParentDotAlias")
    local seen, d = {}, 1
    for _, p in ipairs(parents) do
        while dots[d + 1] and dots[d + 1] < p do d = d + 1 end
        local parent = stringValue(data, p)
        local alias = dots[d] and dots[d] < p and stringValue(data, dots[d])
        if parent and SaveCamps.CAMP_PARENTS[parent] and alias and alias:match("^[%w_]+$") then
            if parent == "TeleportCamp" then out.teleport[alias] = true end
            if not seen[alias] then
                seen[alias] = true
                out.camps[#out.camps + 1] = alias
                local w = world(alias)
                if w then w.camps[#w.camps + 1] = alias end
            end
        end
    end
    -- the activated env rows: an Active state, then the row's EnvAlias
    local aliases = positions(data, "EnvAlias")
    local a = 1
    for _, p in ipairs(positions(data, "EnvActiveState")) do
        local s, _, state = data:find("(ESBENV_State_%a+)", p + 18)
        if not s or s - p > 120 then state = nil end -- the value belongs to this property's own header
        while aliases[a] and aliases[a] < p do a = a + 1 end
        if state == "ESBENV_State_Active" and aliases[a] and aliases[a] - p < 400 then
            local alias = stringValue(data, aliases[a])
            if alias and alias:match("^[%w_]+$") then
                out.active[#out.active + 1] = alias
                local w = world(alias)
                if w then w.active = w.active + 1 end
            end
        end
    end
    return out
end

return SaveCamps
