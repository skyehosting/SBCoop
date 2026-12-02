-- coop_perflog [seconds 10-3600 | off] (1.3.0, spec 1.3.0 section 5): the Lua side of the performance log, to tell the
-- mod's hitches from the system's. SBCoopNet.dll's PerfRecorder does the measuring and the writing (a preallocated ring
-- per frame, a writer thread that makes no engine call, Mods/SBCoop/perflog.txt): this class starts and stops it, marks
-- the frame and the mod's sections in it (1 tick, 2 send, 3 copies, 4 enemies, 5 build, 6 other), tags frames with
-- notes ("copy built 120 ms", "look read") and hands it the Lua heap size once a second.
-- Off (the normal case) every per-frame call is one branch and nothing more: no call into the DLL, no format, no
-- table. A DLL from before 1.3.0 has no SBPerf_* (NetLink:hasPerf): the command says so and the log never turns on.
-- Privacy: the replies and log lines name the file as Mods/SBCoop/perflog.txt, never the full path (a user folder).
local PerfLog = {}
PerfLog.__index = PerfLog

-- The section ids the DLL sums the mod's time by (SBPerf_Begin / SBPerf_End).
PerfLog.TICK = 1     -- the session tick (runTick)
PerfLog.SEND = 2     -- your pose sent (LocalBroadcast:frame)
PerfLog.COPIES = 3   -- the copies of others moved (RemotePlayers:frame)
PerfLog.ENEMIES = 4  -- enemy streaming (EnemyWatch / EnemyStream)
PerfLog.BUILD = 5    -- a copy built (inside COPIES or the tick)
PerfLog.OTHER = 6

PerfLog.DEFAULT_SECONDS = 600
PerfLog.MIN_SECONDS = 10
PerfLog.MAX_SECONDS = 3600
PerfLog.SHOWN_PATH = "Mods/SBCoop/perflog.txt"
PerfLog.KB_EVERY_MS = 1000
PerfLog.USAGE = "usage: coop_perflog [seconds 10-3600 | off]  (default 600: record frame times to " .. PerfLog.SHOWN_PATH .. ")"
PerfLog.TOO_OLD = "the perf log needs the SBCoopNet.dll of SBCoop 1.3.0: this one is too old (reinstall SBCoop)"

---@param deps { net: table (NetLink), clock: fun(): number (ms), log: table, say: fun(fmt: string, ...),
---              path: string (the full path of perflog.txt), version: string (the mod's), memory: (fun(): number)|nil
---              (the Lua heap in KB; default collectgarbage("count")) }
function PerfLog.new(deps)
    return setmetatable({ _d = deps, _on = false, _until = 0, _nextKB = 0 }, PerfLog)
end

-- `s` with every plain occurrence of `find` replaced by `by` (no patterns: a path is full of magic characters).
local function replacePlain(s, find, by)
    if find == nil or find == "" then return s end
    local out, i = {}, 1
    while true do
        local a, b = s:find(find, i, true)
        if not a then break end
        out[#out + 1] = s:sub(i, a - 1)
        out[#out + 1] = by
        i = b + 1
    end
    out[#out + 1] = s:sub(i)
    return table.concat(out)
end

-- 600 -> "10 min", 90 -> "1 min 30 s", 10 -> "10 s"
local function duration(seconds)
    local minutes, rest = seconds // 60, seconds % 60
    if minutes == 0 then return string.format("%d s", rest) end
    if rest == 0 then return string.format("%d min", minutes) end
    return string.format("%d min %d s", minutes, rest)
end

-- The DLL's why, without the user's folder (it may name the file it could not open, with either slash).
function PerfLog:_private(why)
    local path = tostring(self._d.path or "")
    local folder = path:match("^(.*[/\\])[^/\\]*$") or ""
    why = tostring(why or "")
    for _, p in ipairs({ { path, PerfLog.SHOWN_PATH }, { folder, "Mods/SBCoop/" } }) do
        why = replacePlain(why, p[1], p[2])
        why = replacePlain(why, (p[1]:gsub("/", "\\")), p[2])
    end
    return why
end

-- The file's first line from the mod (the DLL adds its own: QPF, Windows, modules, RAM).
function PerfLog:_header(seconds)
    local d = self._d
    local ok, dll = pcall(d.net.version, d.net)
    return string.format("SBCoop %s perf log, %d s; DLL %s; %s; sections: 1 tick, 2 send, 3 copies, 4 enemies, "
        .. "5 build, 6 other", tostring(d.version), seconds, ok and tostring(dll) or "?", _VERSION)
end

-- coop_perflog's handler: params[1] is the seconds (10-3600, default 600) or "off". -> the reply (text or lines)
function PerfLog:command(params)
    local arg = params and params[1]
    if arg ~= nil and tostring(arg):lower() == "off" then return self:stop() end
    local seconds = PerfLog.DEFAULT_SECONDS
    if arg ~= nil then
        seconds = math.tointeger(tonumber(arg))
        if not seconds or seconds < PerfLog.MIN_SECONDS or seconds > PerfLog.MAX_SECONDS then return PerfLog.USAGE end
    end
    return self:start(seconds)
end

function PerfLog:start(seconds)
    local d = self._d
    if not d.net:hasPerf() then return PerfLog.TOO_OLD end
    local now = d.clock()
    if self._on then
        return string.format("the perf log is already running (%d s left; coop_perflog off stops it)",
            math.max(0, (self._until - now) // 1000))
    end
    -- (1.3.0 review) The DLL is pinned and its recorder outlives this Lua state: after UE4SS restarted the mods, a
    -- recording of the old state may still be writing (the DLL would refuse "already recording"). Stop it first.
    if d.net:perfActive() then
        d.net:perfStop()
        d.log:info("perf log: stopped one left running by a mod reload")
    end
    -- (1.3.0 review) the seconds go to the DLL too: its writer stops by itself even when no tick runs
    local ok, why = d.net:perfStart(d.path, self:_header(seconds), seconds)
    if not ok then
        why = self:_private(why)
        d.log:warn("the perf log could not start: %s", why)
        return "the perf log could not start: " .. why
    end
    -- the first tick hands over the Lua KB at once
    self._on, self._until, self._nextKB = true, now + seconds * 1000, -math.huge
    d.log:info("perf log on for %d s: %s", seconds, PerfLog.SHOWN_PATH)
    return { string.format("perf log on for %d s: writing %s", seconds, PerfLog.SHOWN_PATH),
        string.format("it stops by itself in %s (coop_perflog off stops it sooner); then send that file",
            duration(seconds)) }
end

function PerfLog:stop()
    if not self._on then
        -- (1.3.0 review) a recording left running by the Lua state before a mod reload: the DLL still writes
        local d = self._d
        if not d.net:perfActive() then return "the perf log is not running" end
        d.net:perfStop()
        d.log:info("perf log off: one left running by a mod reload; %s written", PerfLog.SHOWN_PATH)
        return "perf log off: stopped one left running by a mod reload; " .. PerfLog.SHOWN_PATH
            .. " is written (send it)"
    end
    self._on = false
    self._d.net:perfStop()
    self._d.log:info("perf log off: %s written", PerfLog.SHOWN_PATH)
    return "perf log off: " .. PerfLog.SHOWN_PATH .. " is written (send it)"
end

function PerfLog:active() return self._on end

-- First thing in every frame (the DLL measures from frame to frame).
function PerfLog:frame()
    if not self._on then return end
    self._d.net:perfFrame()
end

function PerfLog:begin(section)
    if not self._on then return end
    self._d.net:perfBegin(section)
end

-- ends what begin(section) began (`end` is a Lua keyword)
function PerfLog:finish(section)
    if not self._on then return end
    self._d.net:perfEnd(section)
end

local function ended(net, section, ok, ...)
    net:perfEnd(section)
    if not ok then error((...), 0) end
    return ...
end

-- fn(...) timed as `section` -> fn's results. Off: a plain call. On: a raising fn still ends its section and the
-- same error is raised on (its message unchanged).
function PerfLog:section(section, fn, ...)
    if not self._on then return fn(...) end
    local net = self._d.net
    net:perfBegin(section)
    return ended(net, section, pcall(fn, ...))
end

-- Tags this frame: note("look read") or note("copy built %d ms", ms) (formatted only while on; at most 80 chars).
function PerfLog:note(fmt, ...)
    if not self._on then return end
    if select("#", ...) > 0 then
        local ok, text = pcall(string.format, fmt, ...)
        fmt = ok and text or fmt
    end
    self._d.net:perfNote(fmt)
end

-- From the session tick: the auto-stop, then once a second whether the DLL still writes (it stops by itself at its
-- 4 MiB cap) and the Lua heap size.
function PerfLog:tick(now)
    if not self._on then return end
    local d = self._d
    if now >= self._until then
        self:stop()
        d.say("perf log done: %s is written (send it)", PerfLog.SHOWN_PATH)
        return
    end
    if now < self._nextKB then return end
    self._nextKB = now + PerfLog.KB_EVERY_MS
    if not d.net:perfActive() then
        self._on = false
        d.log:info("perf log: the DLL stopped writing (its size cap?)")
        d.say("perf log stopped by the DLL (the end of %s says why)", PerfLog.SHOWN_PATH)
        return
    end
    local kb = d.memory and d.memory() or collectgarbage("count")
    d.net:perfLuaKB(math.floor(kb + 0.5))
end

return PerfLog
