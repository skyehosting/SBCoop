-- The local player's controller and pawn, found without keeping an engine object across a level change.
--
-- UE4SS's own UEHelpers.GetPlayerController keeps the controller between calls and asks it :IsValid() at every
-- call (Mods/shared/UEHelpers/UEHelpers.lua:66-86). A level load frees that controller with its world, and the
-- question then reads freed memory: the game crashed loading a level and exiting to the main menu (1.2.9, the
-- tick calling UEHelpers.GetPlayer). Here the controller is held (UObjects:hold, by its print) and touched only
-- while it is still the same live object; FindAllOf, which walks every object, runs only when the held controller
-- is gone. A scan that finds nothing waits RESCAN_MS, then twice as long each time up to MAX_RESCAN_MS, so no
-- failure can turn into scans every frame (1.2.11's path lookup failed in game and scanned four times a second).
-- Game thread only.
local UObjects = require("UObjects")

local PlayerLookup = {}
PlayerLookup.__index = PlayerLookup

PlayerLookup.RESCAN_MS = 250       -- no controller (loading): the first wait before looking again
PlayerLookup.MAX_RESCAN_MS = 8000  -- the longest wait after scans that kept finding nothing

---@param env { FindAllOf: (fun(className: string): table|nil)|nil }
---@param objects table  UObjects (hold/live)
---@param now fun(): number  milliseconds
---@param log table|nil  Log (warnOnce)
function PlayerLookup.new(env, objects, now, log)
    return setmetatable({ _env = env, _objects = objects, _now = now, _log = log, _held = nil,
        _nextScan = -math.huge, _wait = PlayerLookup.RESCAN_MS, scans = 0 }, PlayerLookup)
end

local function isLocal(controller)
    local ok, yes = pcall(function() return controller:IsLocalPlayerController() end)
    return ok and yes == true
end

-- The local player's controller now, or nil (loading, or no level yet).
function PlayerLookup:controller()
    local live = self._objects:live(self._held)
    if live then return live end
    if self._held then
        -- it just went (a level load): look for the new one at once
        self._held = nil
        self._nextScan, self._wait = -math.huge, PlayerLookup.RESCAN_MS
    end
    if not self._env.FindAllOf then return nil end
    local now = self._now()
    if now < self._nextScan then return nil end
    local found = self:_scan()
    if found then
        self._wait = PlayerLookup.RESCAN_MS
        return found
    end
    self._nextScan = now + self._wait
    self._wait = math.min(self._wait * 2, PlayerLookup.MAX_RESCAN_MS)
    return nil
end

-- One look through every PlayerController (then, as UEHelpers does, every Controller) for the local player's.
function PlayerLookup:_scan()
    self.scans = self.scans + 1
    for _, className in ipairs({ "PlayerController", "Controller" }) do
        local ok, all = pcall(self._env.FindAllOf, className)
        if ok and type(all) == "table" then
            for _, controller in ipairs(all) do
                if UObjects.valid(controller) and isLocal(controller) then
                    self._held = self._objects:hold(controller)
                    if self._held then return controller end
                    -- no print for it: not kept, not used (the mod waits for one it can keep)
                    if self._log then
                        self._log:warnOnce("player-unheld", "cannot keep track of your player controller; the mod waits")
                    end
                end
            end
        end
    end
    return nil
end

-- The pawn the local player controls now, or nil.
function PlayerLookup:pawn()
    local controller = self:controller()
    if not controller then return nil end
    local ok, pawn = pcall(function() return controller.Pawn end)
    return (ok and UObjects.valid(pawn)) and pawn or nil
end

return PlayerLookup
