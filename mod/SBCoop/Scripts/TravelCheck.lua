-- The cross-level travel dry run (1.2.21): what a travel to another level would do and whether every guard would let
-- it, without travelling. Nothing here calls the game's travel or writes anything; it reads:
--   * SBTravel_Probe (the DLL): the game exe's build pin, then the client and world state a travel is guarded on;
--   * your save file on disk (SaveCamps): the camps you have found, per world (the "visited" check);
--   * the world the game says you are in (client+0x60, an FName) against the world names, which checks the level to
--     world table below on your own level.
-- The plan it describes (research 2026-11-30, .toolkit/plans/cross-level-tp-research.md): the game's own fast travel to
-- a camp you have found in the other player's world, then the same-level tp next to them.
local SaveCamps = require("SaveCamps")

local TravelCheck = {}
TravelCheck.__index = TravelCheck

-- Persistent level (GetCurrentLevelName, any case) -> world alias, from the third-party notes (worlds.lua map paths);
-- the dry run checks the row of the level you are on against the game's own current world.
TravelCheck.LEVEL_WORLDS = {
    e04 = "Xion", f02 = "DrownedEidosDistrict", f01 = "DEDA", e03_wasteland_p = "WasteLandA",
    e05_greatdesert_p = "WasteLandB", b07 = "SpaceElevator", c05 = "Nest", matrix_xi = "MatrixEleven",
    abysslab_p = "AbyssLab", alteslab_p = "AltesLab", ard_p = "Arden", met_p = "Metropolitan",
}

---@param deps { probe: fun(): table|nil, readSave: fun(): (string|nil, string|nil), nameIndex: fun(text: string): integer|nil,
---              levelName: fun(): string }
---  probe() -> SBTravel_Probe's fields (nil: an older DLL); readSave() -> the save's bytes or nil and why;
---  nameIndex(text) -> the FName comparison index of an existing name (never makes one), or nil
function TravelCheck.new(deps)
    return setmetatable({ _d = deps }, TravelCheck)
end

local function hex(v) return tonumber(v or "", 16) end

-- The world alias the game says you are in (the FName at client+0x60), or nil.
function TravelCheck:_currentWorld(state)
    local index = tonumber((state.worldname or ""):match("^(%d+),"))
    if not index or index == 0 then return nil end
    for _, alias in pairs(TravelCheck.LEVEL_WORLDS) do
        if self._d.nameIndex(alias) == index then return alias end
    end
    return nil
end

-- The game-state guards: a list of { ok, text }.
function TravelCheck.guards(state)
    local flow, phase, respawn = hex(state.flow), hex(state.phase), hex(state.respawn)
    local warp = tonumber(state.warpblock) or -1
    local deathA, deathW = (state.death or ""):match("^(%d+),(%d+)$")
    return {
        { flow ~= nil and flow & 0xff == 2, "in game (flow " .. tostring(state.flow) .. ", expected 2)" },
        { phase == 0xe, "playing (phase " .. tostring(state.phase) .. ", expected e)" },
        { warp == 0, "no warp pending (" .. tostring(state.warpblock) .. ")" },
        { deathA == "0" and deathW == "0", "no death-screen camp request (" .. tostring(state.death) .. ")" },
        { respawn ~= nil and respawn & 0xff < 2, "no respawn in flight (" .. tostring(state.respawn) .. ")" },
    }
end

-- The dry run's lines for a travel to `targetLevel` (nil: the state only). -> lines, and whether a travel would go
function TravelCheck:lines(targetLevel, targetName)
    local d = self._d
    local lines = { "travel dry run (reads only; nothing travels):" }
    local function say(fmt, ...) lines[#lines + 1] = "  " .. string.format(fmt, ...) end
    local state = d.probe()
    if not state then
        say("this SBCoopNet.dll has no travel probe")
        return lines, false
    end
    local go = true
    local pinned = state.pin == "1"
    say("game build 26123051: %s (stamp %s, size %s, code %s, fast travel %s, warp %s)", pinned and "yes" or "NO",
        tostring(state.stamp), tostring(state.size), tostring(state.code), tostring(state.camp), tostring(state.warp))
    if not pinned then
        say("another game version: the travel addresses do not apply; a travel would be refused")
        return lines, false
    end
    if state.globals ~= "1" or state.client ~= "1" or state.world ~= "1" then
        say("the game's travel objects are not set (title screen or loading?): globals %s, client %s, world %s",
            tostring(state.globals), tostring(state.client), tostring(state.world))
        go = false
    else
        for _, g in ipairs(TravelCheck.guards(state)) do
            say("%s %s", g[1] and "ok  " or "STOP", g[2])
            if not g[1] then go = false end
        end
    end
    local level = d.levelName()
    local here = TravelCheck.LEVEL_WORLDS[level:lower()]
    local current = state.client == "1" and self:_currentWorld(state) or nil
    say("you: level %s = world %s by the table; the game says %s (name %s)%s", level, tostring(here),
        tostring(current), tostring(state.worldname),
        (here and current and here == current) and ": the table agrees" or ": CHECK THIS (the table or the read)")
    if here and current and here ~= current then go = false end
    local data, why = d.readSave()
    local camps = data and SaveCamps.parse(data)
    if not camps then
        say("your save: not read (%s)", tostring(why or "not a Stellar Blade save"))
        go = false
    else
        local found = {}
        for w, v in pairs(camps.worlds) do
            found[#found + 1] = string.format("%s %d camp(s), %d active", w, #v.camps, v.active)
        end
        table.sort(found)
        say("your save: %s", #found > 0 and table.concat(found, "; ") or "no camps found")
    end
    if not targetLevel then return lines, go end
    local world = TravelCheck.LEVEL_WORLDS[targetLevel:lower()]
    if not world then
        say("STOP %s's level %s is not in the level table", tostring(targetName), targetLevel)
        return lines, false
    end
    local entry = camps and camps.worlds[world]
    local camp = nil
    for _, c in ipairs(entry and entry.camps or {}) do
        if camps.teleport[c] then camp = c break end
    end
    camp = camp or (entry and entry.camps[1])
    if not camp then
        say("STOP no camp of yours in %s (%s): a travel there is refused (the visited check)", world, targetLevel)
        return lines, false
    end
    say("%s would: fast travel to your camp %s in %s (%s), then jump next to %s", go and "it" or "it would NOT go; it",
        camp, world, targetLevel, tostring(targetName))
    return lines, go
end

return TravelCheck
