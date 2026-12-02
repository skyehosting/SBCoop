-- 1.3.0: tests for the perf_lua group (each fails before its feature and passes with it).
-- The Lua side of the performance log (spec 1.3.0 section 5): PerfLog (coop_perflog, the per-frame sections, notes,
-- Lua KB once a second, the auto-stop) and NetLink's optional SBPerf_* bindings. Small fakes of its own: an api table
-- that records every SBPerf_* call, so a test can also prove that NOTHING was called (off, or an older DLL).
local NetLink = require("NetLink")
local PerfLog = require("PerfLog")
local FakeNet = require("fake_net")

-- Where the mod folder is on a player's machine: a user path, which no reply or log line may show.
local PATH = "C:/Users/SomePlayer/Games/StellarBlade/Mods/SBCoop/perflog.txt"

-- An api with the SBPerf_* bindings (opts.old: a DLL without them). api.calls lists every call in order as text.
local function perfApi(opts)
    opts = opts or {}
    local api = { calls = {}, on = false }
    local function rec(text) api.calls[#api.calls + 1] = text end
    function api.SBNet_Version() return "SBCoopNet 1.3.0" end
    function api.SBNet_Now() return 0 end
    if opts.old then return api end
    -- (1.3.0 review) like the DLL: an optional third argument, the seconds it stops by itself after; a start while
    -- it still records is refused ("already recording")
    function api.SBPerf_Start(path, header, ...)
        rec("Start")
        api.startPath, api.header, api.startArgs, api.seconds = path, header, 2 + select("#", ...), (...)
        if api.refuse then return nil, api.refuse end
        if api.on then return nil, "already recording" end
        api.on = true
        return true
    end
    function api.SBPerf_Stop() rec("Stop"); api.on = false end
    function api.SBPerf_Active() return api.on end
    function api.SBPerf_Frame() rec("Frame") end
    function api.SBPerf_Begin(id) rec("Begin " .. tostring(id)) end
    function api.SBPerf_End(id) rec("End " .. tostring(id)) end
    function api.SBPerf_Note(text) rec("Note " .. tostring(text)) end
    function api.SBPerf_LuaKB(kb) rec("LuaKB " .. tostring(kb)) end
    return api
end

-- A PerfLog on that api: s.said / s.lines are what it told the console and UE4SS.log; s.now drives its clock.
local function setup(opts)
    opts = opts or {}
    local s = { said = {}, lines = {}, now = 1000, kb = 2048.4 }
    s.api = opts.api or perfApi(opts)
    s.net = NetLink.new(s.api)
    local function line(fmt, ...) s.lines[#s.lines + 1] = string.format(fmt, ...) end
    s.log = { info = line, warn = line, warnOnce = function(_, _, fmt, ...) line(fmt, ...) end }
    s.log.info = function(_, fmt, ...) line(fmt, ...) end
    s.log.warn = function(_, fmt, ...) line(fmt, ...) end
    s.perf = PerfLog.new({ net = s.net, clock = function() return s.now end, log = s.log,
        say = function(fmt, ...) s.said[#s.said + 1] = string.format(fmt, ...) end, path = PATH, version = "1.3.0",
        memory = function() return s.kb end })
    return s
end

local function joined(reply)
    if type(reply) == "table" then return table.concat(reply, "\n") end
    return tostring(reply)
end

local function count(calls, prefix)
    local n = 0
    for _, c in ipairs(calls) do if c:sub(1, #prefix) == prefix then n = n + 1 end end
    return n
end

local function noUserPath(texts, what)
    for _, t in ipairs(texts) do
        falsy(t:find("SomePlayer", 1, true), what .. " shows the user path: " .. t)
    end
end

-- ---- NetLink's optional bindings ------------------------------------------------------------------
test("NetLink: SBPerf_* are optional bindings (an older DLL: nothing, no error)", function()
    local old = NetLink.new(perfApi({ old = true }))
    falsy(old:hasPerf(), "hasPerf on an older DLL")
    local ok, why = old:perfStart(PATH, "h")
    falsy(ok, "perfStart on an older DLL")
    eq(type(why), "string", "why")
    falsy(old:perfActive(), "perfActive on an older DLL")
    old:perfStop(); old:perfFrame(); old:perfBegin(1); old:perfEnd(1); old:perfNote("x"); old:perfLuaKB(1)

    local api = perfApi()
    local net = NetLink.new(api)
    truthy(net:hasPerf(), "hasPerf")
    truthy(net:perfStart(PATH, "header"), "perfStart")
    eq(api.startPath, PATH, "the path given to the DLL")
    truthy(net:perfActive(), "perfActive")
    net:perfFrame(); net:perfBegin(3); net:perfEnd(3); net:perfLuaKB(12)
    net:perfNote("bad\1line\n" .. string.rep("x", 200))
    local note = api.calls[#api.calls]:sub(6)
    eq(#note, 80, "a note is at most 80 chars")
    falsy(note:find("[%z\1-\31]"), "a note has no control characters")
    eq(table.concat(api.calls, ",", 1, 5), "Start,Frame,Begin 3,End 3,LuaKB 12", "calls in order")
    api.refuse = "could not open the file"
    net:perfStop()
    local ok2, why2 = net:perfStart(PATH, "header")
    falsy(ok2, "a refused start")
    eq(why2, "could not open the file", "the DLL's why")
end)

test("NetLink: a binding that raises is caught", function()
    local api = perfApi()
    api.SBPerf_Frame = function() error("boom") end
    api.SBPerf_Start = function() error("boom") end
    local net = NetLink.new(api)
    net:perfFrame()
    local ok = net:perfStart(PATH, "h")
    falsy(ok, "a start that raised")
end)

-- ---- the command ------------------------------------------------------------------------------------
test("coop_perflog on an older DLL says the DLL is too old, and frame/section/note cost nothing", function()
    local s = setup({ old = true })
    local reply = joined(s.perf:command({}))
    truthy(reply:lower():find("too old", 1, true), "says the DLL is too old: " .. reply)
    falsy(s.perf:active(), "active")
    s.perf:frame()
    local a, b = s.perf:section(PerfLog.TICK, function(x, y) return x + 1, y end, 1, "two")
    eq(a, 2, "section returns fn's results"); eq(b, "two", "second result")
    s.perf:begin(PerfLog.SEND); s.perf:finish(PerfLog.SEND)
    s.perf:note("copy built %d ms", 120)
    s.perf:tick(5000)
    eq(#s.api.calls, 0, "no SBPerf call at all")
end)

test("coop_perflog starts the log: path, default 600 s, when it stops, header with the versions", function()
    local s = setup()
    local reply = joined(s.perf:command({}))
    truthy(s.perf:active(), "active")
    eq(s.api.startPath, PATH, "the DLL writes the mod folder's perflog.txt")
    truthy(reply:find("Mods/SBCoop/perflog.txt", 1, true), "says the path: " .. reply)
    truthy(reply:find("600 s", 1, true), "says the default 600 s: " .. reply)
    truthy(reply:find("10 min", 1, true), "says when it stops: " .. reply)
    truthy(reply:find("coop_perflog off", 1, true), "says how to stop it: " .. reply)
    truthy(s.api.header:find("1.3.0", 1, true), "header has the mod version")
    truthy(s.api.header:find("SBCoopNet 1.3.0", 1, true), "header has the DLL version")
    truthy(s.api.header:find("1 tick", 1, true), "header names the sections")
    noUserPath({ reply }, "the reply")
    noUserPath(s.lines, "the log")
    -- already running
    local again = joined(s.perf:command({ "60" }))
    truthy(again:find("already", 1, true), "already running: " .. again)
    eq(count(s.api.calls, "Start"), 1, "one start")
end)

test("coop_perflog takes 10-3600 seconds or off; anything else is the usage", function()
    for _, bad in ipairs({ "9", "3601", "abc", "1.5", "-20" }) do
        local s = setup()
        local reply = joined(s.perf:command({ bad }))
        truthy(reply:find("usage: coop_perflog", 1, true), bad .. " -> usage: " .. reply)
        falsy(s.perf:active(), bad .. " starts nothing")
        eq(#s.api.calls, 0, bad .. " calls nothing")
    end
    local s = setup()
    local reply = joined(s.perf:command({ "10" }))
    truthy(reply:find("10 s", 1, true), "10 s: " .. reply)
    truthy(s.perf:active(), "10 s starts")
    local t = setup()
    truthy(joined(t.perf:command({ "3600" })):find("60 min", 1, true), "3600 s says 60 min")
end)

test("coop_perflog off stops it; off when not running says so", function()
    local s = setup()
    local idle = joined(s.perf:command({ "off" }))
    truthy(idle:find("not running", 1, true), "not running: " .. idle)
    eq(#s.api.calls, 0, "off when idle calls nothing")
    s.perf:command({ "60" })
    local reply = joined(s.perf:command({ "OFF" }))
    falsy(s.perf:active(), "stopped")
    eq(s.api.calls[#s.api.calls], "Stop", "SBPerf_Stop called")
    truthy(reply:find("Mods/SBCoop/perflog.txt", 1, true), "says where the file is: " .. reply)
    s.perf:frame()
    eq(s.api.calls[#s.api.calls], "Stop", "off again: frame calls nothing")
end)

test("a start the DLL refuses says why (without the user path) and stays off", function()
    local s = setup()
    s.api.refuse = "could not open " .. PATH
    local reply = joined(s.perf:command({}))
    falsy(s.perf:active(), "off")
    truthy(reply:find("could not open", 1, true), "says why: " .. reply)
    noUserPath({ reply }, "the reply")
    noUserPath(s.lines, "the log")
    s.perf:frame()
    eq(#s.api.calls, 1, "only the refused start was called")
end)

-- ---- per frame --------------------------------------------------------------------------------------
test("on: frame, section, begin/finish and note reach the DLL in order", function()
    local s = setup()
    s.perf:start(60)
    s.api.calls = {}
    s.perf:frame()
    local r1, r2 = s.perf:section(PerfLog.COPIES, function(a) s.api.calls[#s.api.calls + 1] = "fn " .. a; return a, "x" end, 7)
    eq(r1, 7, "section result 1"); eq(r2, "x", "section result 2")
    s.perf:begin(PerfLog.ENEMIES)
    s.perf:note("copy built %d ms", 120)
    s.perf:note("look read")
    s.perf:finish(PerfLog.ENEMIES)
    eq(table.concat(s.api.calls, ","), "Frame,Begin 3,fn 7,End 3,Begin 4,Note copy built 120 ms,Note look read,End 4",
        "calls")
end)

test("on: a section whose function raises still ends the section and raises the same error", function()
    local s = setup()
    s.perf:start(60)
    s.api.calls = {}
    local ok, err = pcall(s.perf.section, s.perf, PerfLog.SEND, function() error("send failed", 0) end)
    falsy(ok, "raised")
    eq(err, "send failed", "the same error")
    eq(table.concat(s.api.calls, ","), "Begin 2,End 2", "the section was ended")
end)

test("section ids: 1 tick, 2 send, 3 copies, 4 enemies, 5 build, 6 other", function()
    eq(PerfLog.TICK, 1); eq(PerfLog.SEND, 2); eq(PerfLog.COPIES, 3); eq(PerfLog.ENEMIES, 4)
    eq(PerfLog.BUILD, 5); eq(PerfLog.OTHER, 6)
end)

test("off: one branch per call, nothing reaches the DLL (and no format is done for a note)", function()
    local s = setup()
    s.perf:frame()
    s.perf:begin(1); s.perf:finish(1)
    eq(s.perf:section(1, function() return "ran" end), "ran", "section runs fn")
    local formatted = false
    local arg = setmetatable({}, { __tostring = function() formatted = true; return "x" end })
    s.perf:note("copy %s", arg)
    falsy(formatted, "a note's format is not done while off")
    s.perf:tick(99999)
    eq(#s.api.calls, 0, "no call")
end)

-- ---- the tick ---------------------------------------------------------------------------------------
test("tick: Lua KB once a second, and the log stops by itself after its seconds", function()
    local s = setup()
    s.now = 1000
    s.perf:start(10)
    s.api.calls = {}
    for _, t in ipairs({ 1000, 1300, 1999, 2000, 2500, 3100 }) do s.perf:tick(t) end
    eq(count(s.api.calls, "LuaKB"), 3, "LuaKB at 1000, 2000, 3100")
    eq(s.api.calls[1], "LuaKB 2048", "whole KB")
    eq(count(s.api.calls, "Stop"), 0, "not yet stopped")
    s.perf:tick(10999)
    truthy(s.perf:active(), "still on before 10 s")
    s.perf:tick(11000)
    falsy(s.perf:active(), "off after 10 s")
    eq(s.api.calls[#s.api.calls], "Stop", "SBPerf_Stop")
    truthy(joined(s.said):find("Mods/SBCoop/perflog.txt", 1, true), "says it is done and where: " .. joined(s.said))
    noUserPath(s.said, "the console")
    local n = #s.api.calls
    s.perf:tick(12000); s.perf:frame()
    eq(#s.api.calls, n, "nothing after the stop")
end)

test("tick: when the DLL stopped by itself (the 4 MiB cap), the log turns off and says so", function()
    local s = setup()
    s.perf:start(600)
    s.perf:tick(1000)
    s.api.on = false -- the DLL hit its cap
    s.perf:tick(2000)
    falsy(s.perf:active(), "off")
    truthy(joined(s.said):find("perflog.txt", 1, true), "said: " .. joined(s.said))
    local n = #s.api.calls
    s.perf:frame()
    eq(#s.api.calls, n, "frame calls nothing")
end)

-- ---- a recording left running by a reloaded Lua state (1.3.0 review) -----------------------------------
-- The DLL is pinned and its recorder outlives the Lua state: after UE4SS restarts the mods, a new PerfLog (off) finds
-- the DLL still writing.
test("a recording left by a reloaded Lua state: coop_perflog off stops it", function()
    local s = setup()
    s.api.on = true -- the old Lua state's recording
    falsy(s.perf:active(), "the new PerfLog is off")
    local reply = joined(s.perf:command({ "off" }))
    eq(count(s.api.calls, "Stop"), 1, "SBPerf_Stop called: " .. table.concat(s.api.calls, ","))
    falsy(s.api.on, "the DLL stopped")
    falsy(reply:find("not running", 1, true), "not 'not running': " .. reply)
    truthy(reply:find("left running", 1, true), "says a leftover was stopped: " .. reply)
    truthy(reply:find("Mods/SBCoop/perflog.txt", 1, true), "says where the file is: " .. reply)
    falsy(s.perf:active(), "still off")
    noUserPath({ reply }, "the reply")
    -- and off again: nothing left, nothing called
    local again = joined(s.perf:command({ "off" }))
    truthy(again:find("not running", 1, true), "then not running: " .. again)
    eq(count(s.api.calls, "Stop"), 1, "no second stop")
end)

test("a recording left by a reloaded Lua state: a new coop_perflog stops it first, then starts", function()
    local s = setup()
    s.api.on = true
    local reply = joined(s.perf:command({ "60" }))
    falsy(reply:find("could not start", 1, true), "starts: " .. reply)
    truthy(s.perf:active(), "on")
    truthy(s.api.on, "the DLL records")
    eq(table.concat(s.api.calls, ","), "Stop,Start", "the leftover stopped, then a new start")
    truthy(reply:find("perf log on for 60 s", 1, true), "the usual reply: " .. reply)
    -- an ordinary start (nothing left over) calls no stop
    local t = setup()
    t.perf:command({ "60" })
    eq(table.concat(t.api.calls, ","), "Start", "no stop when the DLL was idle")
end)

test("the dump's perf line reads the DLL: on while a leftover recording writes", function()
    local DiagnosticDump = require("DiagnosticDump")
    local s = setup()
    local lines = {}
    local function add(fmt, ...) lines[#lines + 1] = string.format(fmt, ...) end
    local dump = DiagnosticDump.new({ native = s.net, perf = s.perf })
    dump:_perfLine(add)
    eq(lines[1], "perf log: off (coop_perflog starts it)", "idle")
    s.api.on = true -- left by a reloaded Lua state
    lines = {}
    dump:_perfLine(add)
    truthy(lines[1]:find("perf log: on, writing Mods/SBCoop/perflog.txt", 1, true), "on: " .. tostring(lines[1]))
    truthy(lines[1]:find("coop_perflog off", 1, true), "says how to stop it: " .. tostring(lines[1]))
    s.api.on = false
    s.perf:start(60)
    lines = {}
    dump:_perfLine(add)
    eq(lines[1], "perf log: on, writing Mods/SBCoop/perflog.txt", "this state's recording")
end)

-- ---- the DLL's own deadline (1.3.0 review) -----------------------------------------------------------------
-- The Lua auto-stop runs only from the tick (no frames and offline: no tick), so the seconds also go to the DLL, whose
-- writer stops by itself. An older DLL ignores the extra argument.
test("SBPerf_Start gets the seconds as its third argument (the DLL stops by itself without ticks)", function()
    local s = setup()
    s.perf:command({ "90" })
    eq(s.api.seconds, 90, "the seconds reach SBPerf_Start")
    eq(s.api.startArgs, 3, "three arguments")
    local t = setup()
    t.perf:command({})
    eq(t.api.seconds, PerfLog.DEFAULT_SECONDS, "the default 600 s")
    -- NetLink without seconds passes only two (as before)
    local api = perfApi()
    NetLink.new(api):perfStart(PATH, "h")
    eq(api.startArgs, 2, "no third argument when none is given")
    -- the shared fake records them too
    local shared = FakeNet.api({})
    local perf = PerfLog.new({ net = NetLink.new(shared), clock = function() return 0 end,
        log = { info = function() end, warn = function() end }, say = function() end,
        path = "C:/fake/SBCoop/perflog.txt", version = "1.3.0" })
    perf:start(45)
    eq(shared.perf.seconds, 45, "fake_net records the seconds")
end)

-- ---- the shared fake's SBPerf_* -----------------------------------------------------------------------
test("fake_net: SBPerf_* fakes record the calls; makeNoPerf removes them", function()
    local api = FakeNet.api({})
    local net = NetLink.new(api)
    truthy(net:hasPerf(), "the fake has the perf bindings")
    local said = {}
    local perf = PerfLog.new({ net = net, clock = function() return 0 end,
        log = { info = function() end, warn = function() end }, say = function(f, ...) said[#said + 1] = f end,
        path = "C:/fake/SBCoop/perflog.txt", version = "1.3.0" })
    perf:start(60)
    truthy(perf:active(), "started on the fake")
    perf:frame(); perf:section(PerfLog.TICK, function() end); perf:note("look read")
    eq(api.perf.path, "C:/fake/SBCoop/perflog.txt", "path")
    eq(table.concat(api.perf.calls, ","), "Start,Frame,Begin 1,End 1,Note look read", "calls")
    perf:stop()
    falsy(api.perf.on, "stopped")
    local old = FakeNet.api({})
    old.makeNoPerf()
    falsy(NetLink.new(old):hasPerf(), "makeNoPerf: an older DLL")
    local older = FakeNet.api({})
    older.makeOld()
    falsy(NetLink.new(older):hasPerf(), "makeOld: no perf either")
end)
