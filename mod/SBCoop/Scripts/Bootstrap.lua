-- Composition root: builds every SBCoop object from an environment of UE4SS globals, registers
-- the console commands and starts the tick. main.lua passes the real globals; tests pass fakes.
local AnimationThreading = require("AnimationThreading")
local AppearanceReader = require("AppearanceReader")
local AutoAccept = require("AutoAccept")
local AutoConnect = require("AutoConnect")
local ChainFlipCheck = require("ChainFlipCheck")
local Clipboard = require("Clipboard")
local CodesFile = require("CodesFile")
local ComponentFactory = require("ComponentFactory")
local ConsoleCommands = require("ConsoleCommands")
local ConsoleVariables = require("ConsoleVariables")
local CoopSession = require("CoopSession")
local CutsceneWatch = require("CutsceneWatch")
local FrameHook = require("FrameHook")
local EngineFrame = require("EngineFrame")
local DiagnosticDump = require("DiagnosticDump")
local EquippedItems = require("EquippedItems")
local FinishedPoseLocator = require("FinishedPoseLocator")
local FriendBook = require("FriendBook")
local GameConsole = require("GameConsole")
local GameItemTables = require("GameItemTables")
local GameMeshWatch = require("GameMeshWatch")
local GameOutfit = require("GameOutfit")
local HostInvites = require("HostInvites")
local InviteCommands = require("InviteCommands")
local JoinProgress = require("JoinProgress")
local LocalAvatar = require("LocalAvatar")
local LocalBroadcast = require("LocalBroadcast")
local NetCheck = require("NetCheck")
local NetSettings = require("NetSettings")
local PeerBook = require("PeerBook")
local PerfLog = require("PerfLog")
local PlayerLookup = require("PlayerLookup")
local PoseArrayLocator = require("PoseArrayLocator")
local SourcePoseLocator = require("SourcePoseLocator")
local SessionRoster = require("SessionRoster")
local SoundProbe = require("SoundProbe")
local EnemyCapture = require("EnemyCapture")
local EnemyFinder = require("EnemyFinder")
local EnemyProbe = require("EnemyProbe")
local EnemySettings = require("EnemySettings")
local EnemyStream = require("EnemyStream")
local EnemyWatch = require("EnemyWatch")
local KeyBinds = require("KeyBinds")
local SoundShare = require("SoundShare")
local Teleporter = require("Teleporter")
local TravelCheck = require("TravelCheck")
local PoseCapture = require("PoseCapture")
local Protocol = require("Protocol")
local Puppet = require("Puppet")
local RelayConnection = require("RelayConnection")
local RemotePlayers = require("RemotePlayers")
local SaveFileEquipment = require("SaveFileEquipment")
local Settings = require("Settings")
local UObjects = require("UObjects")
local ViewCone = require("ViewCone")
local VanillaCatalog = require("VanillaCatalog")

local Bootstrap = {}

---@param env { FName, EFindName, StaticFindObject, LoadAsset, FindAllOf, RegisterConsoleCommandGlobalHandler, LoopAsync, ExecuteInGameThread, RegisterHook, io, os: table|nil, time: (fun(): integer)|nil, date: (fun(format: string, time: integer): string)|nil }
---@param net table     NetLink (SBNet_*)
---@param pose table    PoseLink (SBPose_*)
---@param config table  Config
---@param log table     Log
---@param modDir string folder of the mod, with a trailing slash
---@param modVersion string|nil  the mod's version (main.lua's MOD_VERSION), named in freeze.txt
function Bootstrap.start(env, net, pose, config, log, modDir, modVersion)
    -- The freeze recorder's breadcrumbs: the tick and every risky engine call say where the game thread is
    -- (SBNet_Beat, a short text); if they stop for 5 s, the DLL writes where it is stuck to freeze.txt.
    local function beat(step) net:beat(step) end
    -- objectPrint: how a kept engine object is known to be still the same live one (UObjects:hold/live)
    local objects = UObjects.new({ FName = env.FName, EFindName = env.EFindName, StaticFindObject = env.StaticFindObject,
        LoadAsset = env.LoadAsset, beat = beat, objectPrint = function(address) return pose:objectPrint(address) end })
    if not env.EFindName then
        log:warn("UE4SS has no EFindName table: names from other players will be added to the name pool")
    end
    local system = env.os or os
    local fs = { open = env.io.open, rename = system.rename, remove = system.remove }
    local settings = Settings.new(modDir .. "settings.txt", fs, log)
    settings:load()
    if not settings:get("name") then
        settings:set("name", "Eve" .. math.random(100, 999))
        settings:save()
    end

    local statics = nil
    local function getStatics()
        if not UObjects.valid(statics) then statics = env.StaticFindObject("/Script/Engine.Default__GameplayStatics") end
        return statics
    end

    -- the local player, checked by its print at every call (never UE4SS's UEHelpers, which asks a controller a level
    -- change freed whether it is valid: see PlayerLookup)
    local players = PlayerLookup.new({ FindAllOf = env.FindAllOf }, objects, function() return net:now() end, log)
    local function getController() return players:controller() end
    local avatar = LocalAvatar.new(function() return players:pawn() end, getStatics, objects)
    local factory = ComponentFactory.new(objects, log, beat)
    local locator = PoseArrayLocator.new(pose, log, beat)
    local reader = AppearanceReader.new(objects, log, config.MaxTracks, beat)
    -- your pose is read straight from your own parts once their bone array is found (no engine copy: 1.2.13 crash)
    local sourceLocator = SourcePoseLocator.new(pose, log, beat)
    -- and sent as the game draws it once that is confirmed (1.2.16: no ponytail flip); ChainFlipCheck measures it
    local finished = config.SendDrawnPose ~= false and FinishedPoseLocator.new(pose, log, beat, objects) or nil
    local chain = ChainFlipCheck.new(pose, objects)
    local capture = PoseCapture.new(pose, locator, factory, objects, log, config, beat, sourceLocator, finished, chain)
    local puppetDeps = { objects = objects, native = pose, locator = locator, factory = factory, log = log, config = config,
        beat = beat }
    -- coop_perflog (1.3.0): off, every call below is one branch; on, the DLL times the frame and the mod's sections
    -- (the console it speaks through is made below: its say looks the console up when it speaks)
    local console
    local perf = PerfLog.new({ net = net, clock = function() return net:now() end, log = log,
        say = function(...) console:say(...) end, path = modDir .. "perflog.txt", version = modVersion })
    local remotes = RemotePlayers.new(pose, log, function(id, name) return Puppet.new(id, name, puppetDeps) end, beat,
        perf)

    local function fallbackBody()
        local body = avatar:body()
        if not body then return nil end
        local ok, mesh = pcall(function() return body.SkeletalMesh end)
        return (ok and UObjects.valid(mesh)) and mesh or nil
    end

    local clock = env.time or os.time
    local function playerName() return Protocol.cleanName(settings:get("name") or "Player") end
    console = GameConsole.new(getController, objects, log)
    local connection = RelayConnection.new(net, log, playerName, function(...) console:say(...) end,
        config.AutoConnectGiveUpMinutes)
    -- the engine animates on the game thread while our pose is captured (UE4SS lock deadlock, see AnimationThreading)
    local consoleVariables = ConsoleVariables.new({ StaticFindObject = env.StaticFindObject,
        GetPlayerController = getController })
    local animation = AnimationThreading.new(consoleVariables, log)
    -- offThread: queued ticks that came on another thread than the game's and did nothing (coop_dump shows it);
    -- running: the tick is under way (a frame callback inside it does nothing)
    local ticks = { offThread = 0, running = false }
    local kismet = nil
    local function getKismet()
        if not UObjects.valid(kismet) then kismet = env.StaticFindObject("/Script/Engine.Default__KismetSystemLibrary") end
        return kismet
    end
    local engineFrame = EngineFrame.new({ kismet = getKismet, statics = getStatics, controller = getController })
    -- the player's own objects, whose Blueprint classes' per-frame functions run the mod (FrameHook)
    -- `hint`: the controller and pawn ClientRestart gave (the lookup may be in a backoff right then)
    local function playerObjects(hint)
        hint = hint or {}
        local controller = UObjects.valid(hint.controller) and hint.controller or players:controller()
        if not controller then return {} end
        local function field(name)
            local ok, v = pcall(function() return controller[name] end)
            return (ok and UObjects.valid(v)) and v or nil
        end
        local pawn = UObjects.valid(hint.pawn) and hint.pawn or field("Pawn") or players:pawn()
        return { pawn = pawn, controller = controller, camera = field("PlayerCameraManager"), hud = field("MyHUD") }
    end
    local startWatchdog -- below: the background tick while none of the game's functions runs
    -- once per frame, from a function the game itself runs on its game thread: the tick and the pose work run there
    local frames = FrameHook.new({ registerHook = config.GameThreadHooks ~= false and env.RegisterHook or nil,
        clock = function() return net:now() end, log = log, blocked = function() return ticks.running end,
        onGameThread = function() return net:onGameThread() end, frameOf = function() return engineFrame:current() end,
        objects = playerObjects, find = env.StaticFindObject, restarted = function() startWatchdog() end })
    -- what the game's equipment menu has on, each item's stock meshes, and the outfit others see (the game's)
    local catalog = VanillaCatalog.new(config.VanillaCatalogFolder or VanillaCatalog.folderFor(modDir), env.io.open, log)
        :preload() -- 1.2.28: read now, at load, not at the first full read in play
    local watch = GameMeshWatch.new({ log = log,
        registerHook = config.WatchGameMeshes ~= false and env.RegisterHook or nil, unregisterHook = env.UnregisterHook })
    local equipped = EquippedItems.new({ FindAllOf = env.FindAllOf, GetPlayerController = getController, watch = watch,
        saves = SaveFileEquipment.new(env.io.open), catalog = catalog, getenv = env.getenv,
        clock = function() return net:now() end })
    local outfit = GameOutfit.new({ equipped = equipped, settings = settings, config = config, log = log })
    -- in one of the game's cutscenes the others are hidden, and you on their screens
    local cutscene = CutsceneWatch.new({ settings = settings, config = config, log = log, controller = getController })
    local enemyWatch -- (1.3.0 review) built below; LocalBroadcast keeps the animation hold while it captures
    local broadcast = LocalBroadcast.new({ avatar = avatar, reader = reader, capture = capture, remotes = remotes,
        config = config, log = log, animation = animation, frames = frames, outfit = outfit, perf = perf,
        enemyHold = function() return enemyWatch ~= nil and enemyWatch:wantsHold() end })
    local peers = PeerBook.new(settings, log, clock)
    local friends = FriendBook.new(settings, log, clock)
    local netSettings = NetSettings.new({ settings = settings, native = net, config = config, log = log })
    local clipboard = Clipboard.new(net)
    local codes = CodesFile.new(modDir .. "codes.txt", fs, log)
    local invites = HostInvites.new({ native = net, net = netSettings, friends = friends, console = console,
        clipboard = clipboard, codes = codes, log = log, clock = clock })
    local autoAccept = AutoAccept.new({ native = net, invites = invites, net = netSettings, settings = settings,
        config = config, console = console })
    local join = JoinProgress.new({ native = net, console = console, clipboard = clipboard, codes = codes })
    local netCheck = NetCheck.new({ native = net, console = console })
    local session -- auto-connect dials through the session, which is built next
    local autoConnect = AutoConnect.new({
        settings = settings, peers = peers, connection = connection, native = net, console = console,
        date = env.date or os.date,
        dial = function(host, port, auto) return session:connect(host, port, auto) end,
        dialCode = function(code, auto, hostName) return session:joinCode(code, auto, hostName, not auto) end,
    })
    local roster = SessionRoster.new()
    -- sound sharing (1.2.24): the sounds the game starts on you go to the others' copies of you, and theirs to yours
    local sounds = SoundShare.new({ net = net, avatar = avatar, broadcast = broadcast, remotes = remotes, objects = objects,
        cutscene = cutscene, FindAllOf = env.FindAllOf, StaticFindObject = env.StaticFindObject, statics = getStatics,
        config = config, log = log, send = function(blob) return connection:send(Protocol.sound(blob), true) end,
        online = function() return connection:id() ~= nil end,
        -- 1.2.28: the sound paths found are kept past respawns and levels while the object is the same (its print)
        objectPrint = function(address) return pose:objectPrint(address) end, perf = perf })
    -- Enemy streaming (1.3.0; spec 1.3.0 sections 3 and 4). Its switch, key, ranges and opacity (saved):
    local enemies = EnemySettings.new({ settings = settings, config = config })
    local function send(text, droppable) return connection:send(text, droppable) end
    -- the characters near you, by your look and lock-on targets and (in a fight, at most once a second) a look through
    -- the loaded world's characters: one finder for both halves, so the world is looked through at most at its pace
    local enemyFinder = EnemyFinder.new({ avatar = avatar, objects = objects, statics = getStatics,
        world = function() return avatar:world() end, clock = function() return net:now() end,
        now = function() return net:now() end, log = log, beat = beat, config = config })
    -- the sending half: while the relay says a friend near you wants them (D), the enemies fighting you go out, their
    -- poses read as the game draws them (encoder slots 4..7) and their looks by a second reader of one track
    local enemyCapture = EnemyCapture.new({ pose = pose, finished = finished, objects = objects, log = log, beat = beat,
        config = config })
    enemyWatch = EnemyWatch.new({ finder = enemyFinder, avatar = avatar, capture = enemyCapture,
        reader = AppearanceReader.new(objects, log, 1, beat), send = send, config = config,
        clock = function() return net:now() end, log = log, beat = beat, animation = animation, frames = frames })
    -- the receiving half: a friend's enemies as copies (Puppets with no fallback body), built one per tick and never in
    -- a tick that built a player's copy, placed against where that friend and you are
    local enemyStream = EnemyStream.new({ objects = objects, native = pose,
        puppetFactory = function(key, name) return Puppet.new(key, name, puppetDeps) end,
        locationOf = function(id) return remotes:locationOf(id) end,
        builtThisTick = function() return remotes:builtThisTick() end,
        here = function()
            local t = avatar:bodyTransform()
            return t and t.location or nil
        end,
        finder = enemyFinder, settings = enemies, send = send, config = config, clock = function() return net:now() end,
        log = log, beat = beat })
    -- a change of the switch or a range goes to the relay at once (B), while connected (after the welcome's own)
    local function syncInterest()
        if connection:id() ~= nil then enemyStream:syncInterest() end
    end
    session = CoopSession.new({
        sounds = sounds,
        native = net, connection = connection, broadcast = broadcast, avatar = avatar, remotes = remotes, roster = roster,
        view = function() return ViewCone.read(getController()) end,
        settings = settings, peers = peers, friends = friends, autoConnect = autoConnect, config = config, log = log,
        console = console, net = netSettings, invites = invites, autoAccept = autoAccept, join = join, netCheck = netCheck,
        clipboard = clipboard, fallbackBody = fallbackBody, frames = frames, watch = watch, cutscene = cutscene,
        enemyStream = enemyStream, enemyWatch = enemyWatch,
    })
    local invite = InviteCommands.new({ session = session, invites = invites, join = join, netCheck = netCheck,
        net = netSettings, peers = peers, connection = connection, clipboard = clipboard, native = net })
    -- the game's item tables (coop_dump shows them)
    local tables = GameItemTables.new({ StaticFindObject = env.StaticFindObject, LoadAsset = env.LoadAsset }, objects)
    local dump = DiagnosticDump.new({ native = net, avatar = avatar, reader = reader, locator = locator, ticks = ticks,
        objects = objects, controller = getController, console = consoleVariables, animation = animation,
        frames = frames, equipped = equipped, tables = tables, outfit = outfit, catalog = catalog,
        sourceLocator = sourceLocator, capture = capture, watch = watch, cutscene = cutscene,
        clock = function() return net:now() end, finished = finished, chain = chain, sounds = sounds,
        enemies = enemies, enemyFinder = enemyFinder, enemyWatch = enemyWatch, enemyCapture = enemyCapture,
        enemyStream = enemyStream, perf = perf })
    local teleport = Teleporter.new({ avatar = avatar, remotes = remotes, roster = roster,
        myId = function() return connection:id() end, myName = function() return session:name() end,
        controller = getController, say = function(...) console:say(...) end, clock = function() return net:now() end,
        log = log, travelCheck = TravelCheck.new({
            probe = function() return net:travelProbe() end,
            readSave = function()
                local path, why = equipped:savePath(net:now())
                if not path then return nil, why end
                local ok, file = pcall(env.io.open, path, "rb")
                if not ok or not file then return nil, "cannot open your save file" end
                local data = nil
                pcall(function() data = file:read("a") end)
                pcall(function() file:close() end)
                return data
            end,
            -- an existing name's index only: FNAME_Find never adds a name to the game's table
            nameIndex = function(text)
                if not (env.FName and env.EFindName and env.EFindName.FNAME_Find ~= nil) then return nil end
                local ok, index = pcall(function()
                    return env.FName(text, env.EFindName.FNAME_Find):GetComparisonIndex()
                end)
                return ok and math.type(index) == "integer" and index ~= 0 and index or nil
            end,
            levelName = function() return avatar:levelName() end,
        }) })
    -- coop_soundprobe (1.2.22): how the game plays Eve's own sounds, written to a file; reads only
    local soundProbe = SoundProbe.new({ avatar = avatar, FindAllOf = env.FindAllOf, StaticFindObject = env.StaticFindObject,
        open = env.io.open, path = modDir .. "soundprobe.txt", clock = function() return net:now() end,
        say = function(...) console:say(...) end, log = log })
    -- coop_enemyprobe (1.2.27, v2 in 1.3.0; reads only): the world's characters timed, enemy materials, drawn-pose check
    local enemyProbe = EnemyProbe.new({ avatar = avatar, FindAllOf = env.FindAllOf, StaticFindObject = env.StaticFindObject,
        open = env.io.open, path = modDir .. "enemyprobe.txt", clock = function() return net:now() end,
        say = function(...) console:say(...) end, log = log, now = function() return net:now() end, statics = getStatics,
        objects = objects, finished = finished })
    local keyBinds = KeyBinds.new({ register = env.RegisterKeyBind, keys = env.Key, log = log })
    keyBinds:registerAll() -- now, at load, on UE4SS's thread: never later (KeyBinds)
    if enemies:key() then
        local bound, why = keyBinds:bind(enemies:key())
        if not bound then log:warn("the saved enemy streaming key could not be bound: %s", tostring(why)) end
    end
    ConsoleCommands.new({ session = session, autoConnect = autoConnect, autoAccept = autoAccept, invite = invite,
        dump = dump, log = log, config = config, dumpPath = modDir .. "coop_dump.txt", outfit = outfit,
        broadcast = broadcast, cutscene = cutscene, avatar = avatar, controller = getController, teleport = teleport,
        soundProbe = soundProbe, copy = function(text) return clipboard:copy(text) end,
        enemies = enemies, keyBinds = keyBinds, enemyProbe = enemyProbe, interest = syncInterest, perf = perf })
        :register(env.RegisterConsoleCommandGlobalHandler)

    -- Watched from the first beat on (an older DLL has no recorder: nothing happens).
    if net:freezeWatch(modDir .. "freeze.txt", modVersion) then
        log:info("freeze recorder on: if the game stops responding, Mods/SBCoop/freeze.txt says where it is stuck")
    end

    -- The tick: everything but the per-frame pose work (CoopSession:tick), then the engine's own animation threading
    -- back when nobody asked for a while (whatever the tick did: it may have failed before the pose step).
    local lastError = nil
    local lastTick = -math.huge
    -- `frameNow`: the frame's clock when the game's function runs it (the next one is due TickMs after that frame)
    local watchdog -- the background tick's watchdog (below); runTick says whether it is wanted
    local function runTick(frameNow)
        beat("tick")
        ticks.running = true
        local ok, err = pcall(session.tick, session)
        if ok then
            -- (1.3.0) your enemies, for a friend near you who wants them (nothing runs while nobody does).
            -- (1.3.0 review) Its own pcall: a fault in this optional feature never stops teleports and the probes.
            beat("enemy watch")
            local okEnemies, errEnemies = pcall(perf.section, perf, PerfLog.ENEMIES, enemyWatch.tick, enemyWatch,
                net:now(), cutscene:active() == true)
            if not okEnemies then log:warnOnce("enemy-watch-tick", "enemy watch failed: %s", tostring(errEnemies)) end
        end
        if ok then
            beat("teleport")
            ok, err = pcall(teleport.tick, teleport, net:now()) -- a tp waiting for you to reach its level
        end
        if ok and soundProbe:active() then
            beat("sound probe")
            ok, err = pcall(soundProbe.tick, soundProbe, net:now())
        end
        if ok and enemyProbe:active() then
            beat("enemy probe")
            ok, err = pcall(enemyProbe.tick, enemyProbe, net:now())
        end
        if keyBinds:take() then -- the toggle key, pressed since the last tick (noted on UE4SS's thread)
            pcall(function()
                enemies:setEnabled(not enemies:enabled())
                syncInterest()
                console:say("enemy streaming %s", enemies:enabled() and "on" or "off")
            end)
        end
        pcall(perf.tick, perf, net:now()) -- the perf log's own stop, and the Lua heap once a second (one branch: off)
        ticks.running = false
        -- whether the watchdog's background tick is wanted when the game's functions stop: connected or hosting
        local hostOk, hosting = pcall(function() return (net:hostInfo()) end)
        if watchdog then watchdog.wanted = connection:target() ~= nil or (hostOk and hosting == true) end
        if not ok and tostring(err) ~= lastError then
            lastError = tostring(err)
            log:warn("tick failed: %s", lastError)
        end
        local clock, now = pcall(net.now, net)
        if clock and type(now) == "number" then
            lastTick = frameNow or now
            pcall(animation.releaseIfIdle, animation, now)
        end
        beat("tick end")
    end
    -- In play: once per engine frame, from a function the game itself runs on its game thread (FrameHook), the tick
    -- when it is due, then your pose when due and the copies of others (they move once per frame).
    -- (1.3.0) each part timed by the perf log as its section (one branch each while it is off)
    local function enemyFrame(frameNow)
        enemyWatch:frame(frameNow)  -- your enemies' poses, when due
        session:frame(frameNow)     -- friends' enemy copies move like the players
    end
    local function onFrame(now)
        perf:frame()
        if now - lastTick >= config.TickMs then perf:section(PerfLog.TICK, runTick, now) end
        perf:section(PerfLog.SEND, broadcast.frame, broadcast, now)
        perf:section(PerfLog.COPIES, remotes.frame, remotes, now)
        perf:section(PerfLog.ENEMIES, enemyFrame, now)
    end
    frames:start(onFrame)

    -- The background tick, only while none of the game's functions runs (the main menu, a loading screen, a game where
    -- none was found): queued from UE4SS's async thread with ExecuteInGameThread, at most one at a time, the way it ran
    -- up to 1.2.16 (UE4SS 3.0.1 can crash on it: see FrameHook). UE4SS runs a queued callback inside the next
    -- ProcessEvent call, on whichever thread makes it, and in this game animation workers make some (the 1.2.3 freeze
    -- record caught the tick on one): a tick that lands off the game thread does nothing, not even a beat (the recorder
    -- watches the thread that beats), and none runs inside the frame callback's own engine calls.
    local queued = false
    -- `queued` clears only once this one is over, so the watchdog never queues the next (an ExecuteInGameThread: a Lua
    -- thread made on the async thread) while this tick's calls into UE4SS run (review wf_86d68578-ec5)
    local function queuedTick()
        if not net:onGameThread() then
            ticks.offThread = ticks.offThread + 1
            queued = false
            return
        end
        if frames:busy() then
            queued = false
            return
        end
        runTick()
        queued = false
    end
    -- Two loops on UE4SS's async thread (LoopAsync); their fields are set here only and never added to from either
    -- thread, so neither thread ever sees one of these tables resized.
    -- The watchdog, from load on, every WATCHDOG_EVERY_MS: while the game's functions run it only compares two numbers
    -- (no call into UE4SS or the engine, nothing made). [residual risk] UE4SS still enters the mod's Lua state on its
    -- async thread for it (a registry read and a pcall, unlocked against the game thread): 4 times a second instead of
    -- 1.2.16's ~360 thread-making calls, kept so that a pause or cutscene that stops the game's functions cannot stop
    -- the mod;
    -- after QUIET_MS without one (a menu, a loading screen, a cutscene that stops them) it queues the background tick,
    -- at most one at a time, a few a second, until one runs again.
    -- The fast loop, every TickMs, only while the game has none of the per-frame functions (nothing could be hooked, or
    -- a level start found none): the background tick at the old rate, as up to 1.2.14; it ends once one runs.
    -- 1.2.25 (launch crash F-20261201-0018): the background tick is queued only while it matters (connected or hosting:
    -- the link's keepalive and the host's events), at most once a second. At launch and in a solo load it never runs,
    -- so the mod's ExecuteInGameThread never meets the hook registrations every mod makes at a level start.
    local WATCHDOG_EVERY_MS, QUIET_MS, QUEUE_EVERY_MS = 250, 1000, 1000
    watchdog = { seen = 0, quiet = 0, running = false, fast = false, fastSeen = 0, wanted = false, since = 0 }
    local counter = frames.counter
    local function queueTick()
        if not queued and not counter.restarting then -- nor during a level start's discovery (FrameHook)
            queued = true
            env.ExecuteInGameThread(queuedTick)
        end
    end
    local function startFast()
        if watchdog.fast then return end
        watchdog.fast, watchdog.fastSeen = true, counter.n
        env.LoopAsync(config.TickMs, function()
            if counter.n ~= watchdog.fastSeen then
                watchdog.fast = false -- one of the game's functions ran: they drive the mod now
                return true
            end
            queueTick()
            return false
        end)
    end
    -- at each level start (ClientRestart, on the game thread): none of the per-frame functions found on the player
    startWatchdog = function()
        if #frames:paths() == 0 then startFast() end
    end
    dump:setWatchdog(watchdog)
    if frames:registered() then
        watchdog.running = true
        env.LoopAsync(WATCHDOG_EVERY_MS, function()
            if counter.n ~= watchdog.seen then
                watchdog.seen, watchdog.quiet = counter.n, 0
                return false
            end
            if watchdog.quiet < QUIET_MS then
                watchdog.quiet = watchdog.quiet + WATCHDOG_EVERY_MS
                return false
            end
            if not watchdog.wanted then return false end -- nothing needs a tick: no call into UE4SS at all
            watchdog.since = watchdog.since + WATCHDOG_EVERY_MS
            if watchdog.since < QUEUE_EVERY_MS then return false end
            watchdog.since = 0
            queueTick()
            return false
        end)
    else
        startFast() -- nothing can be hooked: the background tick from the start
    end

    return { session = session, ticks = ticks, animation = animation, frames = frames, connection = connection, broadcast = broadcast, remotes = remotes, capture = capture,
        locator = locator, settings = settings, factory = factory, avatar = avatar, reader = reader, dump = dump,
        peers = peers, autoConnect = autoConnect, autoAccept = autoAccept, friends = friends, invites = invites, join = join,
        netCheck = netCheck, netSettings = netSettings, console = console, clipboard = clipboard, codes = codes,
        players = players, outfit = outfit, catalog = catalog, watch = watch, equipped = equipped,
        cutscene = cutscene, finished = finished, chain = chain, watchdog = watchdog, engineFrame = engineFrame,
        teleport = teleport, roster = roster, soundProbe = soundProbe, sounds = sounds, enemies = enemies,
        keyBinds = keyBinds, enemyProbe = enemyProbe, enemyFinder = enemyFinder, enemyCapture = enemyCapture,
        enemyWatch = enemyWatch, enemyStream = enemyStream, perf = perf }
end

return Bootstrap
