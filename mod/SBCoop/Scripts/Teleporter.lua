-- The tp command (1.2.19, across levels 1.2.20): jump next to another player, and back again.
--   tp              the players of the session, numbered by when they joined (0 is the first: the host), and their level
--   tp <n>|<name>   jump next to that player, facing them; where you stood goes on your teleport history
--   tp back         back to where you stood before your last jump (again and again: the whole history, newest first)
--   tp cancel       stop waiting for a level (below)
-- A player on another level: the mod does not load levels itself. Stellar Blade changes level through its own camp travel
-- (a native warp with its zone and save bookkeeping, no function a Lua mod can call); loading a level another way risks
-- the save. So tp says where they are and waits: you travel there with the game's own fast travel, and the jump finishes
-- by itself once you are on their level and their position has come (tp back across levels waits the same way). The
-- levels come from the relay's roster (SessionRoster); with a relay older than 1.2.20 only your own level is known.
-- Commands run on the game thread (console commands do), and so does tick().
local Teleporter = {}
Teleporter.__index = Teleporter

Teleporter.MAX_HISTORY = 100     -- spots kept; the oldest is dropped past this
Teleporter.STAND_OFF = 80        -- cm between you and the player you jump to (1.2.22: 120 could be over a ledge)
Teleporter.HOLD_MS = 1500        -- held in place after a jump while the ground there loads (the safe landing)
Teleporter.WATCH_MS = 4000       -- then watched this long for a fall through
Teleporter.FALL_LIMIT = 1500     -- cm under the spot, and still falling: through the world, not off a ledge
Teleporter.MAX_RETRY = 2         -- put back on the spot this often, then returned where you came from
Teleporter.ARRIVED = 300         -- cm: closer than this to the target counts as arrived
Teleporter.WAIT_MS = 15 * 60000  -- how long a jump waits for you to reach the level (then it is dropped, said once)
Teleporter.SETTLE_MS = 1500      -- on the level this long before jumping (the arrival's own placement goes first)
local DEFAULT_HALF_HEIGHT = 90   -- cm from the body mesh (at the feet) up to the actor (the capsule's middle)

-- Stellar Blade's persistent maps whose area is known (GetCurrentLevelName's names; others are shown as they are).
Teleporter.AREAS = { e04 = "Xion", e03_wasteland_p = "Wasteland", e05_greatdesert_p = "Great Desert",
    matrix_xi = "Matrix 11" }

---@param deps { avatar: table, remotes: table, roster: table|nil, myId: fun(): integer|nil, myName: fun(): string,
---              controller: (fun(): any)|nil, say: fun(fmt: string, ...)|nil, clock: fun(): number, log: table,
---              travelCheck: table|nil }  travelCheck: the cross-level travel dry run (TravelCheck, 1.2.21)
function Teleporter.new(deps)
    return setmetatable({ _d = deps, _history = {}, _pending = nil }, Teleporter)
end

local function vec(v)
    if type(v) ~= "table" then return nil end
    local x, y, z = tonumber(v.X), tonumber(v.Y), tonumber(v.Z)
    if not (x and y and z) then return nil end
    return { X = x, Y = y, Z = z }
end

local function distance(a, b)
    return math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2)
end

-- "Xion (E04)" for a level name, or the name itself.
function Teleporter.area(level)
    local known = Teleporter.AREAS[tostring(level or ""):lower()]
    return known and string.format("%s (%s)", known, level) or tostring(level)
end

function Teleporter:_say(fmt, ...)
    if self._d.say then self._d.say(fmt, ...) end
end

-- Everyone you can jump to or are, by join order (relay id): from the roster (every level) when the relay sends one,
-- else you and the players on your level. Each: { id, name, level ("" unknown), location (same level only), you }.
function Teleporter:_everyone()
    local d = self._d
    local here = d.avatar:levelName()
    local located = {}
    for _, p in ipairs(d.remotes:known()) do located[p.id] = p end
    local list = {}
    local me = d.myId()
    if me then list[#list + 1] = { id = me, name = d.myName(), level = here, you = true } end
    if d.roster and d.roster:heard() then
        for _, e in ipairs(d.roster:entries()) do
            if e.id ~= me then
                local seen = located[e.id]
                list[#list + 1] = { id = e.id, name = e.name, level = e.level, location = seen and seen.location or nil }
            end
        end
    else
        for _, p in pairs(located) do
            list[#list + 1] = { id = p.id, name = p.name, level = here, location = p.location }
        end
    end
    table.sort(list, function(a, b) return a.id < b.id end)
    return list
end

-- `tp` alone: the numbered list.
function Teleporter:list()
    local d = self._d
    if not d.myId() then return "not in a session: tp jumps between players of one session" end
    local here = d.avatar:levelName()
    local lines = { string.format("tp <number> or tp <name> jumps to a player; tp back undoes a jump (%d in your history)",
        #self._history) }
    local everyone = self:_everyone()
    for i, p in ipairs(everyone) do
        local where = ""
        if p.you then
            where = " (you)"
        elseif p.level == "" then
            where = " - not on a level (a menu or loading)"
        elseif p.level ~= here then
            where = " - on " .. Teleporter.area(p.level)
        end
        lines[#lines + 1] = string.format("  %d  %s%s", i - 1, p.name, where)
    end
    if #everyone <= 1 then lines[#lines + 1] = "  nobody else is in the session" end
    if not (d.roster and d.roster:heard()) and #everyone > 0 then
        lines[#lines + 1] = "  (only your level is listed: the host's SBCoop is older than 1.2.20)"
    end
    if self._pending then lines[#lines + 1] = "  waiting: " .. self:_pendingText() end
    return lines
end

-- The player `word` names: a number from the list, or a name (any case). -> player | nil, how many there are
function Teleporter:_find(word)
    local everyone = self:_everyone()
    local n = tonumber(word)
    if n and math.type(n) == "integer" then return everyone[n + 1], #everyone end
    for _, p in ipairs(everyone) do
        if p.name:lower() == word:lower() then return p, #everyone end
    end
    return nil, #everyone
end

-- Where you stand now: { level, location, rotation } of your character, or nil.
function Teleporter:_here(character)
    local okL, location = pcall(function() return character:K2_GetActorLocation() end)
    local okR, rotation = pcall(function() return character:K2_GetActorRotation() end)
    location = okL and vec(location)
    if not location then return nil end
    rotation = okR and type(rotation) == "table" and { Pitch = tonumber(rotation.Pitch) or 0,
        Yaw = tonumber(rotation.Yaw) or 0, Roll = tonumber(rotation.Roll) or 0 } or { Pitch = 0, Yaw = 0, Roll = 0 }
    return { level = self._d.avatar:levelName(), location = location, rotation = rotation }
end

-- Moves the character there (the engine's own teleport, else a plain set). -> arrived
function Teleporter:_move(character, location, rotation)
    pcall(function() return character:K2_TeleportTo(location, rotation) end)
    local okNow, now = pcall(function() return character:K2_GetActorLocation() end)
    now = okNow and vec(now)
    if not now or distance(now, location) > Teleporter.ARRIVED then
        -- TeleportTo refused (no room there) or is missing: set it, as the engine's own teleport flag does
        pcall(function() character:K2_SetActorLocationAndRotation(location, rotation, false, {}, true) end)
        okNow, now = pcall(function() return character:K2_GetActorLocation() end)
        now = okNow and vec(now)
    end
    local controller = self._d.controller and self._d.controller()
    if controller then pcall(function() controller:SetControlRotation(rotation) end) end
    local arrived = now ~= nil and distance(now, location) <= Teleporter.ARRIVED
    if arrived then self:_hold(character, location, rotation) end
    return arrived
end

-- The safe landing (1.2.22): the game streams the world in around you, so a jump can arrive before the ground there
-- has loaded on your side (1.2.21 in game: killed by the fall after the first jump, fine on the second). You are held in
-- place (no movement) for HOLD_MS, then let fall onto what loaded meanwhile; still falling past FALL_LIMIT under the
-- spot within WATCH_MS, you are put back on it and held again (MAX_RETRY times), then returned where you came from.
-- Landing anywhere (not falling any more) ends the watch, however far down: a drop off a ledge onto real ground is
-- not a fall through the world (review wf_67b98c6b-ac9). Without a movement component nothing is held (as before).
function Teleporter:_hold(character, location, rotation, keep)
    local ok = pcall(function() character.CharacterMovement:DisableMovement() end)
    if not ok then
        self._landing = nil
        return
    end
    local landing = keep or { tries = 0 }
    landing.spot, landing.rotation, landing.phase, landing.since = location, rotation, "hold", self._d.clock()
    self._landing = landing
end

-- Sets where a failed landing returns you (the spot you jumped from), the history entry to drop if it does (a jump
-- undone), and the one to put back (a tp back whose spot did not load: it can be tried again).
function Teleporter:_fallback(here, popOnReturn, restore)
    if self._landing then
        self._landing.fallback, self._landing.popOnReturn, self._landing.restore = here, popOnReturn, restore
    end
end

-- Whether the character is falling: the movement component's own answer, else her height still dropping.
local function falling(character, l, z)
    local ok, answer = pcall(function() return character.CharacterMovement:IsFalling() end)
    if ok and type(answer) == "boolean" then return answer end
    local dropping = l.lastZ ~= nil and z < l.lastZ - 1
    l.lastZ = z
    return dropping
end

function Teleporter:_land(now)
    local l = self._landing
    local character = self._d.avatar:character()
    if not character then
        self._landing = nil
        return
    end
    if l.phase == "hold" then
        if now - l.since < Teleporter.HOLD_MS then return end
        pcall(function() character.CharacterMovement:SetMovementMode(3, 0) end) -- MOVE_Falling: down onto the floor
        l.phase, l.since = "watch", now
        return
    end
    local ok, at = pcall(function() return character:K2_GetActorLocation() end)
    at = ok and vec(at)
    local isFalling = at and falling(character, l, at.Z)
    if at and not isFalling and now - l.since > 100 then
        self._landing = nil -- she stands on something: landed
        return
    end
    if at and isFalling and at.Z < l.spot.Z - Teleporter.FALL_LIMIT then
        l.tries = l.tries + 1
        if l.tries <= Teleporter.MAX_RETRY then
            self:_say("tp: no ground there yet: holding you on the spot while it loads")
            pcall(function() character:K2_SetActorLocationAndRotation(l.spot, l.rotation, false, {}, true) end)
            self:_hold(character, l.spot, l.rotation, l)
            return
        end
        self._landing = nil
        if l.fallback then
            pcall(function() character:K2_SetActorLocationAndRotation(l.fallback.location, l.fallback.rotation, false, {}, true) end)
            self:_hold(character, l.fallback.location, l.fallback.rotation, { tries = Teleporter.MAX_RETRY })
            if l.popOnReturn and self._history[#self._history] == l.fallback then self._history[#self._history] = nil end
            if l.restore then self:_push(l.restore, l.restore.to) end -- tp back can try that spot again
            self:_say("tp: the ground there did not load: you are back where you jumped from")
        else
            self:_say("tp: the ground there did not load (tp back returns you to your last spot)")
        end
        return
    end
    if now - l.since >= Teleporter.WATCH_MS then self._landing = nil end
end

-- Whether a jump is still landing (held or watched).
function Teleporter:landing() return self._landing ~= nil end

-- Your height above the feet: the actor sits this far above the body mesh (the capsule's half height).
function Teleporter:_halfHeight(here)
    local body = self._d.avatar:body()
    local ok, t = pcall(function() return body:K2_GetComponentToWorld() end)
    local feet = ok and type(t) == "table" and vec(t.Translation)
    local h = feet and here.location.Z - feet.Z
    if h and h > 10 and h < 300 then return h end
    return DEFAULT_HALF_HEIGHT
end

-- Next to a located player on your level: STAND_OFF cm on your side of them, facing them. -> arrived
function Teleporter:_jumpNextTo(character, here, there)
    local dx, dy = here.location.X - there.X, here.location.Y - there.Y
    local flat = math.sqrt(dx * dx + dy * dy)
    if flat < 1 then dx, dy, flat = 1, 0, 1 end
    local spot = { X = there.X + dx / flat * Teleporter.STAND_OFF, Y = there.Y + dy / flat * Teleporter.STAND_OFF,
        Z = there.Z + self:_halfHeight(here) }
    return self:_move(character, spot, { Pitch = 0, Yaw = math.deg(math.atan(-dy, -dx)), Roll = 0 })
end

function Teleporter:_push(here, toName)
    here.to = toName
    self._history[#self._history + 1] = here
    if #self._history > Teleporter.MAX_HISTORY then table.remove(self._history, 1) end
end

function Teleporter:_pendingText()
    local p = self._pending
    if p.kind == "player" then
        return string.format("travel to %s and you jump to %s (tp cancel stops waiting)", Teleporter.area(p.level), p.name)
    end
    return string.format("travel to %s and tp back puts you where you were (tp cancel stops waiting)", Teleporter.area(p.level))
end

-- tp <n>|<name>
function Teleporter:jump(word)
    local d = self._d
    if not d.myId() then return "not in a session: tp jumps between players of one session" end
    local target, count = self:_find(word)
    if not target then
        return string.format("nobody is number or name '%s' (%d player(s) in the session, numbered from 0; tp lists them)",
            word, count)
    end
    if target.you then return "that is you (tp lists the others)" end
    local character = d.avatar:character()
    local here = character and self:_here(character)
    if not here then return "your character is not there (a menu or a loading screen?)" end
    if target.level == "" then return target.name .. " is not on a level right now (a menu or a loading screen)" end
    if target.level ~= here.level then
        local p = self._pending
        if p and p.kind == "player" and p.id == target.id then
            -- typed again while waiting: your spot is saved once (1.2.21 saved it at every repeat); the wait starts over
            p.since = d.clock()
            return string.format("still waiting: %s (%d in your history)", self:_pendingText(), #self._history)
        end
        -- another level: they wait for you there (the game's own travel takes you)
        self:_push(here, target.name)
        self._pending = { kind = "player", id = target.id, name = target.name, level = target.level, since = d.clock() }
        local reply = { string.format("%s is on %s and you are on %s", target.name, Teleporter.area(target.level),
            Teleporter.area(here.level)),
            string.format("travel there with the game's own fast travel (a camp): you jump to %s as soon as you arrive",
                target.name),
            string.format("tp back returns you here afterwards; tp cancel stops waiting (%d in your history)", #self._history) }
        if d.travelCheck then reply[#reply + 1] = "tp check " .. word .. ": what a mod travel there would do (dry run)" end
        return reply
    end
    local there = vec(target.location)
    if not there then return target.name .. " has not sent where they are yet: try again in a moment" end
    self._pending = nil
    if not self:_jumpNextTo(character, here, there) then
        return "could not move you to " .. target.name .. " (the game refused the spot)"
    end
    self:_push(here, target.name)
    self:_fallback(here, true)
    d.log:info("teleported to %s", target.name)
    return string.format("teleported to %s (tp back returns you; %d in your history)", target.name, #self._history)
end

-- tp back
function Teleporter:back()
    local last = self._history[#self._history]
    if not last then return "nowhere to go back to: your teleport history is empty" end
    local character = self._d.avatar:character()
    if not character then return "your character is not there (a menu or a loading screen?)" end
    local level = self._d.avatar:levelName()
    if last.level ~= "" and level ~= "" and last.level ~= level then
        self._pending = { kind = "spot", level = last.level, since = self._d.clock() }
        return { string.format("your last spot is on %s and you are on %s", Teleporter.area(last.level),
            Teleporter.area(level)),
            "travel there with the game's own fast travel (a camp): you are put back on your spot as soon as you arrive",
            "tp cancel stops waiting" }
    end
    self._pending = nil
    local from = self:_here(character)
    if not self:_move(character, last.location, last.rotation) then
        return "could not move you back (the game refused the spot); it stays in your history"
    end
    self._history[#self._history] = nil
    if from then self:_fallback(from, false, last) end
    self._d.log:info("teleported back")
    return string.format("back where you were before jumping to %s (%d more in your history)", last.to or "a player",
        #self._history)
end

-- Every tick: a waiting jump finishes once you are on its level, settled, and (for a player) their position has come.
function Teleporter:tick(now)
    if self._landing then self:_land(now) end
    local p = self._pending
    if not p then return end
    local d = self._d
    if now - p.since > Teleporter.WAIT_MS then
        self._pending = nil
        return self:_say("tp: stopped waiting for %s (15 min); tp lists the players again", Teleporter.area(p.level))
    end
    if p.kind == "player" then
        local entry = d.roster and d.roster:get(p.id)
        if not entry then
            self._pending = nil
            return self:_say("tp: %s left the session", p.name)
        end
        if entry.level ~= "" and entry.level ~= p.level then
            p.level = entry.level
            self:_say("tp: %s moved on to %s: travel there and you jump to them", p.name, Teleporter.area(p.level))
        end
    end
    local character = d.avatar:character()
    if not character or d.avatar:levelName() ~= p.level then
        p.arrivedAt = nil
        return
    end
    p.arrivedAt = p.arrivedAt or now
    if now - p.arrivedAt < Teleporter.SETTLE_MS then return end
    local here = self:_here(character)
    if not here then return end
    if p.kind == "spot" then
        local last = self._history[#self._history]
        self._pending = nil
        if not last or last.level ~= p.level then return end
        if self:_move(character, last.location, last.rotation) then
            self._history[#self._history] = nil
            self:_fallback(here, false, last)
            self:_say("tp: back where you were before jumping to %s (%d more in your history)", last.to or "a player",
                #self._history)
        else
            self:_say("tp: could not put you back on your spot (the game refused it); tp back tries again")
        end
        return
    end
    local there
    for _, r in ipairs(d.remotes:known()) do
        if r.id == p.id then there = vec(r.location) end
    end
    if not there then return end -- their first pose on this level has not come yet
    self._pending = nil
    if self:_jumpNextTo(character, here, there) then
        self:_fallback(here, false) -- the spot you arrived at by the game's travel; your history entry stays
        d.log:info("teleported to %s", p.name)
        self:_say("tp: teleported to %s (tp back returns you to where you typed tp)", p.name)
    else
        self:_say("tp: could not move you to %s (the game refused the spot); tp %s tries again", p.name, p.name)
    end
end

-- tp cancel
function Teleporter:cancel()
    if not self._pending then return "nothing to cancel: tp is not waiting for a level" end
    self._pending = nil
    return "stopped waiting (your teleport history is kept)"
end

-- The command: tp, tp back, tp cancel, tp <n>|<name>.
function Teleporter:command(params)
    local word = params[1]
    if not word then return self:list() end
    if not params[2] then
        if word:lower() == "back" then return self:back() end
        if word:lower() == "cancel" then return self:cancel() end
    end
    if word:lower() == "check" then return self:check(params[2] and table.concat(params, " ", 2) or nil) end
    return self:jump(table.concat(params, " "))
end

-- tp check [<n>|<name>]: the cross-level travel dry run (TravelCheck), for that player's level or for your state only.
function Teleporter:check(word)
    local d = self._d
    if not d.travelCheck then return "the travel dry run is not available" end
    if not word then return (d.travelCheck:lines(nil)) end
    if not d.myId() then return "not in a session: tp check <n> needs the other player's level (tp check alone works)" end
    local target, count = self:_find(word)
    if not target then
        return string.format("nobody is number or name '%s' (%d player(s) in the session; tp lists them)", word, count)
    end
    if target.you then return (d.travelCheck:lines(nil)) end
    if target.level == "" then return target.name .. " is not on a level right now (a menu or a loading screen)" end
    local lines = d.travelCheck:lines(target.level, target.name)
    if target.level == d.avatar:levelName() then
        lines[#lines + 1] = "  (" .. target.name .. " is on your level: tp " .. word .. " jumps there now, no travel)"
    end
    return lines
end

function Teleporter:historySize() return #self._history end
function Teleporter:waiting() return self._pending ~= nil end

return Teleporter
