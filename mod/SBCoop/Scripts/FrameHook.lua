-- Runs the mod's game-thread work (its tick and the per-frame pose work) from functions the game itself calls on its
-- game thread every frame, instead of queueing it from UE4SS's async thread (1.2.17).
--
-- Why: UE4SS 3.0.1's ExecuteInGameThread makes a new Lua thread at every call, on the calling thread and under no lock:
-- lua_newthread on the mod's Lua state and an insert into LuaMadeSimple's lua_instances, one unordered_map that every
-- Lua mod reads at every call it makes into UE4SS (process_lua_function) (UE4SS 3.0.1 LuaMod.cpp:700-705, 3055-3080;
-- LuaMadeSimple.cpp:11, 759-763, 872-877). Called from LoopAsync, the async thread grows that map while the game
-- thread reads it: the game crashed reading it mid-change (2026-11-29 23:55 at UE4SS.dll+0xC69CB8, and at 17:34 with
-- 1.2.8; fix ledger F-20261130-0014). Up to 1.2.16 the mod queued its tick every 16 ms and its frame work every 3 ms
-- that way, about 360 calls a second.
--
-- How: PlayerController:ClientRestart (a native function the game calls on its game thread whenever the player starts
-- in a level; other mods for this game hook it too) finds the Blueprint functions the engine runs every frame on the
-- player's own objects: ReceiveTick of the pawn, the controller, the camera manager and the HUD, the camera manager's
-- BlueprintUpdateCamera and the HUD's ReceiveDrawHUD, in each one's Blueprint classes. UE4SS fires a Blueprint hook
-- only for the very function that runs, by its full name (LuaMod.cpp:3465-3470), so a base class's event never fires
-- (the 1.2.8 hook on PlayerCameraManager:BlueprintUpdateCamera itself never did) and each class's own is hooked. Each
-- is hooked once: its Lua thread is made then, never again. A call off the game thread does nothing (counted), and the
-- work runs once per engine frame however many of the hooked functions run in it. While none runs (a menu, a loading
-- screen, a pause or cutscene that stops them) the caller's watchdog ticks from the background a few times a second;
-- a game where none is found ticks from the background at the old rate (Bootstrap).
local UObjects = require("UObjects")

local FrameHook = {}
FrameHook.__index = FrameHook

FrameHook.RESTART = "/Script/Engine.PlayerController:ClientRestart"
-- the player's objects, in the order they are looked at, and the functions their Blueprint classes may implement that
-- the engine calls on the game thread every frame
FrameHook.OBJECTS = { "pawn", "controller", "camera", "hud" }
FrameHook.FUNCTIONS = {
    pawn = { "ReceiveTick" },
    controller = { "ReceiveTick" },
    camera = { "BlueprintUpdateCamera", "ReceiveTick" },
    hud = { "ReceiveDrawHUD", "ReceiveTick" },
}
FrameHook.ACTIVE_MS = 250 -- fired this recently = frames drive the pose work
FrameHook.MAX_CLASSES = 8 -- Blueprint classes walked up from an object's own
local FUNC_NATIVE = 0x00000400

---@param deps { registerHook: function|nil, clock: fun(): number, log: table, blocked: (fun(): boolean)|nil,
---              onGameThread: (fun(): boolean)|nil, frameOf: (fun(): any)|nil, objects: (fun(): table)|nil,
---              find: (fun(path: string): any)|nil, restarted: function|nil }
---  objects() -> { pawn, controller, camera, hud }: the player's objects now; find(path) -> the UFunction or invalid;
---  frameOf() -> the engine's current frame (EngineFrame); restarted() after each ClientRestart
function FrameHook.new(deps)
    return setmetatable({
        _d = deps,
        _log = deps.log,
        _onFrame = nil,
        _restartHooked = false,
        _hooked = {},      -- function path -> true (hooked) / false (could not be)
        _paths = {},       -- the hooked per-frame functions, in the order they were found
        _busy = false,     -- a frame callback is running
        _lastFire = false, -- clock of the last frame that ran (false: none yet)
        _lastFrame = false, -- the engine frame it ran in
        _fires = 0,        -- frames since the last rate window
        _windowStart = false,
        _rate = 0,         -- frames per second in the last full window
        _told = false,
        -- read by the caller's watchdog on UE4SS's async thread: a table of its own whose one field only ever changes
        -- value, so that thread never sees a table being resized (no field is ever added to it after this)
        counter = { n = 0, restarting = false },
        offThread = 0,     -- calls of a hooked function that came on another thread and did nothing (coop_dump)
        restarts = 0,      -- ClientRestart calls seen
    }, FrameHook)
end

-- Registers the ClientRestart hook; `onFrame(now)` then runs once per engine frame from the game's own functions. False
-- when it cannot be registered (an older UE4SS, a test without hooks): the caller's background tick does everything.
function FrameHook:start(onFrame)
    self._onFrame = onFrame
    local register = self._d.registerHook
    if type(register) ~= "function" then return false end
    local ok, err = pcall(register, FrameHook.RESTART, function(context, newPawn) self:_onRestart(context, newPawn) end)
    self._restartHooked = ok
    if not ok then self._log:warn("cannot hook %s (%s): SBCoop runs from a background loop", FrameHook.RESTART, tostring(err)) end
    return ok
end

-- ClientRestart, on the game thread: hooks what this level's player objects run every frame (each function once), then
-- tells the caller (deps.restarted). The restarting controller and its new pawn are the hook's own arguments: the
-- caller's player lookup may be waiting out a backoff right then (a long load). counter.restarting is up meanwhile,
-- so the caller's watchdog queues nothing while this makes its many calls into UE4SS (review wf_86d68578-ec5).
function FrameHook:_onRestart(context, newPawn)
    self.restarts = self.restarts + 1
    self.counter.restarting = true
    local hint = { controller = UObjects.unwrap(context), pawn = UObjects.unwrap(newPawn) }
    local ok, err = pcall(self.discover, self, hint)
    if not ok then self._log:warnOnce("frame-discover", "looking for the game's per-frame functions failed: %s", tostring(err)) end
    if self._d.restarted then pcall(self._d.restarted) end
    self.counter.restarting = false
end

-- The Blueprint classes of `object`, its own first, up to the first native one (whose events have no Blueprint body).
local function blueprintClasses(object)
    local out = {}
    local ok, class = pcall(function() return object:GetClass() end)
    for _ = 1, FrameHook.MAX_CLASSES do
        if not ok or not UObjects.valid(class) then break end
        local path = UObjects.assetPath(class)
        if path:sub(1, 6) ~= "/Game/" then break end
        out[#out + 1] = path
        ok, class = pcall(function() return class:GetSuperStruct() end)
    end
    return out
end

-- Whether `fn` (a UFunction) is a Blueprint function UE4SS can hook as one: found, and not native.
local function scriptFunction(fn)
    if not UObjects.valid(fn) then return false end
    local ok, flags = pcall(function() return fn:GetFunctionFlags() end)
    if not ok or math.type(flags) ~= "integer" then return true end -- unknown here: UE4SS decides when hooking it
    return flags & FUNC_NATIVE == 0
end

-- Hooks every per-frame function the player's objects have that is not hooked yet (`hint`: the controller and pawn
-- ClientRestart gave). Returns how many are hooked now.
function FrameHook:discover(hint)
    local objects = self._d.objects and self._d.objects(hint or {}) or {}
    local find = self._d.find
    for _, kind in ipairs(FrameHook.OBJECTS) do
        local object = objects[kind]
        if find and UObjects.valid(object) then
            for _, classPath in ipairs(blueprintClasses(object)) do
                for _, name in ipairs(FrameHook.FUNCTIONS[kind]) do
                    local path = classPath .. ":" .. name
                    if self._hooked[path] == nil and scriptFunction(find(path)) then self:_hook(path) end
                end
            end
        end
    end
    if #self._paths == 0 then
        self._log:warnOnce("frame-none", "none of this game's per-frame functions was found on your player; SBCoop runs "
            .. "from UE4SS's background loop, which UE4SS 3.0.1 can crash on")
    end
    return #self._paths
end

-- "CH_P_EVE_01_Blueprint_C:ReceiveTick" for a function's path (its class and its name).
function FrameHook.label(path)
    return path:match("([^%.]+)$") or path
end

function FrameHook:_hook(path)
    local ok, err = pcall(self._d.registerHook, path, function() self:fire() end)
    self._hooked[path] = ok
    if ok then
        self._paths[#self._paths + 1] = path
        self._log:info("SBCoop runs from the game's own %s, on its game thread", FrameHook.label(path))
    else
        self._log:warnOnce("frame-hook:" .. path, "cannot hook %s: %s", path, tostring(err))
    end
end

-- Sets the per-frame work without registering any hook (a test's frame calls fire()).
function FrameHook:attach(onFrame)
    self._onFrame = onFrame
end

-- A hooked function's callback: the frame work, at most once per engine frame, on the game thread only.
function FrameHook:fire()
    if self._busy or not self._onFrame then return end -- never nested in itself
    local onGameThread = self._d.onGameThread
    if onGameThread and not onGameThread() then
        self.offThread = self.offThread + 1
        return
    end
    if self._d.blocked and self._d.blocked() then return end -- nor inside the mod's own tick
    -- busy from here: the frame counter's own UFunction call can make UE4SS run a queued background tick inside it,
    -- which then sees busy and does nothing
    self._busy = true
    local frameOf = self._d.frameOf
    local frame = frameOf and frameOf() or nil
    local okClock, now = pcall(self._d.clock)
    if (frame ~= nil and frame == self._lastFrame) or not okClock or type(now) ~= "number" then
        self._busy = false -- another hooked function ran this frame already (or no clock)
        return
    end
    if frame ~= nil then self._lastFrame = frame end
    local ok, err = pcall(self._onFrame, now)
    self._busy = false
    if not ok then self._log:warnOnce("frame:" .. tostring(err), "per-frame work failed: %s", tostring(err)) end
    self._lastFire = now
    self.counter.n = self.counter.n + 1
    self._fires = self._fires + 1
    if not self._windowStart or now - self._windowStart >= 1000 then
        if self._windowStart then self._rate = self._fires * 1000 / (now - self._windowStart) end
        self._windowStart, self._fires = now, 0
    end
    if not self._told then
        self._told = true
        self._log:info("other players move once per frame")
    end
end

-- Whether frames drive the pose work now (a hooked function ran within ACTIVE_MS).
function FrameHook:active(now)
    return self._lastFire ~= false and now - self._lastFire < FrameHook.ACTIVE_MS
end

function FrameHook:busy() return self._busy end

-- Frames per second seen (coop_dump), 0 before a full second.
function FrameHook:rate() return self._rate end

-- Whether the ClientRestart hook is in (the game's functions are looked for at each level start).
function FrameHook:registered() return self._restartHooked end

-- The per-frame functions hooked so far (coop_dump).
function FrameHook:paths() return self._paths end

return FrameHook
