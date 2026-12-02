-- Keeps the engine's animation on the game thread while your pose is captured, and gives the
-- engine its own setting back when nobody needs your pose.
--
-- Why: UE4SS 3.0.1 runs every Lua callback, the mod's tick included, while holding one lock
-- (m_thread_actions_mutex, taken by its ProcessEvent and ProcessInternal hooks). Capturing your
-- pose (CopyPoseFromSkeletalComponent) waits for the animation task of each of your meshes. With
-- parallel animation that task runs on a worker thread, and when the animation blueprint runs
-- Blueprint code there, the worker needs the same lock: each waits for the other and the game
-- never comes back (the 1.2.4 freeze record: the game thread in CopyPoseFromSkeletalComponent, one
-- worker parked on a lock, every other worker idle). With a.ParallelAnimEvaluation and
-- a.ParallelAnimUpdate at 0 the engine animates on the game thread, so there is no task to wait for.
-- The cost: animation work moves to the game thread while you play together (or use coop_mirror).
--
-- The engine's own values are read before the first change and kept: a restore that cannot run yet
-- (no player controller during a level change) is retried until a read-back shows them back, and the
-- zeros it left are never taken for the engine's values.
local AnimationThreading = {}
AnimationThreading.__index = AnimationThreading

AnimationThreading.VARIABLES = { "a.ParallelAnimEvaluation", "a.ParallelAnimUpdate", "a.ForceParallelAnimUpdate" }
AnimationThreading.SETTLE_MS = 100    -- animation already handed to workers finishes within a few frames
AnimationThreading.RETRY_MS = 10000   -- after a failed attempt (no player controller yet, a refused command)
AnimationThreading.IDLE_MS = 500      -- nobody asked for this long (hold() runs before every capture): give it back

---@param console { get: fun(self, name: string): integer|nil, set: fun(self, name: string, value: integer): boolean }
---@param log table
function AnimationThreading.new(console, log)
    return setmetatable({
        _console = console,
        _log = log,
        _originals = nil,   -- name -> the engine's own value, read before we changed it
        _held = false,      -- we keep them at 0 now
        _since = nil,       -- when they were last made 0
        _restoring = false, -- they should be back at _originals, not confirmed yet
        _lastHold = nil,    -- when hold() last ran
        _failedAt = nil,    -- the last failed attempt
        _told = false,
    }, AnimationThreading)
end

function AnimationThreading:held() return self._held end

-- name -> value for all of them, or nil when one cannot be read.
function AnimationThreading:_readAll()
    local values = {}
    for _, name in ipairs(AnimationThreading.VARIABLES) do
        local value = self._console:get(name)
        if value == nil then return nil end
        values[name] = value
    end
    return values
end

-- Whether all of them read 0 now: the same reads as allZero(self:_readAll()), in the same order and stopping at the
-- same place (the first that cannot be read), without the table (1.2.28: before every capture).
function AnimationThreading:_allZeroNow()
    local zero = true
    for _, name in ipairs(AnimationThreading.VARIABLES) do
        local value = self._console:get(name)
        if value == nil then return false end
        if value ~= 0 then zero = false end
    end
    return zero
end

local function allZero(values)
    if not values then return false end
    for _, value in pairs(values) do
        if value ~= 0 then return false end
    end
    return true
end

local function same(a, b)
    if not a or not b then return false end
    for name, value in pairs(a) do
        if b[name] ~= value then return false end
    end
    return true
end

-- Sets every variable to its value in `values` (nil: 0).
function AnimationThreading:_setAll(values)
    for _, name in ipairs(AnimationThreading.VARIABLES) do
        self._console:set(name, values and values[name] or 0)
    end
end

-- Asks for animation on the game thread. Called right before each capture (PoseSendHz). True once it
-- has been there for SETTLE_MS: only then is it safe to capture your pose. False: do not capture now.
function AnimationThreading:hold(now)
    self._lastHold = now
    if self._held then
        -- read back before every capture: the game may set them again (a level load, a settings change)
        if not self:_allZeroNow() then
            self:_setAll(nil)
            self._since = now
            if not self:_allZeroNow() then return self:_fail(now, "it was turned back on and stays on") end
        end
        return now - self._since >= AnimationThreading.SETTLE_MS
    end
    if self._failedAt and now - self._failedAt < AnimationThreading.RETRY_MS then return false end
    local current = self:_readAll()
    if not current then return self:_fail(now, "its console variables cannot be read") end
    -- A restore still pending means what is there now is (partly) our own zeros: keep the values read before.
    if not self._restoring or not self._originals then self._originals = current end
    self._restoring = false
    self:_setAll(nil)
    if not allZero(self:_readAll()) then
        self._restoring = true -- leave nothing half changed
        self:_restore()
        return self:_fail(now, "the console command did not change them")
    end
    self._held, self._since, self._failedAt = true, now, nil
    if not self._told then
        self._told = true
        self._log:info("while your pose is shared, the game animates on its main thread (parallel animation off) "
            .. "so that UE4SS cannot deadlock it; your own setting comes back when nobody watches")
    end
    return false
end

function AnimationThreading:_fail(now, why)
    if self._held then
        self._held, self._since, self._restoring = false, nil, true
    end
    self:_restore()
    self._failedAt = now
    self._log:warnOnce("animation-threading", "cannot keep the game's animation on its main thread (%s): your pose "
        .. "is not shared, so others see you stand still (this avoids a freeze)", why)
    return false
end

-- One attempt to put the engine's values back; done once a read-back shows all of them back.
function AnimationThreading:_restore()
    if not self._restoring then return end
    if not self._originals then
        self._restoring = false
        return
    end
    self:_setAll(self._originals)
    if same(self._originals, self:_readAll()) then self._restoring = false end
end

-- Gives the engine back the values it had before hold(). Cheap when nothing is held or pending; a restore that
-- cannot run yet (no player controller during a level change) is tried again at the next call.
function AnimationThreading:release()
    if self._held then
        self._held, self._since, self._restoring = false, nil, true
    end
    if self._restoring then self:_restore() end
end

-- At the end of every tick, whatever the tick did (it may fail before the pose step): when nobody has asked for
-- animation on the game thread for IDLE_MS, the engine gets its setting back.
function AnimationThreading:releaseIfIdle(now)
    if not self._held and not self._restoring then return end
    if self._lastHold and now - self._lastHold < AnimationThreading.IDLE_MS then return end
    self:release()
end

return AnimationThreading
