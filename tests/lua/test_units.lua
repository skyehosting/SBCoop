-- Unit tests of single classes against small fakes (review lua-mod pass 1 fixes).
local Appearance = require("Appearance")
local Fake = require("fake_ue")
local FakeNet = require("fake_net")
local Log = require("Log")
local NetLink = require("NetLink")
local PeerBook = require("PeerBook")
local PoseArrayLocator = require("PoseArrayLocator")
local PoseLink = require("PoseLink")
local PoseMessage = require("PoseMessage")
local RemotePlayers = require("RemotePlayers")
local UObjects = require("UObjects")

local function quietLog()
    local lines = {}
    return Log.new("[t] ", function(t) lines[#lines + 1] = t end, false), lines
end

-- ---- PeerBook (1.2.0) ---------------------------------------------------------------------------
local function fakeSettings(values)
    local s = { values = values or {}, saves = 0 }
    function s:get(key) return self.values[key] end
    function s:set(key, value) self.values[key] = value end
    function s:save() self.saves = self.saves + 1; return true end
    return s
end

test("the peer book keeps the last host as a d1 record", function()
    local settings = fakeSettings()
    local log, lines = quietLog()
    local book = PeerBook.new(settings, log, function() return 1764380000 end)
    eq(book:lastHost(), nil, "none yet")
    truthy(book:setLastHost("203.0.113.7", 30000))
    eq(settings.values.last_host, "d1|203.0.113.7|30000|1764380000", "the injected clock dates it")
    local last = book:lastHost()
    eq(last.kind, "direct"); eq(last.host, "203.0.113.7"); eq(last.port, 30000); eq(last.seen, 1764380000)
    truthy(book:setLastHost("fe80::1", 25560, 42))
    eq(settings.values.last_host, "d1|fe80::1|25560|42", "an explicit time wins; IPv6 fits")
    eq(book:lastHost().host, "fe80::1")
    truthy(book:clearLastHost())
    eq(settings.values.last_host, nil)
    eq(book:lastHost(), nil)
    eq(settings.saves, 3, "every change is saved")
    eq(#lines, 0, "no warnings")
end)

test("the peer book refuses to write what it could not read back", function()
    local settings = fakeSettings()
    local book = PeerBook.new(settings, quietLog(), os.time)
    for _, bad in ipairs({ { "bad|host", 25560 }, { "bad host", 25560 }, { "", 25560 }, { "h", 0 }, { "h", 70000 },
        { "h", 1.5 }, { string.rep("a", 300), 25560 } }) do
        falsy(book:setLastHost(bad[1], bad[2], 1), tostring(bad[1]) .. ":" .. tostring(bad[2]))
    end
    eq(settings.values.last_host, nil)
    eq(settings.saves, 0)
end)

test("a junk last_host is ignored with one warning; other record kinds have room", function()
    for _, junk in ipairs({ "d1|", "d1|host", "d1|bad host!|25560|1", "d1|h|0|1", "d1|h|70000|1", "d1|h|25560|-5",
        "d1|h|25560|x", "d1|h|25560|1|extra", "d1|h|025560|1", "d1|h|25560|123456789012", "nonsense", "|||",
        "d1|" .. string.rep("a", 300) .. "|25560|1", "p1|a later kind (invite joining)" }) do
        local log, lines = quietLog()
        local book = PeerBook.new(fakeSettings({ last_host = junk }), log, os.time)
        eq(book:lastHost(), nil, junk)
        eq(book:lastHost(), nil, junk)
        eq(#lines, 1, "one warning for " .. junk)
        falsy(lines[1]:find(junk, 1, true) and #junk > 8, "the value itself is not echoed: " .. lines[1])
    end
    local book = PeerBook.new(fakeSettings({ last_host = "junk" }), quietLog(), os.time)
    truthy(book:setLastHost("10.0.0.5", 25560, 7), "a good record replaces junk")
    eq(book:lastHost().host, "10.0.0.5")
end)

-- ---- NetLink and an older DLL (1.2.0) ---------------------------------------------------------
test("hostInfo reads a missing 'closing' as false; hostClose passes the reason through", function()
    local api = { SBNet_HostInfo = function() return true, 25560, 2 end }
    local net = NetLink.new(api)
    local running, port, clients, closing = net:hostInfo()
    eq(running, true); eq(port, 25560); eq(clients, 2); eq(closing, false, "nil from a 1.1.0 DLL")
    api.SBNet_HostInfo = function() return true, 25560, 2, true end
    eq(select(4, net:hostInfo()), true)
    local given
    api.SBNet_HostClose = function(reason) given = reason; return false, "already closing" end
    local ok, err = net:hostClose("host closed the session")
    eq(ok, false); eq(err, "already closing"); eq(given, "host closed the session")
    api.SBNet_HostClose = function() return true, "" end
    local closed, closeErr, note = net:hostClose("host closed the session")
    eq(closed, true); eq(closeErr, ""); eq(note, nil, "the DLL's own close tells the players: no note")
end)

test("hostClose on a DLL without it stops the host at once and says nobody was told", function()
    local stops, running = 0, true
    local net = NetLink.new({
        SBNet_HostInfo = function() return running, 25560, 1 end,
        SBNet_HostStop = function() stops = stops + 1; running = false end,
    })
    local ok, err, note = net:hostClose("bye")
    eq(ok, true); eq(err, "")
    eq(note, "this SBCoopNet.dll is older than the mod: players were dropped without notice")
    eq(stops, 1)
    ok, err, note = net:hostClose("bye")
    eq(ok, false); eq(err, "not hosting"); eq(note, nil)
    eq(stops, 1)
end)

local function poseable(bones)
    local owner = Fake.actor(Fake.world("F02"))
    local c = Fake.component("PoseableMeshComponent", owner)
    c:SetSkeletalMesh(Fake.skeletalMesh("/Game/T/SK_" .. #bones .. "_" .. math.random(1e6) .. ".X", bones, {}), true)
    return c
end

-- ---- PoseArrayLocator (p1.2) ---------------------------------------------------------------
test("locator gives up after 5 attempts when no array reacts", function()
    local api = FakeNet.api({})
    local calls = 0
    local real = api.SBPose_FindArrays
    api.SBPose_FindArrays = function(a, n)
        calls = calls + 1
        real(a, n)
        return tostring(Fake.STALE_OFFSET) -- only the stale cache: the probe never sees a change
    end
    local log, lines = quietLog()
    local locator = PoseArrayLocator.new(PoseLink.new(api), log)
    local p = poseable({ "root", "spine" })
    for _ = 1, 7 do eq(locator:locate(p), nil) end
    eq(calls, 5, "probing stops after the cap")
    local warned = 0
    for _, l in ipairs(lines) do if l:find("could not find the pose array", 1, true) then warned = warned + 1 end end
    eq(warned, 1)
end)

test("locator picks the array that changes at once, not the stale cache", function()
    local log = quietLog()
    local locator = PoseArrayLocator.new(PoseLink.new(FakeNet.api({})), log)
    eq(locator:locate(poseable({ "root", "spine" })), Fake.LIVE_OFFSET)
end)

test("locator restores bone 0 even when the probe throws", function()
    local api = FakeNet.api({})
    local log = quietLog()
    local locator = PoseArrayLocator.new(PoseLink.new(api), log)
    local p = poseable({ "root", "spine" })
    local real = p.SetBoneLocationByName
    local n = 0
    p.SetBoneLocationByName = function(self, name, loc, space)
        n = n + 1
        real(self, name, loc, space)
        if n == 1 then error("engine hiccup") end
    end
    locator:locate(p)
    near(Fake.pose[p._address].live[1].X, 0, 1e-9, "bone 0 back where it was")
end)

-- ---- PoseMessage bounds (p1.5, p1.6) --------------------------------------------------------
local GOOD = "1;5;10,20,30;0,0,0,1;1,1,1"

test("pose messages keep only track ids 0..7", function()
    local m = assert(PoseMessage.decode(GOOD .. ";0=K2:A;7=K2:B;8=K2:C;99999999999=K2:D"))
    truthy(m.tracks[0] and m.tracks[7], "0 and 7 kept")
    falsy(m.tracks[8], "8 dropped"); falsy(m.tracks[99999999999], "huge id dropped")
end)

test("pose messages with non-finite or absurd numbers are rejected", function()
    for _, bad in ipairs({
        "1;5;1e999,0,0;0,0,0,1;1,1,1", "1;5;0,0,0;0,0,0,1;1e30,1,1", "1;5;0,0,0;0,0,0,0;1,1,1",
        "1;5;0,0,0;2,0,0,1;1,1,1", "1;5;5e8,0,0;0,0,0,1;1,1,1", "1;5;0,0,0;0,0,0,1;0,1,1",
        "1;5;nan,0,0;0,0,0,1;1,1,1", "1;5;0x10,0,0;0,0,0,1;1,1,1",
    }) do
        eq(PoseMessage.decode(bad), nil, bad)
    end
    falsy(PoseMessage.decode(GOOD .. ";0=" .. string.rep("A", 200 * 1024)), "oversized blob")
    truthy(PoseMessage.decode(GOOD))
end)

-- ---- Appearance bounds (p1.6, callers nit) --------------------------------------------------
local function doc()
    return table.concat({
        "v1", "B;0;/Game/A/Body.Body;2;root,head",
        "C;1;SK;-1;;/Game/A/Body.Body;1;0,0,0;0,0,0;1,1,1;0;;1",
        "M;1;0;/Game/A/MI.MI;1", "S;1;0;Gloss;0.5", "V;1;0;Tint;1,0.5,0,1",
    }, "\n")
end

test("appearance numbers must be finite and in range", function()
    truthy(Appearance.decode(doc()))
    for _, swap in ipairs({
        { "0,0,0;0,0,0;1,1,1", "1e999,0,0;0,0,0;1,1,1" }, { "0,0,0;0,0,0;1,1,1", "0,0,0;0,0,0;1e5,1,1" },
        { "0,0,0;0,0,0;1,1,1", "0,0,0;0,nan,0;1,1,1" }, { "Gloss;0.5", "Gloss;1e999" }, { "Gloss;0.5", "Gloss;0x10" },
        { "Tint;1,0.5,0,1", "Tint;1,inf,0,1" },
    }) do
        local text = doc():gsub(swap[1]:gsub("%p", "%%%0"), swap[2], 1)
        eq(Appearance.decode(text), nil, swap[2])
    end
end)

test("appearance without a body track is rejected", function()
    local text = doc():gsub("B;0;", "B;1;"):gsub(";0;;1$", ";1;;1")
    eq(Appearance.decode(text), nil)
end)

-- ---- UObjects asset policy (p1.3) and names (p1.4) ------------------------------------------
local function objects()
    local finds = {}
    local env = {
        FName = Fake.FName, EFindName = Fake.EFindName,
        StaticFindObject = function(p) finds[#finds + 1] = p; return Fake.StaticFindObject(p) end,
        LoadAsset = Fake.LoadAsset,
    }
    return UObjects.new(env), finds
end

test("asset paths outside /Game and /Engine, or malformed, are never looked up", function()
    local o, finds = objects()
    for _, bad in ipairs({ "/Script/Engine.Default__GameplayStatics", "../../Windows/x", "/Game/../x.x", "/Game/A B.C",
        "C:/x", "/Game/" .. string.rep("a", 300), "" }) do
        eq(o:asset(bad, "Texture"), nil, bad)
    end
    eq(#finds, 0)
end)

test("an asset of the wrong class is refused", function()
    Fake.texture("/Game/T/T_Thing.T_Thing")
    local o = objects()
    eq(o:asset("/Game/T/T_Thing.T_Thing", "SkeletalMesh"), nil, "a texture is not a mesh")
    truthy(o:asset("/Game/T/T_Thing.T_Thing", "Texture"))
end)

test("loads per budget are capped", function()
    local o = objects()
    local budget = o:loadBudget(3)
    local before = #Fake.loads
    for i = 1, 20 do o:asset("/Game/Missing/M" .. i .. ".M" .. i, "StaticMesh", budget) end
    eq(#Fake.loads - before, 3, "only three loads were attempted")
end)

test("peer-supplied names are looked up, never added to the name pool", function()
    local o = objects()
    local adds = Fake.fnameAdds
    local n = o:peerName("bone_from_a_stranger")
    eq(Fake.fnameAdds, adds, "find mode does not add")
    eq(n._mode, Fake.EFindName.FNAME_Find)
    for i = 1, 6000 do o:name("local_" .. i) end
    truthy(o:cachedNames() <= 4096, "own-name cache is bounded")
end)

-- ---- Log and RemotePlayers (p1.7, p1.8) -----------------------------------------------------
test("once-only warnings keep a bounded set of keys", function()
    local log, lines = quietLog()
    for i = 1, 1000 do log:warnOnce("k" .. i, "w %d", i) end
    truthy(log:onceKeys() <= 256, "bounded")
    truthy(#lines <= 257, "and so is the output")
end)

test("peer names are cleaned, appearances need a join, and peers are capped", function()
    local log, lines = quietLog()
    local made = 0
    local remotes = RemotePlayers.new(PoseLink.new(FakeNet.api({})), log, function() made = made + 1 end)
    remotes:onJoin(5, "Bob\nSBCoop: forged line")
    truthy(remotes:describe()[1]:find("BobSBCoop: forged line", 1, true), remotes:describe()[1])
    for _, l in ipairs(lines) do falsy(l:find("\nSBCoop: forged", 1, true), "no injected newline") end
    remotes:onAppearance(77, doc())
    eq(remotes:count(), 1, "no peer without a join")
    for i = 100, 300 do remotes:onJoin(i, "P" .. i) end
    truthy(remotes:count() <= 64, "peer count capped")
end)

-- ---- UObjects held objects (1.2.10: the main-menu crash; by print since 1.2.12) -----------------------
-- What the game gives the mod: StaticFindObject finds assets, classes and default objects only, never a spawned
-- actor by path; SBPose_ObjectPrint reads an object's print (fake_net: Fake.printOf).
local function heldObjects(print)
    return UObjects.new({ FName = Fake.FName, EFindName = Fake.EFindName, StaticFindObject = Fake.StaticFindObject,
        objectPrint = print or Fake.printOf })
end

test("a held object is touched again only while its print is the same, never once it is freed", function()
    local world = Fake.world("HeldA")
    local actor = Fake.actor(world, nil, "Thing_1")
    local o = heldObjects()
    local held = o:hold(actor)
    truthy(held, "held")
    eq(o:live(held), actor, "alive: the object itself")
    actor:K2_DestroyActor()
    eq(o:live(held), nil, "destroyed, not yet freed: not valid")
    Fake.freeWorld(world)
    eq(o:live(held), nil, "freed: no print")
    eq(#Fake.freedTouches, 0, "the freed object was never touched: " .. table.concat(Fake.freedTouches, ", "))
end)

test("another object made where a freed one was is not the held one", function()
    local world = Fake.world("HeldB")
    local first = Fake.actor(world, nil, "Same_1")
    local o = heldObjects()
    local held = o:hold(first)
    Fake.free(first)
    local second = Fake.actor(world, "/Script/SB.SBCharacter", "Other_1")
    rawset(second, "_address", rawget(first, "_address")) -- the allocator gave its memory to another object
    Fake.byAddress[second._address] = second
    truthy(second:IsValid())
    eq(o:live(held), nil)
    eq(#Fake.freedTouches, 0, table.concat(Fake.freedTouches, ", "))
end)

test("nothing to hold: nil, an invalid object, a plain value, an object with no print", function()
    local o = heldObjects()
    eq(o:hold(nil), nil)
    eq(o:hold(Fake.invalid), nil)
    eq(o:hold(5), nil)
    eq(o:live(nil), nil)
    eq(o:live({}), nil)
    local actor = Fake.actor(Fake.world("HeldC"), nil, "Thing_1")
    eq(heldObjects(function() return nil end):hold(actor), nil, "no print readable for it")
    eq(UObjects.new({ FName = Fake.FName, StaticFindObject = Fake.StaticFindObject }):hold(actor), nil, "no print function")
end)

-- ---- EquippedItems and GameItemTables (1.2.10: the game's own equipment, for coop_dump) ------------
local EquippedItems = require("EquippedItems")
local GameItemTables = require("GameItemTables")

local function controllerWith(save, load)
    return { IsValid = function() return true end,
        CurrentSaveContext = { SaveGameData = save or Fake.invalid },
        CurrentLoadContext = { SaveGameData = load or Fake.invalid } }
end

test("the equipped appearance is read from the player's save data, stat slots and empty ones left out", function()
    local save = Fake.saveGame("/Engine/Transient.SBSaveGame_1", { [1] = { alias = "Gear_Common_1" },
        [5] = { alias = "BS_08" }, [6] = { alias = "PT_Survive" }, [8] = { alias = "Hair_000", equiped = false },
        [10] = { alias = "Earring_001", matVar = 2 }, [11] = { alias = "None" } })
    local items = EquippedItems.new({ GetPlayerController = function() return controllerWith(save) end })
    local slots, source = items:read()
    eq(source, "CurrentSaveContext")
    eq(EquippedItems.describe(slots), "5 suit=BS_08, 8 hair=Hair_000, 10 accessory 1=Earring_001 (colour 2)")
end)

test("without the player's equipment the reader says why, and other save objects are tried", function()
    local empty = Fake.saveGame("/Engine/Transient.SBSaveGame_2", {})
    empty.DataMap_SBActor = Fake.tmap({ { Fake.FName("Enemy_01"), { Equipment = Fake.tmap({}) } } })
    local other = Fake.saveGame("/Engine/Transient.SBSaveGame_3", { [5] = { alias = "BS_102" } })
    local default = Fake.saveGame("/Script/SB.Default__SBSaveGame", { [5] = { alias = "BS_Default" } })
    local items = EquippedItems.new({ GetPlayerController = function() return controllerWith(empty) end,
        FindAllOf = function(name) eq(name, "SBSaveGame"); return { default, other } end })
    local slots, source = items:read()
    eq(EquippedItems.describe(slots), "5 suit=BS_102")
    truthy(source:find("SBSaveGame_3", 1, true), source)
    local none = EquippedItems.new({ GetPlayerController = function() return controllerWith(empty) end })
    local missing, why = none:read()
    eq(missing, nil)
    eq(why, "CurrentSaveContext: no PlayerActor equipment")
    eq(select(2, EquippedItems.new({}):read()), "no save object found")
end)

test("the item tables are read by row name, one engine call per column", function()
    Fake.dataTable("/Game/Local/Data/ItemTable.ItemTable", {
        { "BS_08", { Category = "NanoSuit", EquipmentAlias = "Body_BS_08" } },
        { "Hair_000", { Category = "Hair", EquipmentAlias = "Hair_Default_Part1", EquipmentAlias2 = "Hair_Default_Part2" } },
    })
    local tables = GameItemTables.new({ StaticFindObject = Fake.StaticFindObject }, heldObjects())
    local rows, count = tables:rows(GameItemTables.ITEMS, { "Category", "EquipmentAlias2" })
    eq(count, 2)
    eq(rows.Hair_000.EquipmentAlias2, "Hair_Default_Part2")
    eq(rows.BS_08.Category, "NanoSuit")
    eq(rows.BS_08.EquipmentAlias, nil, "only the asked columns")
    eq(GameItemTables.describe(rows.Hair_000, { "Category", "EquipmentAlias2" }), "Category=Hair EquipmentAlias2=Hair_Default_Part2")
    local _, why = tables:rows("/Game/Local/Data/Missing.Missing", { "Type" })
    eq(why, "table not loaded")
end)

-- ---- PlayerLookup (1.2.11: the level-load crash) --------------------------------------------------
local PlayerLookup = require("PlayerLookup")

-- state.controllers is what FindAllOf("PlayerController") gives (state.scans counts those calls; FindAllOf
-- ("Controller"), the fallback, finds nothing here); state.now the clock.
local function lookupIn(state, print, log)
    state.scans = 0
    local env = { FindAllOf = function(name)
        if name == "Controller" then return nil end
        eq(name, "PlayerController")
        state.scans = state.scans + 1
        return state.controllers
    end }
    return PlayerLookup.new(env, heldObjects(print), function() return state.now end, log)
end

test("the player controller is found once, then checked by its print, and found again only after a level load freed it", function()
    local state = { now = 0, world = Fake.world("LookA") }
    local pawn = Fake.actor(state.world, "/Script/SB.SBCharacter", "Eve_1")
    state.controllers = { Fake.playerController(state.world, { Pawn = pawn }) }
    local players = lookupIn(state)
    for _ = 1, 50 do eq(players:pawn(), pawn) end
    eq(state.scans, 1, "one FindAllOf for fifty lookups")
    Fake.freeWorld(state.world) -- a level load: the controller and the pawn go with the old world
    state.world = Fake.world("LookB")
    local pawn2 = Fake.actor(state.world, "/Script/SB.SBCharacter", "Eve_1")
    state.controllers = { Fake.playerController(state.world, { Pawn = pawn2 }) }
    eq(players:pawn(), pawn2, "the new level's pawn")
    eq(state.scans, 2)
    eq(#Fake.freedTouches, 0, "the freed controller was never touched: " .. table.concat(Fake.freedTouches, ", "))
end)

test("without a player controller the lookup waits RESCAN_MS, then twice as long each time, up to MAX_RESCAN_MS", function()
    local state = { now = 0, world = Fake.world("LookC") }
    local players = lookupIn(state)
    for _ = 1, 10 do eq(players:controller(), nil) end
    eq(state.scans, 1, "one scan for ten calls")
    local R = PlayerLookup.RESCAN_MS
    state.now = R - 1
    eq(players:controller(), nil)
    eq(state.scans, 1)
    state.now = R
    eq(players:controller(), nil)
    eq(state.scans, 2, "the second scan after RESCAN_MS")
    state.now = R + 2 * R - 1
    eq(players:controller(), nil)
    eq(state.scans, 2, "then twice as long")
    state.now = R + 2 * R
    local controller = Fake.playerController(state.world, {})
    state.controllers = { Fake.invalid, controller }
    eq(players:controller(), controller, "found at the next scan, the invalid one skipped")
    eq(state.scans, 3)
    eq(players:pawn(), nil, "no pawn yet")
    -- scans that keep finding nothing never come more often than every MAX_RESCAN_MS once that long
    local none = lookupIn({ now = 0 })
    local s = { now = 0 }
    none = lookupIn(s)
    for _ = 1, 200 do
        s.now = s.now + 1000
        none:controller()
    end
    truthy(s.scans <= 200 * 1000 // PlayerLookup.MAX_RESCAN_MS + 6, "at most one scan per MAX_RESCAN_MS: " .. s.scans)
end)

test("a controller that cannot be held is not used, and not looked for again at every call", function()
    local state = { now = 0, world = Fake.world("LookE") }
    state.controllers = { Fake.playerController(state.world, {}) }
    local log, lines = quietLog()
    local players = lookupIn(state, function() return nil end, log)
    for _ = 1, 10 do eq(players:controller(), nil) end
    eq(state.scans, 1, "one scan, not one per call")
    truthy(table.concat(lines, "\n"):find("cannot keep track of your player controller", 1, true), table.concat(lines, "\n"))
end)

test("a controller that is not the local player's is never taken", function()
    local state = { now = 0, world = Fake.world("LookD") }
    local remote = Fake.playerController(state.world, {})
    remote.IsLocalPlayerController = function() return false end
    state.controllers = { remote }
    eq(lookupIn(state):controller(), nil)
end)

-- ---- SourcePoseLocator (1.2.14: poses read straight from the parts) -----------------------------------------
local SourcePoseLocator = require("SourcePoseLocator")

local function animatedPart(bones, pose)
    local owner = Fake.actor(Fake.world("Src" .. #bones), nil, "Owner_1")
    local c = Fake.component("SkeletalMeshComponent", owner)
    c.bones = bones
    c.animPose = pose
    return c
end

test("the parts' local pose array is the one matching the engine's parent-space bones, not a component-space cache", function()
    local log, lines = quietLog()
    local pose = { { X = 1, Y = 0, Z = 0 }, { X = 0, Y = 0, Z = 90 }, { X = 0, Y = 2, Z = 20 }, { X = 0, Y = 0, Z = 30 },
        { X = 5, Y = 0, Z = 10 }, { X = 0, Y = 0, Z = 5 } }
    local part = animatedPart({ "root", "pelvis", "spine", "head", "hand_r", "pony_root" }, pose)
    local locator = SourcePoseLocator.new(PoseLink.new(FakeNet.api({})), log)
    eq(locator:locate(part), Fake.SK_LIVE_OFFSET, "the local pose, before the engine's cached copy of it")
    eq(locator:offset(), Fake.SK_LIVE_OFFSET)
    truthy(table.concat(lines, "\n"):find("read from your own parts", 1, true), table.concat(lines, "\n"))
    eq(locator:locate(animatedPart({ "a", "b", "c", "d", "e", "f" }, {})), Fake.SK_LIVE_OFFSET, "found once, for the class")
end)

test("no part array: the locator tries five times, says so once, and is never fooled by a cache alone", function()
    local log, lines = quietLog()
    local api = FakeNet.api({})
    local locator = SourcePoseLocator.new(PoseLink.new(api), log)
    local flat = animatedPart({ "root", "a", "b", "c" }, { { X = 0, Y = 0, Z = 0 }, { X = 0, Y = 0, Z = 0 },
        { X = 0, Y = 0, Z = 0 }, { X = 0, Y = 0, Z = 0 } })
    local realFind = api.SBPose_FindArrays
    api.SBPose_FindArrays = function(address, n) return tostring(Fake.SK_CS_OFFSET) end -- only the cache is listed
    local pose = { { X = 1, Y = 0, Z = 0 }, { X = 0, Y = 0, Z = 9 }, { X = 0, Y = 3, Z = 0 }, { X = 2, Y = 0, Z = 0 } }
    local part = animatedPart({ "root", "a", "b", "c" }, pose)
    for _ = 1, 7 do eq(locator:locate(part), nil) end
    api.SBPose_FindArrays = realFind
    eq(locator:locate(part), nil, "gave up after five attempts")
    local _, warned = table.concat(lines, "\n"):gsub("could not find the bone array", "")
    eq(warned, 1)
    local again = SourcePoseLocator.new(PoseLink.new(FakeNet.api({})), log)
    eq(again:locate(flat), nil, "a pose where every bone sits on the origin tells nothing: not decided")
    eq(again:locate(part), Fake.SK_LIVE_OFFSET, "the next look read decides")
end)

-- ---- FinishedPoseLocator and ChainFlipCheck (1.2.16: the pose sent is the one the game draws) -------------------
local FinishedPoseLocator = require("FinishedPoseLocator")
local ChainFlipCheck = require("ChainFlipCheck")

local BONES6 = { "root", "pelvis", "spine", "head", "hand_r", "pony_root" }
local function pose6(pony)
    return { { X = 1, Y = 0, Z = 0 }, { X = 0, Y = 0, Z = 90 }, { X = 0, Y = 2, Z = 20 }, { X = 0, Y = 0, Z = 30 },
        { X = 5, Y = 0, Z = 10 }, pony or { X = 0, Y = -20, Z = -30, tag = "physics" } }
end

-- probes at every call (the capture polls every PROBE_EVERY captures in game)
local function eagerLocator(api, log)
    local locator = FinishedPoseLocator.new(PoseLink.new(api), log)
    locator._countdown, FinishedPoseLocator.PROBE_EVERY = 0, 0
    return locator
end

test("the drawn pose's buffers are confirmed only once they differ: the read one matches the engine, the other not", function()
    local every = FinishedPoseLocator.PROBE_EVERY
    local log, lines = quietLog()
    local part = animatedPart(BONES6, pose6())
    local locator = eagerLocator(FakeNet.api({}), log)
    -- standing still: both buffers hold the same pose, which tells nothing about which one the engine reads
    eq(locator:poll(part), nil, "not decided while both buffers agree")
    -- between the frame's animation and its physics step: the local array, and the buffer being written, hold the
    -- animation's chain; the read buffer still holds the last finished pose
    part.drawnPose = pose6()
    part.animPose = pose6({ X = 0, Y = 0, Z = 5, tag = "animation" })
    eq(locator:poll(part), nil, "seen naming buffer 1 once: not yet")
    part.readBuffer = 0 -- the next frame: the engine swapped its buffers
    eq(locator:poll(part), nil, "each buffer once: not yet")
    part.readBuffer = 1
    eq(locator:poll(part), nil)
    part.readBuffer = 0
    local found = locator:poll(part)
    eq(found and found.cs, Fake.SK_CS_OFFSET, "each buffer named twice: confirmed")
    eq(found and found.index, Fake.SK_READ_INDEX, "the read index after the editable one (this game's +0xCC)")
    truthy(table.concat(lines, "\n"):find("your pose is sent as the game draws it", 1, true))
    -- a fixed 0/1 field that names the read buffer in some frames is never taken for the read index, even tried first
    local readAfter = FinishedPoseLocator.READ_AFTER
    FinishedPoseLocator.READ_AFTER = { 0x24, 0x44 }
    local decoy = animatedPart(BONES6, pose6({ X = 0, Y = 0, Z = 5, tag = "animation" }))
    decoy.drawnPose = pose6()
    decoy.ints = { [Fake.SK_CS_OFFSET + 0x24] = 1, [Fake.SK_CS_OFFSET + 0x20] = 0 } -- always names buffer 1
    local other = eagerLocator(FakeNet.api({}), log)
    local result
    for n = 1, 8 do
        decoy.readBuffer = n % 2
        result = other:poll(decoy) or result
    end
    FinishedPoseLocator.READ_AFTER = readAfter
    eq(result and result.index, Fake.SK_READ_INDEX, "the field that follows the engine's swaps")
    FinishedPoseLocator.PROBE_EVERY = every
end)

test("without the DLL's finished pose nothing is probed; standing still or paused never uses up the probes", function()
    local every, most = FinishedPoseLocator.PROBE_EVERY, FinishedPoseLocator.MAX_PROBES
    local log, lines = quietLog()
    local api = FakeNet.api({})
    api.SBPose_CheckFinished = nil -- SBCoopNet 1.2.12 has none of the finished-pose calls
    local old = eagerLocator(api, log)
    for _ = 1, 3 do eq(old:poll(animatedPart(BONES6, pose6())), nil) end
    eq(old:probes(), 0, "nothing probed with an older DLL")
    FinishedPoseLocator.MAX_PROBES = 3
    -- standing still (or a paused game): both buffers alike, which tells nothing and is not counted
    local still = eagerLocator(FakeNet.api({}), log)
    local part = animatedPart(BONES6, pose6())
    for _ = 1, 50 do still:poll(part) end
    eq(still:probes(), 0, "probes that could not tell are not counted")
    eq(select(2, still:probes()), false, "still looking at the normal pace")
    -- then moving: confirmed, whatever time went by
    part.drawnPose = pose6()
    part.animPose = pose6({ X = 0, Y = 0, Z = 5, tag = "animation" })
    for n = 1, 4 do
        part.readBuffer = n % 2
        still:poll(part)
    end
    truthy(still:offsets(), "confirmed once it moves")
    -- a layout that is never there: after MAX_PROBES probes that could tell it slows down, it never stops
    local nowhere = eagerLocator(FakeNet.api({}), log)
    local odd = animatedPart(BONES6, pose6({ X = 0, Y = 0, Z = 5, tag = "animation" }))
    odd.drawnPose = pose6()
    odd.ints = { [Fake.SK_READ_INDEX] = 7 } -- no index field anywhere
    FinishedPoseLocator.SLOW_EVERY = 0
    for _ = 1, 5 do nowhere:poll(odd) end
    local probes, slow = nowhere:probes()
    eq(probes, 5)
    eq(slow, true, "only now and then from here on")
    truthy(table.concat(lines, "\n"):find("it is looked for again every few seconds", 1, true))
    FinishedPoseLocator.PROBE_EVERY, FinishedPoseLocator.MAX_PROBES, FinishedPoseLocator.SLOW_EVERY = every, most, 601
end)

local TURNED = { X = 0, Y = 0.258819, Z = 0, W = 0.965926 } -- 30 degrees about Y

test("rotations count too: a drawn pose whose rotations do not read back is refused, and buffers apart only in rotation tell", function()
    local log = quietLog()
    local api = FakeNet.api({})
    local function turnedPose(spine)
        local p = pose6()
        p[3] = { X = 0, Y = 2, Z = 20, Q = spine or TURNED }
        return p
    end
    local part = animatedPart(BONES6, turnedPose())
    part.drawnPose = turnedPose()
    part.animPose = turnedPose({ X = 0, Y = 0, Z = 0, W = 1 }) -- the same places: only the spine's rotation differs
    local locator = eagerLocator(api, log)
    for n = 1, 4 do
        part.readBuffer = n % 2
        locator:poll(part)
    end
    truthy(locator:offsets(), "the buffers told apart by a rotation alone")
    -- quaternion lanes in another order: the places agree, the rotations do not
    local real = api.SBPose_ReadFinishedBone
    api.SBPose_ReadFinishedBone = function(...)
        local x, y, z, qx, qy, qz, qw = real(...)
        if x == nil then return nil end
        return x, y, z, qw, qx, qy, qz
    end
    eq(locator:prepare(1, part, Fake.skeletalMesh("/Game/Art/R/R1.R1", BONES6, {}), 6), nil, "refused")
    api.SBPose_ReadFinishedBone = real
    local parents = locator:prepare(1, part, Fake.skeletalMesh("/Game/Art/R/R2.R2", BONES6, {}), 6)
    eq(parents and #parents, 6, "accepted with the rotations right")
    FinishedPoseLocator.PROBE_EVERY = 31
end)

test("far from the map's origin the comparisons allow for the engine's float rounding", function()
    local log = quietLog()
    local function far(part, x)
        part.world = { Translation = { X = x, Y = 0, Z = 0 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 },
            Scale3D = { X = 1, Y = 1, Z = 1 } }
        return part
    end
    local match, differ = FinishedPoseLocator.tolerances(far(animatedPart(BONES6, pose6()), 100000))
    near(match, 0.08, 1e-9, "1 km out")
    near(differ, 0.2, 1e-9)
    local broken = animatedPart(BONES6, pose6())
    broken.K2_GetComponentToWorld = function() error("no transform") end
    match, differ = FinishedPoseLocator.tolerances(broken)
    near(match, 0.02, 1e-9)
    near(differ, 0.05, 1e-9)
    -- 1 km out, the engine's figures come back 0.06 cm off (its world-space round trip): still found and confirmed
    local part = far(animatedPart(BONES6, pose6({ X = 0, Y = 0, Z = 5, tag = "animation" })), 100000)
    part.drawnPose = pose6()
    local exact = part.GetSocketTransform
    part.GetSocketTransform = function(self, name, space)
        local t = exact(self, name, space)
        if space == 2 or space == 3 then t.Translation.X = t.Translation.X + 0.06 end
        return t
    end
    local finished = eagerLocator(FakeNet.api({}), log)
    for n = 1, 4 do
        part.readBuffer = n % 2
        finished:poll(part)
    end
    truthy(finished:offsets(), "confirmed (a fixed 0.02 cm would not match)")
    truthy(finished:prepare(0, part, Fake.skeletalMesh("/Game/Art/F/F.F", BONES6, {}), 6), "and its skeleton accepted")
    local still = far(animatedPart(BONES6, pose6()), 100000)
    still.GetSocketTransform = part.GetSocketTransform
    eq(SourcePoseLocator.new(PoseLink.new(FakeNet.api({})), log):locate(still), Fake.SK_LIVE_OFFSET,
        "the local array too (0.05 cm alone would not match)")
    FinishedPoseLocator.PROBE_EVERY = 31
end)

test("the ponytail chain's bones are among those a probe looks at, wherever they sit in the skeleton", function()
    local bones = {}
    for i = 1, 40 do bones[i] = "b" .. i end
    bones[11], bones[12], bones[13] = "Ab-TL-HairB01", "Ab-TL-HairB05", "Ab-TL-HairB09" -- indices 10-12
    local part = animatedPart(bones, {})
    local with = FinishedPoseLocator.new(PoseLink.new(FakeNet.api({})), quietLog(), nil, objects())
    local picked = {}
    for _, index in ipairs(with:_bones(part, 40)) do picked[index] = true end
    truthy(picked[10] and picked[11] and picked[12], "the chain, which the spread over the skeleton misses")
    truthy(picked[39], "and the spread")
    local without = FinishedPoseLocator.new(PoseLink.new(FakeNet.api({})), quietLog())
    local spread = {}
    for _, index in ipairs(without:_bones(part, 40)) do spread[index] = true end
    falsy(spread[10] or spread[11] or spread[12], "the spread alone misses them")
end)

-- the review's C4: sends every 2nd frame at 90-100 frames a second; probes are per frame, every 31st (odd)
test("probes land on both buffers whatever the send cadence: per frame, an odd count apart, then on the next frame", function()
    local log = quietLog()
    local locator = FinishedPoseLocator.new(PoseLink.new(FakeNet.api({})), log)
    local part = animatedPart(BONES6, pose6({ X = 0, Y = 0, Z = 5, tag = "animation" }))
    part.drawnPose = pose6()
    local frames = 0
    for n = 1, 200 do
        part.readBuffer = n % 2 -- the engine swaps its buffers every frame
        frames = n
        if locator:poll(part) then break end
    end
    truthy(locator:offsets(), "confirmed")
    truthy(frames < 70, "within a few probes: " .. frames .. " frames")
end)

test("each part's skeleton is checked once: the drawn pose turned with its parents must give the engine's bones", function()
    local log = quietLog()
    local api = FakeNet.api({})
    local part = animatedPart(BONES6, pose6({ X = 0, Y = 0, Z = 5, tag = "animation" }))
    part.drawnPose = pose6()
    part.SkeletalMesh = Fake.skeletalMesh("/Game/Art/Character/PC/CH_P_EVE_30/CH_P_EVE_30.CH_P_EVE_30", BONES6, {})
    local locator = eagerLocator(api, log)
    for n = 1, 4 do
        part.readBuffer = n % 2 -- seen naming each buffer in turn, twice
        locator:poll(part)
    end
    truthy(locator:offsets())
    eq(table.concat(FinishedPoseLocator.parentsOf(part, 6), ","), "-1,0,1,2,3,4", "the engine's GetParentBone, by index")
    local parents = locator:prepare(2, part, part.SkeletalMesh, 6)
    eq(parents and #parents, 6)
    eq(table.concat(api.parents[2], ","), "-1,0,1,2,3,4", "given to the DLL for its track")
    -- a skeleton whose parents do not hold together is refused
    local broken = animatedPart(BONES6, pose6())
    broken.GetParentBone = function(self, name) return Fake.FName(name._s == "spine" and "hand_r" or "root") end
    eq(FinishedPoseLocator.parentsOf(broken, 6), nil, "a parent after its child")
    -- a pose that does not read back as the engine's (another layout in some class): refused
    local wrong = animatedPart(BONES6, pose6())
    wrong.drawnPose = pose6({ X = 9, Y = 9, Z = 9, tag = "elsewhere" })
    wrong.readBuffer = 0
    wrong.ints = { [Fake.SK_READ_INDEX] = 1, [Fake.SK_EDITABLE_INDEX] = 0 } -- the index lies
    eq(locator:prepare(3, wrong, Fake.skeletalMesh("/Game/Art/X/X.X", BONES6, {}), 6), nil)
    FinishedPoseLocator.PROBE_EVERY = 30
end)

-- 1.2.17: the engine's parent-space figure comes through world space, its float rounding divided by the parent's
-- scale; a part hidden by shrinking it gives a parent near zero. And the check says why it refused (coop_dump).
test("a bone under a shrunk parent is not compared, one under a small one within a wider tolerance, and why is said", function()
    local log = quietLog()
    local api = FakeNet.api({})
    local part = animatedPart(BONES6, pose6({ X = 0, Y = 0, Z = 5, tag = "animation" }))
    part.drawnPose = pose6()
    part.SkeletalMesh = Fake.skeletalMesh("/Game/Art/X/Shrunk.Shrunk", BONES6, {})
    local locator = eagerLocator(api, log)
    for n = 1, 4 do
        part.readBuffer = n % 2
        locator:poll(part)
    end
    truthy(locator:offsets())
    local parents = FinishedPoseLocator.parentsOf(part, 6)
    local bone = BONES6[4] -- 0-based 3; its parent is 0-based 2 (drawnPose[3])
    truthy(locator:agrees(part, parents, 6), "the drawn pose reads back as the engine's")
    part.engineSkew = { [bone] = 0.5 } -- the game has it half a centimetre elsewhere
    local ok, why = locator:agrees(part, parents, 6)
    falsy(ok)
    truthy(why:find("bone " .. bone .. ": the drawn pose has it 0.500 cm and 0.00 degrees from the game's", 1, true), why)
    part.drawnPose[3].S = { X = 0.001, Y = 0.001, Z = 0.001 } -- its parent shrunk under 0.01: not compared
    truthy(locator:agrees(part, parents, 6), "the bone under a shrunk parent is not compared")
    part.drawnPose[3].S = { X = 0.02, Y = 0.02, Z = 0.02 } -- 0.02: compared within the tolerance divided by 0.02
    truthy(locator:agrees(part, parents, 6), "0.5 cm is within 0.02 cm / 0.02")
    part.engineSkew = { [bone] = 5 }
    falsy(locator:agrees(part, parents, 6), "5 cm is not")
    local none, reason = locator:prepare(4, part, part.SkeletalMesh, 6)
    eq(none, nil)
    truthy(reason:find("bone " .. bone .. ":", 1, true), "prepare says why: " .. tostring(reason))
end)

test("the ponytail flip of the local array is measured against the drawn pose", function()
    local api = FakeNet.api({})
    local bones = { "root", "Bip001-Spine1", "Ab-TL-HairB01", "Ab-TL-HairB05", "Ab-TL-HairB09" }
    local turned = { X = 0, Y = 0.258819, Z = 0, W = 0.965926 } -- 30 degrees
    local function chainPose(q)
        return { { X = 1, Y = 0, Z = 0 }, { X = 0, Y = 0, Z = 50 }, { X = 0, Y = -5, Z = 10, Q = q },
            { X = 0, Y = -5, Z = -10, Q = q }, { X = 0, Y = -5, Z = -10, Q = q } }
    end
    local body = animatedPart(bones, chainPose(nil))
    body.drawnPose = chainPose(nil)
    body.simulating = { ["Ab-TL-HairB01"] = true, ["Ab-TL-HairB05"] = true, ["Ab-TL-HairB09"] = true }
    local check = ChainFlipCheck.new(PoseLink.new(api), objects())
    check:sync(body, 5, { -1, 0, 1, 2, 3 })
    eq(check.simulating, 3)
    local finished = { cs = Fake.SK_CS_OFFSET, index = Fake.SK_READ_INDEX }
    for n = 1, 40 do
        body.animPose = chainPose(n % 2 == 0 and turned or nil) -- every other capture lands before the physics step
        ChainFlipCheck.EVERY = 0
        check:sample(body:GetAddress(), 5, Fake.SK_LIVE_OFFSET, finished)
    end
    ChainFlipCheck.EVERY = 4
    eq(check.compared, 40)
    eq(check.flips, 20)
    eq(check.controlFlips, 0, "the spine is animated only")
    near(check.largest, 30, 0.1)
    local text = table.concat(check:describe(), "\n")
    truthy(text:find("3 simulate physics", 1, true), text)
    truthy(text:find("20 of 40", 1, true), text)
    local fresh = ChainFlipCheck.new(PoseLink.new(api), objects())
    truthy(fresh:describe()[1]:find("not measured", 1, true), "before the drawn pose is read")
    fresh:sync(animatedPart(BONES6, pose6()), 6, { -1, 0, 1, 2, 3, 4 })
    truthy(fresh:describe()[1]:find("none of", 1, true), "a body without the chain's bones")
end)

-- ---- VanillaCatalog and GameOutfit (1.2.13: others see the game's outfit) ------------------------------
local VanillaCatalog = require("VanillaCatalog")
local GameOutfit = require("GameOutfit")

local function filesOpener(files)
    return function(path)
        local text = files[path]
        if not text then return nil, path .. ": No such file or directory" end
        return { lines = function() return text:gmatch("[^\n]+") end, close = function() return true end }
    end
end

test("the catalog reads the stock mesh, ponytail physics and animation class of each of Eve's items", function()
    local log, lines = quietLog()
    local dir = "C:/g/SB/Content/Paks/~mods/CustomNanosuitSystem/Cosmetics/"
    eq(VanillaCatalog.folderFor("C:\\Games\\SB\\Binaries\\Win64\\ue4ss\\Mods\\SBCoop\\"),
        "C:\\Games\\SB\\Content/Paks/~mods/CustomNanosuitSystem/Cosmetics/")
    eq(VanillaCatalog.folderFor("C:/fake/SBCoop/"), nil)
    local files = {
        [dir .. "DekCNS-DefaultOutfitsEve.dekcns.json"] = '[{"UniqueFitID": "BS_08", "CharacterID": "Eve", "FitMeshType": "Body", '
            .. '"OutfitPaths": ["/Game/Art/A/CH_P_EVE_16.CH_P_EVE_16"], "PonyPhysics": "/Game/Art/A/PP.PP"},'
            .. '{"UniqueFitID": "Lily_1", "CharacterID": "Lily", "FitMeshType": "Body", "OutfitPaths": ["/Game/Art/L.L"]},'
            .. '{"UniqueFitID": "Bad", "FitMeshType": "Body", "OutfitPaths": ["C:/evil.dll"]}, 5, {"no": "id"}]',
        [dir .. "DekCNS-DefaultHairs.dekcns.json"] = '[{"UniqueFitID": "Hair_000", "FitMeshType": "Hair", '
            .. '"OutfitPaths": ["/Game/Art/H/EVE_HR_01.EVE_HR_01"], "AnimationBP": "/Game/Art/H/EVE_HR_01_AnimBP.EVE_HR_01_AnimBP"}]',
        [dir .. "DekCNS-DefaultEarrings.dekcns.json"] = '[{"UniqueFitID": "Earring_001", "FitMeshType": "Ears", '
            .. '"OutfitPaths": ["/Game/Art/E/ACC_EAR_01M.ACC_EAR_01M"], "AnimationBP": "/Game/Art/E/ACC_EAR_01M_AnimBP.ACC_EAR_01M_AnimBP_C"}]',
        [dir .. "DekCNS-DefaultAccessories.dekcns.json"] = "{ not json",
    }
    local catalog = VanillaCatalog.new(dir, filesOpener(files), log)
    eq(catalog:load(), 3)
    local suit = catalog:item("BS_08")
    eq(suit.kind, "suit")
    eq(suit.mesh, "/Game/Art/A/CH_P_EVE_16.CH_P_EVE_16")
    eq(suit.ponyPhysics, "/Game/Art/A/PP.PP")
    eq(catalog:item("Hair_000").animClass, "/Game/Art/H/EVE_HR_01_AnimBP.EVE_HR_01_AnimBP_C", "the generated class")
    eq(catalog:item("Earring_001").animClass, "/Game/Art/E/ACC_EAR_01M_AnimBP.ACC_EAR_01M_AnimBP_C")
    eq(catalog:item("Earring_001").kind, "earrings")
    eq(catalog:item("Lily_1"), nil, "not Eve's")
    eq(catalog:item("Bad"), nil, "a path outside /Game and /Engine")
    truthy(table.concat(lines, "\n"):find("cannot read the item catalog DekCNS-DefaultAccessories", 1, true),
        table.concat(lines, "\n"))
    eq(VanillaCatalog.new(nil, filesOpener({}), log):load(), 0, "no folder: nothing")
end)

-- what EquippedItems:look gives: { [mesh slot] = { mesh, animClass, label } }, where it came from, unknown items
local function outfitWith(look, source, unknown, mode)
    local log, lines = quietLog()
    local settings = { values = { outfit = mode }, get = function(self, k) return self.values[k] end,
        set = function(self, k, v) self.values[k] = v end, save = function() end }
    local asked = {}
    local outfit = GameOutfit.new({
        equipped = { look = function(_, character, now)
            asked[#asked + 1] = { character = character, now = now }
            if look then return look, source, unknown end
            return nil, source
        end },
        settings = settings, config = {}, log = log })
    return outfit, lines, settings, asked
end

local SUIT = { mesh = "/Game/Art/S/Suit.Suit", label = "suit BS_08" }
local HAIR = { mesh = "/Game/Art/H/Hair.Hair", animClass = "/Game/Art/H/ABP.ABP_C", label = "hair Hair_000" }

local function wornDoc()
    local doc = Appearance.newDocument()
    doc.tracks[0] = { mesh = "/Game/Mods/Dress.Dress", bones = { "root" } }
    doc.tracks[1] = { mesh = "/Game/Mods/Hair.Hair", bones = { "root" } }
    local function part(mesh, extra)
        local c = { kind = "SK", parent = -1, socket = "", mesh = mesh, visible = true, follow = 0, physics = "/Game/Mods/P.P",
            materials = { { slot = 0, path = "/Game/Mods/M.M" } }, hiddenSections = { 3 }, clothOff = true }
        for k, v in pairs(extra or {}) do c[k] = v end
        return c
    end
    doc.components = { part("/Game/Mods/Dress.Dress"), part("/Game/Mods/Hair.Hair", { follow = 1 }),
        part("/Game/Mods/Stocking.Stocking"), part("/Game/Art/Face/F.F"), part("/Game/Mods/Sword.Sword", { follow = -1 }),
        part("/Game/Mods/Glasses.Glasses", { visible = false }), part("/Game/Mods/Earring.Earring") }
    -- the game's mesh slot of each part (0 body, 2 hair, 9 accessory 1), and whether the character owns it
    local parts = { { slot = 0, own = true }, { slot = 2, own = true }, { own = true }, { own = true }, { own = false },
        { own = true }, { slot = 9, own = true } }
    return doc, parts
end

test("the game's outfit: the suit's, hair's and earrings' stock meshes, a mod's own parts hidden, the rest as worn", function()
    local earring = { mesh = "/Game/Art/E/Ear.Ear", label = "accessory 1 Earring_001" }
    local outfit, lines, _, asked = outfitWith({ [0] = SUIT, [2] = HAIR, [9] = earring }, "the game dressing you",
        { "accessory 2 Glasses_9" })
    local doc, parts = wornDoc()
    local character = { name = "Eve" }
    local report = outfit:apply(doc, parts, character, 1234)
    eq(asked[1].character, character, "asked about your character")
    eq(asked[1].now, 1234)
    local body, hair = doc.components[1], doc.components[2]
    eq(body.mesh, "/Game/Art/S/Suit.Suit")
    eq(doc.tracks[0].mesh, "/Game/Art/S/Suit.Suit", "the skeleton every receiver builds")
    eq(#body.materials, 0, "its own materials")
    eq(body.hiddenSections, nil)
    eq(body.clothOff, nil)
    eq(body.physics, "")
    eq(hair.mesh, "/Game/Art/H/Hair.Hair")
    eq(hair.animClass, "/Game/Art/H/ABP.ABP_C")
    eq(doc.tracks[1].mesh, "/Game/Art/H/Hair.Hair", "the hair's own skeleton")
    eq(doc.components[7].mesh, "/Game/Art/E/Ear.Ear", "accessory 1 by its mesh slot")
    eq(doc.components[3].visible, false, "a mod's own part, not a stock mesh: hidden")
    eq(doc.components[4].visible, true, "a stock mesh that is no slot: kept")
    eq(doc.components[5].visible, true, "an attached actor's part (the weapon): kept")
    eq(doc.tracks[0].bones[1], "root", "the stream is still the worn skeleton's")
    eq(report.source, "the game dressing you")
    eq(report.unknown[1], "accessory 2 Glasses_9")
    local text = table.concat(lines, "\n")
    truthy(text:find("others see the game's outfit (the game dressing you): suit BS_08 instead of Dress; hair Hair_000 "
        .. "instead of Hair; accessory 1 Earring_001 instead of Earring | hidden (outfit mod parts): Stocking | not in the "
        .. "catalog, sent as worn: accessory 2 Glasses_9", 1, true), text)
    outfit:apply(wornDoc())
    local _, said = table.concat(lines, "\n"):gsub("others see the game's outfit", "")
    eq(said, 1, "the same outcome is logged once")
end)

test("the game's outfit is off with coop_outfit worn, and says why when it cannot be made", function()
    local worn = outfitWith({ [0] = SUIT }, "the save StellarBladeSave01", {}, "worn")
    local doc = wornDoc()
    eq(worn:apply(doc), nil)
    eq(doc.components[1].mesh, "/Game/Mods/Dress.Dress", "untouched")
    local blind, lines = outfitWith(nil, "the save folder is not known yet")
    doc = wornDoc()
    local problem = blind:apply(doc).problem
    truthy(problem:find("what the game has equipped is not known (the save folder is not known yet)", 1, true), problem)
    eq(doc.components[1].mesh, "/Game/Mods/Dress.Dress", "sent as worn")
    truthy(table.concat(lines, "\n"):find("sending what you wear", 1, true))
    local same = outfitWith({ [0] = { mesh = "/Game/Mods/Dress.Dress", label = "suit BS_08" } }, "the game dressing you", {})
    doc = wornDoc()
    eq(same:apply(doc).kept[1], "suit BS_08", "already the game's mesh")
    eq(#doc.components[1].materials, 1, "and kept as worn")
    local described = table.concat(same:describe(), "\n")
    truthy(described:find("equipped items from: the game dressing you", 1, true), described)
end)

-- ---- where the game's equipment comes from (1.2.15): what the game puts on you, else the save being played ------
local EquippedItemsLook = require("EquippedItems")
local GameMeshWatch = require("GameMeshWatch")
local SaveFileEquipment = require("SaveFileEquipment")

-- A Stellar Blade save file (fake_save: UE 4.26 tagged properties behind "EVAS")
local FakeSave = require("fake_save")
local function saveFile(created, entries, wide) return FakeSave.file(created, entries, wide) end

local function binaryFiles(files)
    local opened = {}
    return function(path, mode)
        opened[#opened + 1] = path
        assert(mode == "rb", "save files are read as binary, got " .. tostring(mode))
        local data = files[path]
        if not data then return nil, path .. ": No such file or directory" end
        return { read = function(_, n) return data:sub(1, n) end, close = function() return true end }
    end, opened
end

test("a save file's equipment is read slot by slot from its tagged properties", function()
    local data = saveFile(638000000000000000, { { 5, "BS_02", true }, { 8, "Hair_000", false }, { 10, "Earring_001", true, 2 },
        { 15, "LilyCostume_001", true } })
    local slots = assert(SaveFileEquipment.parse(data))
    eq(slots[5].alias, "BS_02")
    eq(slots[5].equiped, true)
    eq(slots[8].alias, "Hair_000")
    eq(slots[8].equiped, false, "the hair being worn says false in real saves too")
    eq(slots[10].alias, "Earring_001")
    eq(slots[15].alias, "LilyCostume_001")
    eq(SaveFileEquipment.describe(slots), "5=BS_02*, 8=Hair_000, 10=Earring_001*, 15=LilyCostume_001*")
    eq(SaveFileEquipment.createdAt(data), 638000000000000000)
    eq(assert(SaveFileEquipment.parse(saveFile(1, { { 5, "BS_08", true } }, true)))[5].alias, "BS_08", "UTF-16 strings")
    eq(select(2, SaveFileEquipment.parse("GVAS....")), "not a Stellar Blade save")
    eq(select(2, SaveFileEquipment.parse("EVAS" .. string.rep("x", 100))), "no Equipment map in the first bytes")
    local cut = data:sub(1, #data - 120)
    local none, why = SaveFileEquipment.parse(cut)
    eq(none, nil, "a file cut short (the game was writing it)")
    truthy(why:find("past the end", 1, true) or why:find("bad string", 1, true), why)
end)

test("the save being played: the slot the game names, else the playthrough started last", function()
    local dir = "C:/Users/X/AppData/Local/SB/Saved/SaveGames/123/"
    local open, opened = binaryFiles({
        [dir .. "StellarBladeSave00.sav"] = saveFile(100, { { 5, "BS_08", true } }), -- an old playthrough
        [dir .. "StellarBladeSave01.sav"] = saveFile(300, { { 5, "BS_02", true } }),
        [dir .. "StellarBladeSave02.sav"] = saveFile(200, { { 5, "BS_Green_Suit", true } }),
    })
    local saves = SaveFileEquipment.new(open)
    local slots, name = saves:current(dir, nil)
    eq(name, "StellarBladeSave01")
    eq(slots[5].alias, "BS_02")
    slots, name = saves:current(dir, "StellarBladeSave02")
    eq(name, "StellarBladeSave02", "the game's own slot name wins")
    eq(slots[5].alias, "BS_Green_Suit")
    eq(select(2, saves:current(dir, "../../evil")), "StellarBladeSave01", "a slot name that is no plain name is not used")
    for _, path in ipairs(opened) do truthy(path:sub(1, #dir) == dir and path:match("StellarBladeSave%d%d%.sav$"), path) end
    local _, why = SaveFileEquipment.new(binaryFiles({})):current(dir, nil)
    eq(why, "no save found in your save folder", "no folder or account id in the message")
end)

local function watchedCharacter(address, slots)
    local character = { _address = address, slots = slots }
    function character:GetAddress() return self._address end
    function character:IsValid() return true end
    function character:GetSBSkeletalMeshComponent(slot)
        local mesh = self.slots[slot]
        if not mesh then return { IsValid = function() return false end } end
        local asset = { IsValid = function() return true end, GetFullName = function() return "SkeletalMesh " .. mesh.path end }
        local anim = mesh.anim and { IsValid = function() return true end,
            GetFullName = function() return "AnimBlueprintGeneratedClass " .. mesh.anim end } or nil
        return { IsValid = function() return true end, SkeletalMesh = asset, AnimClass = anim }
    end
    return character
end

-- UE4SS passes hook parameters wrapped (:get())
local function param(v) return { get = function() return v end } end

test("the game dressing your character is seen from its own NotifyBP_SetMesh: stock meshes only, per character", function()
    local log, lines = quietLog()
    local hooks, unhooked = {}, {}
    local watch = GameMeshWatch.new({ log = log,
        registerHook = function(path, fn) hooks[#hooks + 1] = { path = path, fn = fn } return 7, 8 end,
        unregisterHook = function(path, pre, post) unhooked[#unhooked + 1] = { path = path, pre = pre, post = post } end })
    local eve = watchedCharacter(0x1000, { [0] = { path = "/Game/Art/Character/PC/CH_P_EVE_30/CH_P_EVE_30.CH_P_EVE_30" },
        [2] = { path = "/Game/Art/Character/PC/Hair/EVE_HR_01.EVE_HR_01", anim = "/Game/Art/Character/PC/Hair/ABP.ABP_C" } })
    eq(watch:meshes(eve), nil, "nothing seen yet")
    watch:ensure(eve, 0)
    eq(#hooks, 1, "registered once you exist")
    eq(hooks[1].path, GameMeshWatch.FUNCTION)
    truthy(watch:registered())
    watch:ensure(eve, 16)
    eq(#hooks, 1, "once")
    hooks[1].fn(param(eve), param(0))
    hooks[1].fn(param(eve), param(2))
    local meshes = watch:meshes(eve)
    eq(meshes[0].mesh, "/Game/Art/Character/PC/CH_P_EVE_30/CH_P_EVE_30.CH_P_EVE_30")
    eq(meshes[2].animClass, "/Game/Art/Character/PC/Hair/ABP.ABP_C")
    -- an outfit mod puts its own dress on (its mesh is not one of the game's): not the game's choice
    eve.slots[0] = { path = "/Game/Floria338/Repair480/SK_Waist480.SK_Waist480" }
    hooks[1].fn(param(eve), param(0))
    eq(watch:meshes(eve)[0].mesh, "/Game/Art/Character/PC/CH_P_EVE_30/CH_P_EVE_30.CH_P_EVE_30", "the game's stays")
    -- a new character (a level load): the old one's are let go, the hook registered again
    local newEve = watchedCharacter(0x2000, { [0] = { path = "/Game/DLC/Suits/CH_P_EVE_99.CH_P_EVE_99" } })
    hooks[1].fn(param(newEve), param(0)) -- dressed while it spawned, before the tick saw it
    watch:ensure(newEve, 5000)
    eq(watch:meshes(eve), nil, "the old character's are gone")
    eq(watch:meshes(newEve)[0].mesh, "/Game/DLC/Suits/CH_P_EVE_99.CH_P_EVE_99", "what was seen while it spawned is kept")
    eq(unhooked[1].pre, 7)
    eq(unhooked[1].post, 8)
    eq(#hooks, 2, "registered again")
    eq(watch.seen, 3, "the outfit mod's dress was not counted")
    -- a hook that cannot be registered: said once, tried again every RETRY_MS
    local failing = 0
    local broken = GameMeshWatch.new({ log = log, registerHook = function() failing = failing + 1 error("no UFunction") end })
    broken:ensure(eve, 0)
    broken:ensure(eve, 100)
    broken:ensure(eve, GameMeshWatch.RETRY_MS + 1)
    eq(failing, 2)
    truthy(table.concat(lines, "\n"):find("cannot watch the game dressing your character", 1, true))
    GameMeshWatch.new({ log = log }):ensure(eve, 0) -- Config.WatchGameMeshes off: nothing registered, nothing fails
end)

test("the game's equipment: what the game put on each slot, the save for the rest, each item by the catalog", function()
    local dir = "C:/L/SB/Saved/SaveGames/76561190000000000/"
    local open = binaryFiles({ [dir .. "StellarBladeSave01.sav"] = saveFile(300, { { 5, "BS_02", true }, { 8, "Hair_000", false },
        { 10, "Earring_001", true }, { 11, "Glasses_404", true }, { 1, "Gear_Common_1", true } }) })
    local catalog = { item = function(_, alias)
        return ({ BS_02 = { mesh = "/Game/Art/S/CH_P_EVE_30.CH_P_EVE_30" },
            Hair_000 = { mesh = "/Game/Art/H/EVE_HR_01.EVE_HR_01", animClass = "/Game/Art/H/ABP.ABP_C" },
            Earring_001 = { mesh = "/Game/Art/E/ACC_EAR_01M.ACC_EAR_01M" } })[alias]
    end }
    local seen = nil
    local controller = { IsValid = function() return true end, CurrentLoadContext = { SlotName = "StellarBladeSave01" } }
    local account = { OnlineAccountInfo = { OnlineAccountID = "76561190000000000" } }
    local findAll = {}
    local items = EquippedItemsLook.new({
        FindAllOf = function(name) findAll[#findAll + 1] = name return name == "SBSaveBase" and { account } or nil end,
        GetPlayerController = function() return controller end,
        watch = { meshes = function() return seen end },
        saves = SaveFileEquipment.new(open), catalog = catalog,
        getenv = function(name) return name == "LOCALAPPDATA" and "C:/L/" or nil end })
    local look, source, unknown = items:look({}, 0)
    eq(look[0].mesh, "/Game/Art/S/CH_P_EVE_30.CH_P_EVE_30", "the suit from the save")
    eq(look[0].label, "suit BS_02")
    eq(look[2].animClass, "/Game/Art/H/ABP.ABP_C")
    eq(look[9].mesh, "/Game/Art/E/ACC_EAR_01M.ACC_EAR_01M", "earrings: equipment slot 10 is mesh slot 9")
    eq(look[10], nil)
    eq(unknown[1], "accessory 2 Glasses_404", "an item the catalog does not know is sent as worn")
    eq(source, "the save StellarBladeSave01")
    -- the game dressed you since: its meshes win, slot by slot
    seen = { [0] = { mesh = "/Game/Art/S/CH_P_EVE_16.CH_P_EVE_16" } }
    look, source = items:look({}, 100)
    eq(look[0].mesh, "/Game/Art/S/CH_P_EVE_16.CH_P_EVE_16")
    eq(look[0].label, "suit CH_P_EVE_16")
    eq(look[2].mesh, "/Game/Art/H/EVE_HR_01.EVE_HR_01", "the hair still from the save")
    eq(source, "the game dressing you and the save StellarBladeSave01")
    -- the account id is looked up once, the save read again at most every SAVE_EVERY_MS
    local n = 0
    for _, name in ipairs(findAll) do if name == "SBSaveBase" then n = n + 1 end end
    eq(n, 1)
    -- nothing known: why
    local blind = EquippedItemsLook.new({ saves = SaveFileEquipment.new(binaryFiles({})), getenv = function() return nil end })
    local none, why = blind:look({}, 0)
    eq(none, nil)
    eq(why, "the save folder is not known yet")
end)

-- ---- cutscenes (1.2.15: "when my character is in a live cutscene, hide all other users until I'm out") -----------
local CutsceneWatch = require("CutsceneWatch")

local function scene(fields)
    local character = { _address = 0x5000 }
    for k, v in pairs(fields or {}) do character[k] = v end
    function character:GetAddress() return self._address end
    function character:IsValid() return true end
    return character
end

local function cutsceneWatch(mode, config)
    local log, lines = quietLog()
    local settings = { values = { cutscenes = mode }, get = function(self, k) return self.values[k] end,
        set = function(self, k, v) self.values[k] = v end, save = function() end }
    return CutsceneWatch.new({ settings = settings, config = config or {}, log = log }), lines, settings
end

test("a cutscene is the game's own count of sequences playing you, without control; its end waits out a cut", function()
    local watch, lines = cutsceneWatch()
    local eve = scene({ AttachedToLevelSequenceRefCount = 0, PlayableWhenLevelSequenceRefCount = 0 })
    eq(watch:update(eve, 0), false, "gameplay")
    eve.AttachedToLevelSequenceRefCount = 1
    eq(watch:update(eve, 16), true, "a sequence plays you: hidden at once")
    eve.AttachedToLevelSequenceRefCount = 0 -- a cut to the next take: the game attaches you again a few frames later
    eq(watch:update(eve, 32), true, "a cut does not show the others")
    eq(watch:update(eve, 16 + CutsceneWatch.END_MS - 1), true, "until END_MS after the last tick that said so")
    eve.AttachedToLevelSequenceRefCount = 2
    eq(watch:update(eve, 600), true)
    eve.AttachedToLevelSequenceRefCount = 0
    eq(watch:update(eve, 700), true)
    eq(watch:update(eve, 700 + CutsceneWatch.END_MS), false, "over")
    local text = table.concat(lines, "\n")
    truthy(text:find("you are in a cutscene: the other players are hidden until it ends", 1, true), text)
    truthy(text:find("cutscene over: the other players are shown again", 1, true), text)
    -- a sequence that leaves you control is no cutscene
    eve.AttachedToLevelSequenceRefCount, eve.PlayableWhenLevelSequenceRefCount = 1, 1
    eq(watch:update(eve, 2000), false, "you still play")
    local history = table.concat(watch:describe(eve, nil), "\n")
    truthy(history:find("sequences 1, with control 1 -> gameplay", 1, true), history)
    truthy(history:find("AttachedToLevelSequenceRefCount=1", 1, true), history)
end)

test("a count the game left behind ends with your character; coop_cutscene show turns it off", function()
    local watch, lines, settings = cutsceneWatch()
    local eve = scene({ AttachedToLevelSequenceRefCount = 1, PlayableWhenLevelSequenceRefCount = 0 })
    eq(watch:update(eve, 0), true)
    eq(watch:update(nil, 16), false, "no character (a level load): over at once")
    eq(watch:update(eve, 32), true)
    local respawned = scene({ _address = 0x6000, AttachedToLevelSequenceRefCount = 0 })
    eq(watch:update(respawned, 48), false, "another character: what the old one said does not hold")
    eq(watch:update(eve, 64), true)
    eq(watch:update(eve, 64 + CutsceneWatch.LONG_MS), true)
    truthy(table.concat(lines, "\n"):find("hidden for 5 minutes", 1, true), "a stuck count is said")
    watch:setEnabled(false)
    eq(settings.values.cutscenes, "show")
    eq(watch:update(eve, 64 + CutsceneWatch.LONG_MS + 16), false, "off: shown at once")
    local off = cutsceneWatch(nil, { HideOthersInCutscenes = false })
    eq(off:update(eve, 0), false, "Config.HideOthersInCutscenes = false")
    -- the counts cannot be read: the game's own test stands in
    local called = scene({ IsAttachedToLevelSequenceWithoutPlayable = function() return true end })
    eq(cutsceneWatch():update(called, 0), true)
    local blind, said = cutsceneWatch()
    eq(blind:update(scene({}), 0), false)
    truthy(table.concat(said, "\n"):find("cannot tell when you are in a cutscene", 1, true))
end)

test("a pose says when its sender is in a cutscene, and older receivers skip the flag", function()
    local PoseMessageFlag = require("PoseMessage")
    local msg = { seq = 4, location = { X = 1, Y = 2, Z = 3 }, rotation = { X = 0, Y = 0, Z = 0, W = 1 }, tracks = {},
        cutscene = true }
    local blob = PoseMessageFlag.encode(msg)
    eq(blob:sub(-2), ";c")
    eq(PoseMessageFlag.decode(blob).cutscene, true)
    msg.cutscene = nil
    msg.tracks = { [0] = "K1:abc" }
    local plain = PoseMessageFlag.decode(PoseMessageFlag.encode(msg))
    eq(plain.cutscene, false)
    eq(plain.tracks[0], "K1:abc")
    local withTrack = PoseMessageFlag.decode(PoseMessageFlag.encode({ seq = 5, location = msg.location,
        rotation = msg.rotation, tracks = { [0] = "K1:abc" }, cutscene = true }))
    eq(withTrack.tracks[0], "K1:abc", "the flag is no track")
    eq(withTrack.cutscene, true)
end)

-- 1.2.0 invite joining: codes, verdicts, settings, friends, NetLink, clipboard, console, network check.
-- (tests/test_lua_mod.py runs this file; the new ones register their tests with the same runner.)
require("test_invite_units")

-- review wf_67b98c6b-ac9 (1.2.22): after a gap (still: nothing sent), the root moves only over the last interval before
-- the new pose, not slowly across the whole gap.
test("the puppet root holds through a send gap and then moves over one interval", function()
    local Puppet = require("Puppet")
    local p = setmetatable({ _snaps = {}, _interval = 16, _jitter = 2, _delay = 60, _away = false,
        _deps = { config = { TeleportDistance = 800 } } }, { __index = Puppet })
    local function pose(seq, x) return { seq = seq, location = { X = x, Y = 0, Z = 0 },
        rotation = { X = 0, Y = 0, Z = 0, W = 1 }, scale = { X = 1, Y = 1, Z = 1 } } end
    for i = 1, 5 do p:onPose(pose(i, 0), i * 16) end -- 16..80: standing at 0
    p:onPose(pose(6, 100), 400)                      -- still until 400, then a step to 100
    local d, held = p._delay, 400 - p._interval       -- the hold snapshot: one interval before the step
    truthy(math.abs(p:_sample(400 + d).location.X - 100) < 0.01, "drawn at 400: the new pose")
    local before = p:_sample(held + d - 1)
    truthy(before.location.X < 0.01, "held through the gap: " .. tostring(before.location.X))
    local mid = p:_sample((held + 400) / 2 + d)
    truthy(math.abs(mid.location.X - 50) < 0.5, "the step drawn over that last interval: " .. tostring(mid.location.X))
end)

-- 1.2.24: the log says why a copy was rebuilt (the first shape difference).
test("Appearance.shapeDiff names the first difference that makes another shape", function()
    local function doc(mesh, follow, extra)
        local d = { components = { { kind = "SK", mesh = "/Game/A/Body.Body", parent = 0, socket = "", follow = 0 },
            { kind = "SK", mesh = mesh, parent = 1, socket = "", follow = follow } },
            tracks = { [0] = { mesh = "/Game/A/Body.Body", bones = { "Root", "Pelvis" } } } }
        if extra then d.components[3] = { kind = "SM", mesh = "/Game/A/Ear.Ear", parent = 1, socket = "ear", follow = -1 } end
        return d
    end
    eq(Appearance.shapeDiff(nil, doc("/Game/A/Hair.Hair", 1)), "first look")
    eq(Appearance.shapeDiff(doc("/Game/A/Hair.Hair", 1), doc("/Game/A/Hair.Hair", 1)), nil, "same shape")
    eq(Appearance.shapeDiff(doc("/Game/A/Hair.Hair", 1), doc("/Game/A/Hair2.Hair2", 1)), "part 2 mesh: Hair -> Hair2")
    eq(Appearance.shapeDiff(doc("/Game/A/Hair.Hair", 1), doc("/Game/A/Hair.Hair", 0)), "part 2 follow: 1 -> 0")
    eq(Appearance.shapeDiff(doc("/Game/A/Hair.Hair", 1), doc("/Game/A/Hair.Hair", 1, true)), "2 parts -> 3")
    local b = doc("/Game/A/Hair.Hair", 1)
    b.tracks[1] = { mesh = "/Game/A/Hair.Hair", bones = { "H1" } }
    eq(Appearance.shapeDiff(doc("/Game/A/Hair.Hair", 1), b), "skeleton 1 added")
end)

-- 1.2.24: "seated" travels in the pose (older decoders skip a field they do not know).
test("a pose says when its player is seated", function()
    local PoseMessage = require("PoseMessage")
    local base = { seq = 3, location = { X = 1, Y = 2, Z = 3 }, rotation = { X = 0, Y = 0, Z = 0, W = 1 }, tracks = {} }
    eq(PoseMessage.decode(PoseMessage.encode(base)).seated, false)
    base.seated = true
    local blob = PoseMessage.encode(base)
    truthy(blob:sub(-2) == ";s", blob)
    local back = PoseMessage.decode(blob)
    eq(back.seated, true); eq(back.cutscene, false)
    base.cutscene = true
    back = PoseMessage.decode(PoseMessage.encode(base))
    eq(back.seated, true); eq(back.cutscene, true)
end)
