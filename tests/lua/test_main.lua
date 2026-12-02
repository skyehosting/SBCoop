-- Loads the real main.lua with fake UE4SS globals and a fake package.loadlib, as UE4SS would.
local Fake = require("fake_ue")
local FakeNet = require("fake_net")

local MOD = rawget(_G, "SBCOOP_MOD_SCRIPTS") or "mod/SBCoop/Scripts/"

local function withGlobals(globals, fn)
    local saved = {}
    for k, v in pairs(globals) do saved[k] = { v = _G[k] } ; _G[k] = v end
    local ok, err = pcall(fn)
    for k, s in pairs(saved) do _G[k] = s.v end
    if not ok then error(err, 0) end
end

-- main.lua writes Mods/SBCoop/settings.txt next to Scripts/ (through settings.txt.tmp, keeping a .bak);
-- remove what the test created.
local function settingsPath() return (MOD:gsub("Scripts/$", "")) .. "settings.txt" end
local function removeIfNew(existed)
    if not existed then
        for _, suffix in ipairs({ "", ".tmp", ".bak" }) do os.remove(settingsPath() .. suffix) end
    end
end

test("main.lua loads, registers commands and starts the tick", function()
    local existed = io.open(settingsPath(), "r")
    if existed then existed:close() end
    local api = FakeNet.api({})
    local printed, commands, loops, queue = {}, {}, {}, {}
    local realLoadlib = package.loadlib
    local loadedPath
    package.loadlib = function(path, symbol)
        loadedPath = path
        eq(symbol, "luaopen_SBCoopNet")
        return function() for k, v in pairs(api) do if type(v) == "function" and k:match("^SB") then _G[k] = v end end end
    end
    package.loaded["UEHelpers"] = { GetPlayer = function() return Fake.invalid end }
    for _, m in ipairs({ "Bootstrap", "CoopSession", "ConsoleCommands" }) do package.loaded[m] = nil end
    local ok, err = pcall(withGlobals, {
        print = function(t) printed[#printed + 1] = t end,
        FName = Fake.FName, StaticFindObject = Fake.StaticFindObject, LoadAsset = Fake.LoadAsset,
        RegisterConsoleCommandGlobalHandler = function(n, f) commands[n] = f end,
        LoopAsync = function(_, f) loops[#loops + 1] = f end,
        ExecuteInGameThread = function(f) queue[#queue + 1] = f end,
    }, function()
        local chunk = assert(loadfile(MOD .. "main.lua"))
        chunk()
        truthy(loops[1], "tick loop started")
        loops[1]()
        for _, f in ipairs(queue) do f() end
    end)
    package.loadlib = realLoadlib
    package.loaded["UEHelpers"] = nil
    removeIfNew(existed ~= nil)
    if not ok then error(err, 0) end
    truthy(loadedPath:find("SBCoop[\\/]Native[\\/]SBCoopNet%.dll$"), "DLL from Mods/SBCoop/Native: " .. tostring(loadedPath))
    for _, name in ipairs({ "host", "connect", "coop_disconnect", "leave", "coop_stophost", "coop_status",
        "coop_name", "coop_mirror", "coop_outfit", "coop_cutscene", "coop_dump", "coop_debug", "coop_help", "coop_autoconnect", "coop_reconnect",
        "coop_invite", "coop_join", "coop_accept", "coop_autoaccept", "coop_code", "coop_netcheck", "coop_forget",
        "coop_admission", "coop_enemies", "coop_enemykey", "coop_enemyrange", "coop_enemyopacity", "coop_enemyprobe",
        "coop_perflog" }) do
        truthy(commands[name], "command " .. name)
    end
    local all = table.concat(printed)
    truthy(all:find("SBCoop 1.3.1 loaded", 1, true), all)
    falsy(all:find("tick failed", 1, true), all)
    -- the freeze recorder watches from load: Mods/SBCoop/freeze.txt (beside settings.txt), the mod's version
    local watch = api.freezeWatches[1]
    truthy(watch, "the freeze watch started")
    eq(#api.freezeWatches, 1, "once")
    eq(watch.path, (MOD:gsub("[\\/][Ss][Cc][Rr][Ii][Pp][Tt][Ss][\\/]$", "\\")) .. "freeze.txt")
    eq(watch.version, "1.3.1")
    eq(api.beats[1], "tick", "the tick beats")
    eq(api.beats[#api.beats], "tick end")
end)

test("main.lua finds Native/ next to the scripts folder whatever its case", function()
    -- UE4SS reports the folder as "...\Mods\SBCoop\scripts\main.lua" (lowercase) in the real game.
    local source = assert(io.open(MOD .. "main.lua", "r")):read("a")
    for _, folder in ipairs({ "scripts", "Scripts", "SCRIPTS" }) do
        local fakePath = "C:\\Games\\SB\\ue4ss\\Mods\\SBCoop\\" .. folder .. "\\main.lua"
        local loadedPath
        local realLoadlib = package.loadlib
        package.loadlib = function(path) loadedPath = path; return nil, "stop here" end
        local ok, err = pcall(withGlobals, { print = function() end }, function()
            assert(load(source, "@" .. fakePath))()
        end)
        package.loadlib = realLoadlib
        if not ok then error(err, 0) end
        eq(loadedPath, "C:\\Games\\SB\\ue4ss\\Mods\\SBCoop\\Native/SBCoopNet.dll", folder)
    end
end)

test("main.lua disables itself cleanly when the DLL is missing", function()
    local printed = {}
    local realLoadlib = package.loadlib
    package.loadlib = function() return nil, "The specified module could not be found." end
    local ok, err = pcall(withGlobals, { print = function(t) printed[#printed + 1] = t end }, function()
        assert(loadfile(MOD .. "main.lua"))()
    end)
    package.loadlib = realLoadlib
    if not ok then error(err, 0) end
    truthy(table.concat(printed):find("SBCoop is disabled", 1, true))
end)
