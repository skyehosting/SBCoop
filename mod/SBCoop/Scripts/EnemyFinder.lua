-- The characters near you, for enemy streaming (1.3.0): the sender's EnemyWatch asks which of them fight you, the
-- receiver's EnemyStream which of yours a streamed copy overlaps. Never FindAllOf (a walk of every object the engine
-- has, the hitch the 1.2.28 pass removed); cheapest first:
--   (a) your character's GetLookAtTargetCharacter and GetLockOnTargetCharacter, one call each, at every call;
--   (b) only when the caller asks (opts.scan) and at most every Config.EnemyScanEveryMs: GameplayStatics
--       GetAllActorsOfClass(world, Character), which walks the loaded world's actors only. Its out table's shape in
--       UE4SS 3.0.1 and its cost in this game were never measured (research wf_be31f1ed-d70), so the first scan that
--       takes more than Config.EnemyScanBudgetMs, or whose out table holds no OutActors, turns scanning off for the
--       session: said once in UE4SS.log, shown by coop_dump. Look and lock-on targets still come.
-- Every character found is kept as a held object (UObjects:hold) and checked with UObjects:live before every use: an
-- enemy killed and despawned is freed by the engine, and a freed object is never touched again (the 1.2.9 crash).
local UObjects = require("UObjects")

local EnemyFinder = {}
EnemyFinder.__index = EnemyFinder

EnemyFinder.MAX_KEPT = 24        -- characters kept, nearest first
EnemyFinder.KEEP_MS = 5000       -- one not seen again (by a scan or as a target) this long is let go
EnemyFinder.CHARACTER_CLASS = "/Script/Engine.Character"
local DEFAULT_EVERY_MS, DEFAULT_BUDGET_MS = 1000, 3

local function noBeat() end

---@param deps { avatar: table, objects: table, statics: fun(): any, world: fun(): any, clock: fun(): number,
---              now: fun(): number, log: table, beat: fun(step: string)|nil, config: table|nil }
--- deps.now: a high-resolution clock in ms (SBNet_Now), to time the scan; deps.config: EnemyScanEveryMs and
--- EnemyScanBudgetMs (Config), defaults 1000 and 3
function EnemyFinder.new(deps)
    return setmetatable({ _d = deps, _beat = deps.beat or noBeat, _kept = {}, _meAddress = 0,
        _scanOn = true, _why = nil, _lastScan = -math.huge, _lastMs = nil, _count = 0, _scans = 0 }, EnemyFinder)
end

-- Module-level functions called as pcall(fn, object): no closure at every call (they run for every character seen).
local function getAddressOf(o) return o:GetAddress() end
local function locationOf(o) return o:K2_GetActorLocation() end
local function lookAtOf(o) return o:GetLookAtTargetCharacter() end
local function lockOnOf(o) return o:GetLockOnTargetCharacter() end
local function nameOf(o) return o:GetFName():ToString() end
local TARGETS = { lookAtOf, lockOnOf }

local function addressOf(object)
    local ok, address = pcall(getAddressOf, object)
    return ok and type(address) == "number" and address or 0
end

local function location(object)
    local ok, l = pcall(locationOf, object)
    if ok and type(l) == "table" and type(l.X) == "number" then return l end
    return nil
end

-- Metres between two locations (cm); huge when one is unknown.
function EnemyFinder.metres(a, b)
    if not (a and b) then return math.huge end
    local dx, dy, dz = a.X - b.X, a.Y - b.Y, (a.Z or 0) - (b.Z or 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz) / 100
end

function EnemyFinder:_config(key, default)
    local config = self._d.config
    local v = config and config[key]
    return type(v) == "number" and v or default
end

-- The held character while it is still the same live object, else nil (never touched once freed).
function EnemyFinder:live(held)
    return self._d.objects:live(held)
end

-- `object` kept past this tick (UObjects:hold), for live() later: the watch holds each enemy's body this way.
function EnemyFinder:hold(object)
    return self._d.objects:hold(object)
end

-- Keeps (or refreshes) `actor` as a candidate. `address` is known already when the caller read it; `distance` too
-- when the scan read it (1.3.0 review: where it is is read once per scan).
function EnemyFinder:_see(actor, address, here, now, distance)
    if address == 0 or address == self._meAddress then return end
    distance = distance or EnemyFinder.metres(here, location(actor))
    local entry = self._kept[address]
    if entry and self._d.objects:live(entry.held) then
        entry.seen = now
        entry.distance = distance
        return
    end
    local held = self._d.objects:hold(actor)
    if not held then
        self._kept[address] = nil
        return
    end
    -- its class and name are read once, when it is first held (they never change for one object)
    local okName, name = pcall(nameOf, actor)
    self._kept[address] = { held = held, address = address, class = UObjects.className(actor),
        name = okName and type(name) == "string" and name or "", seen = now, distance = distance }
end

local function nearerFirst(a, b)
    if a.distance ~= b.distance then return a.distance < b.distance end
    return a.address < b.address
end

-- GetAllActorsOfClass(world, Character): every character of the loaded world, timed. Turns scanning off for the
-- session when it is too slow or its out table is not the expected { OutActors = array }.
-- (1.3.0 review) Only the engine call is timed: the Lua work after it is not what the budget is about. That work is
-- bounded: two reads per character (its address and where it is), then, nearest first, the kept ones refreshed and
-- only those among the nearest MAX_KEPT that are not kept yet held and named (the rest would be let go at once).
function EnemyFinder:_scan(here, now)
    local d = self._d
    self._lastScan = now
    local okStatics, statics = pcall(d.statics)
    local okWorld, world = pcall(d.world)
    local class = d.objects:class(EnemyFinder.CHARACTER_CLASS)
    if not (okStatics and statics and okWorld and world) then return end -- a loading screen: tried at the next scan
    if not class then return self:_off("the Character class is not found") end
    self._beat("enemy scan GetAllActorsOfClass")
    local started = d.now()
    local params = {}
    local ok, err = pcall(function() statics:GetAllActorsOfClass(world, class, params) end)
    local ms = d.now() - started
    if not ok then return self:_off("GetAllActorsOfClass failed: " .. tostring(err)) end
    local out = params.OutActors
    local kind = type(out)
    if kind ~= "table" and kind ~= "userdata" then
        return self:_off("its out table holds no OutActors array")
    end
    local seen, found, me = 0, {}, self._meAddress
    UObjects.each(out, function(actor)
        seen = seen + 1
        local address = addressOf(actor)
        if address ~= 0 and address ~= me then
            -- a local list for this scan only: the actors in it are never kept past this call
            found[#found + 1] = { actor = actor, address = address,
                distance = EnemyFinder.metres(here, location(actor)) }
        end
    end)
    table.sort(found, nearerFirst)
    local objects = self._d.objects
    for rank, f in ipairs(found) do
        local entry = self._kept[f.address]
        if entry and objects:live(entry.held) then
            entry.seen, entry.distance = now, f.distance
        elseif rank <= EnemyFinder.MAX_KEPT then
            self:_see(f.actor, f.address, here, now, f.distance)
        end
    end
    self._lastMs, self._count, self._scans = ms, seen, self._scans + 1
    local budget = self:_config("EnemyScanBudgetMs", DEFAULT_BUDGET_MS)
    if ms > budget then
        self:_off(string.format("a scan took %.1f ms, over the %g ms budget", ms, budget))
    end
end

function EnemyFinder:_off(why)
    if not self._scanOn then return end
    self._scanOn, self._why = false, why
    self._d.log:info("enemy scan: off for this session (%s); enemies are found from your look and lock-on targets",
        why)
end

-- The characters near you, never your own: { held, class, name, address, distance (m, at its last sighting) },
-- nearest first, at most MAX_KEPT. opts.scan: also scan the world (at most every EnemyScanEveryMs).
function EnemyFinder:candidates(now, opts)
    local d = self._d
    local me = d.avatar:character()
    if not me then
        self._kept = {} -- a loading screen or a menu: what was kept belongs to the world that goes
        return {}
    end
    local myAddress = addressOf(me)
    if myAddress ~= self._meAddress then
        self._kept, self._meAddress = {}, myAddress -- a new character: a level change
    end
    local here = location(me)
    for _, fn in ipairs(TARGETS) do
        local ok, target = pcall(fn, me)
        if ok and UObjects.valid(target) then self:_see(target, addressOf(target), here, now) end
    end
    if opts and opts.scan and self._scanOn
        and now - self._lastScan >= self:_config("EnemyScanEveryMs", DEFAULT_EVERY_MS) then
        self:_scan(here, now)
    end
    local list = {}
    for address, entry in pairs(self._kept) do
        if now - entry.seen > EnemyFinder.KEEP_MS or not d.objects:live(entry.held) then
            self._kept[address] = nil -- gone, or not seen for a while: let go of untouched
        else
            list[#list + 1] = entry
        end
    end
    table.sort(list, nearerFirst)
    for i = #list, EnemyFinder.MAX_KEPT + 1, -1 do
        self._kept[list[i].address] = nil
        list[i] = nil
    end
    return list
end

-- For coop_dump: whether the scan is on, how long the last one took (ms), how many characters it saw, and why off.
function EnemyFinder:stats()
    local kept = 0
    for _ in pairs(self._kept) do kept = kept + 1 end
    return { scan = self._scanOn and "on" or "off", lastMs = self._lastMs, count = self._count, why = self._why,
        scans = self._scans, kept = kept }
end

-- One line for coop_dump.
function EnemyFinder:describe()
    if not self._scanOn then return "enemy scan: off (" .. tostring(self._why) .. ")" end
    if not self._lastMs then return "enemy scan: on (not run yet)" end
    return string.format("enemy scan: on (last %.2f ms, %d characters)", self._lastMs, self._count)
end

return EnemyFinder
