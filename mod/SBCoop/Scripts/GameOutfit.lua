-- What others see of you: the outfit the game's own equipment menu has on (nano suit, hair, earrings, glasses),
-- whatever outfit mods show on your character here, so you can keep your mods while everyone sees the game's items.
-- coop_outfit worn (or Config.SendGameOutfit = false) sends what you wear instead.
--
-- The appearance document is read from your character as usual (AppearanceReader), then rewritten here before it
-- is sent: the body gets the suit's game mesh, the hair and accessory slots theirs, each with its own materials, no
-- hidden sections and its own cloth; parts an outfit mod added to the character (a mesh outside the game's
-- /Game/Art and /Game/DLC folders that is none of the game's own slots) are hidden. Your pose still comes from the
-- skeleton you wear: every receiver matches its bones by name. What the game has on: EquippedItems:look (what the
-- game itself put on you, else the save being played). A mod that replaces a stock asset in place (same path)
-- cannot be told apart: a receiver without that mod sees the stock asset anyway.
local UObjects = require("UObjects")

local GameOutfit = {}
GameOutfit.__index = GameOutfit

GameOutfit.SETTING = "outfit" -- settings.txt: outfit=game | outfit=worn

-- the character's mesh slots besides the body that are swapped (ESBSkelMeshSlot): hair, accessories 1-5
local SLOTS = { { mesh = 2, name = "hair" }, { mesh = 9, name = "accessory 1" }, { mesh = 10, name = "accessory 2" },
    { mesh = 11, name = "accessory 3" }, { mesh = 12, name = "accessory 4" }, { mesh = 13, name = "accessory 5" } }

local function stock(path)
    return type(path) == "string" and (path:sub(1, 10) == "/Game/Art/" or path:sub(1, 9) == "/Game/DLC")
end

local function short(path) return UObjects.shortName(path) end

---@param deps { equipped: table, settings: table, config: table, log: table }
function GameOutfit.new(deps)
    return setmetatable({ _d = deps, _report = nil, _said = nil }, GameOutfit)
end

function GameOutfit:enabled()
    local mode = self._d.settings:get(GameOutfit.SETTING)
    if mode == "game" then return true end
    if mode == "worn" then return false end
    return self._d.config.SendGameOutfit ~= false
end

-- coop_outfit game | worn
function GameOutfit:setEnabled(on)
    self._d.settings:set(GameOutfit.SETTING, on and "game" or "worn")
    self._d.settings:save()
    self._report = nil
end

-- What the last rewrite did (coop_outfit, coop_dump): a table, or nil before the first.
function GameOutfit:report() return self._report end

local function swap(c, mesh)
    c.mesh = mesh
    c.materials = {}
    c.hiddenSections = nil
    c.clothOff = nil
    c.physics = ""
end

-- Rewrites `doc` (AppearanceReader:read) to the game's outfit. parts[i] (the same index as doc.components) =
-- { slot = the game's mesh slot it is, or nil; own = it belongs to the character, not an attached actor }.
function GameOutfit:apply(doc, parts, character, now)
    if not self:enabled() or type(doc) ~= "table" or not doc.components[1] then return nil end
    local report = { source = nil, swapped = {}, kept = {}, hidden = {}, unknown = {} }
    self._report = report
    local look, source, unknown = self._d.equipped:look(character, now)
    if not look then
        report.problem = "what the game has equipped is not known (" .. tostring(source) .. "): sending what you wear"
        return self:_tell(report)
    end
    report.source = source
    report.unknown = unknown or {}
    parts = parts or {}

    -- the suit: the body and the skeleton every receiver builds it on
    local suit = look[0]
    if suit then
        local body = doc.components[1]
        if body.mesh ~= suit.mesh then
            report.swapped[#report.swapped + 1] = string.format("%s instead of %s", suit.label, short(body.mesh))
            swap(body, suit.mesh)
            if doc.tracks[0] then doc.tracks[0].mesh = suit.mesh end
        else
            report.kept[#report.kept + 1] = suit.label
        end
    end

    -- hair and accessories, by the game's mesh slot
    local byMeshSlot = {}
    for i, p in pairs(parts) do
        if p.slot ~= nil and (byMeshSlot[p.slot] == nil or i < byMeshSlot[p.slot]) then byMeshSlot[p.slot] = i end
    end
    for _, s in ipairs(SLOTS) do
        local want, i = look[s.mesh], byMeshSlot[s.mesh]
        if want and i then
            local c = doc.components[i]
            if c.kind == "SK" and c.mesh ~= want.mesh then
                report.swapped[#report.swapped + 1] = string.format("%s instead of %s", want.label, short(c.mesh))
                swap(c, want.mesh)
                if want.animClass then c.animClass = want.animClass end
                if c.follow and c.follow > 0 and doc.tracks[c.follow] then doc.tracks[c.follow].mesh = want.mesh end
            else
                report.kept[#report.kept + 1] = want.label
            end
        end
    end

    -- what an outfit mod added to the character: not one of the game's slots, and not a stock mesh
    for i = 2, #doc.components do
        local p = parts[i]
        local c = doc.components[i]
        if p and p.own and p.slot == nil and not stock(c.mesh) and c.visible then
            c.visible = false
            report.hidden[#report.hidden + 1] = short(c.mesh)
        end
    end
    return self:_tell(report)
end

-- One UE4SS.log line each time what is sent changes.
function GameOutfit:_tell(report)
    local parts = {}
    if report.problem then parts[#parts + 1] = report.problem end
    if #report.swapped > 0 then parts[#parts + 1] = table.concat(report.swapped, "; ") end
    if #report.hidden > 0 then parts[#parts + 1] = "hidden (outfit mod parts): " .. table.concat(report.hidden, ", ") end
    if #report.unknown > 0 then parts[#parts + 1] = "not in the catalog, sent as worn: " .. table.concat(report.unknown, ", ") end
    local line = table.concat(parts, " | ")
    if line ~= "" and line ~= self._said then
        self._said = line
        self._d.log:info("others see the game's outfit (%s): %s", tostring(report.source or "-"), line)
    end
    return report
end

-- Lines for coop_outfit and coop_dump.
function GameOutfit:describe()
    local lines = { "  outfit others see: " .. (self:enabled() and "the game's (coop_outfit worn: what you wear)"
        or "what you wear (coop_outfit game: the game's)") }
    local r = self._report
    if r then
        if r.problem then lines[#lines + 1] = "  " .. r.problem end
        if r.source then lines[#lines + 1] = "  equipped items from: " .. r.source end
        for _, s in ipairs(r.swapped) do lines[#lines + 1] = "  sent: " .. s end
        for _, s in ipairs(r.kept) do lines[#lines + 1] = "  as worn (already the game's): " .. s end
        for _, s in ipairs(r.hidden) do lines[#lines + 1] = "  hidden (an outfit mod's part): " .. s end
        for _, s in ipairs(r.unknown) do lines[#lines + 1] = "  not in the catalog, sent as worn: " .. s end
    end
    return lines
end

return GameOutfit
