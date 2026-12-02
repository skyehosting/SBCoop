-- 1.2.28 hitch pass: tests for the tick group (each test fails against 1.2.27 and passes with the fix).
-- Small fakes of their own (no shared fake): SoundShare, CutsceneWatch and CoopSession:tick, counting the engine calls.
local CoopSession = require("CoopSession")
local CutsceneWatch = require("CutsceneWatch")
local SoundShare = require("SoundShare")

-- An engine object: its address, how often GetAddress was asked, and its full name (a sound asset's).
local function object(address, path, class)
    local o = { _address = address, _path = path, _class = class or "SoundCue", gets = 0 }
    function o:GetAddress() self.gets = self.gets + 1; return self._address end
    function o:IsValid() return true end
    function o:GetFullName() return self._class .. " " .. self._path end
    return o
end

local STEP = "/Game/Sound/FootSteps/PC/Step_01.Step_01"
local SWING = "/Game/Sound/Motion/Swing_01.Swing_01"
local ATTEN = "/Game/Sound/SoundAsset/Attenuation/ATT_Footstep.ATT_Footstep"

-- A SoundShare on fakes. `w` is the world: w.cues / w.attens (what FindAllOf finds), w.prints (objectPrint by
-- address; nil: the DLL has no SBPose_ObjectPrint), w.queue (the tap's next soundTake), w.parts (your parts' addresses).
local function soundWorld(opts)
    opts = opts or {}
    local w = { cues = {}, attens = {}, prints = opts.prints, queue = "", level = "F02", parts = nil, online = true,
        count = 1, finds = 0, printReads = 0, mine = {}, sent = {} }
    w.character = object(0x1000, "/Game/Eve", "SBCharacter")
    local cdo = object(4242, "/Script/Engine.Default__AudioComponent", "AudioComponent")
    local deps = {
        net = {
            soundInstall = function() return true, 0 end,
            soundSetMine = function(_, key) w.mine[#w.mine + 1] = key end,
            soundTake = function() local q = w.queue; w.queue = ""; return q end,
        },
        broadcast = {
            mirrorOn = function() return false end,
            level = function() return w.level end,
            partAddresses = function() return w.parts or {} end, -- a new {} while there is no read (as LocalBroadcast)
            boneNames = function() return { "Bip001-Head" } end,
        },
        remotes = { count = function() return w.count end },
        objects = { findIndex = function(_, name) return name == "FX_Foot_L" and 77 or nil end },
        FindAllOf = function(class)
            w.finds = w.finds + 1
            return class == "SoundCue" and w.cues or w.attens
        end,
        StaticFindObject = function() return cdo end,
        statics = function() return nil end,
        config = { ShareSounds = true },
        log = { info = function() end, warnOnce = function() end },
        send = function(blob) w.sent[#w.sent + 1] = blob; return true end,
        online = function() return w.online end,
    }
    if w.prints then
        deps.objectPrint = function(address) w.printReads = w.printReads + 1; return w.prints[address] end
    end
    w.share = SoundShare.new(deps)
    -- a sound the game started on your part `parent` (0: on the character)
    function w.tap(sound, atten, parent, volume)
        w.queue = w.queue .. string.format("%d:%d:0:%d:%d:77:0:%.2f:1.00;", sound._address, atten and atten._address or 0,
            w.character._address, parent or 0, volume or 1)
    end
    -- a tick with your character at `address` (another address: a respawn), given by the tick as CoopSession does
    function w.tick(now, address)
        if address then w.character._address = address end
        w.share:tick(now, w.character, false, address)
    end
    function w.cue(address, path)
        local o = object(address, path)
        w.cues[#w.cues + 1] = o
        if w.prints then w.prints[address] = "SoundCue|" .. path .. "|" .. address end
        return o
    end
    function w.atten(address, path)
        local o = object(address, path, "SoundAttenuation")
        w.attens[#w.attens + 1] = o
        if w.prints then w.prints[address] = "SoundAttenuation|" .. path .. "|" .. address end
        return o
    end
    return w
end

-- ---- item 17: your addresses are rebuilt only when they change ----------------------------------------------------
test("an idle sound tick rebuilds nothing of your addresses and asks the character nothing", function()
    local w = soundWorld()
    w.parts = { 0x2000, 0x3000 }
    w.tick(1000, 0x1000)
    local index = w.share._partIndex
    for t = 1, 10 do w.tick(1000 + 16 * t, 0x1000) end
    eq(w.character.gets, 0, "the address comes from the tick: no GetAddress")
    eq(w.share._partIndex, index, "the part index is the same table: not rebuilt")
    eq(#w.mine, 1, "the DLL told once")
    eq(w.mine[1], "4096,8192,12288")
    -- a new parts table with the same parts (a full read that found the same): nothing changes
    w.parts = { 0x2000, 0x3000 }
    w.tick(2000, 0x1000)
    eq(#w.mine, 1, "the same parts: the DLL is not told again")
    eq(w.share._partIndex[0x3000], 2)
end)

test("your addresses are given to the DLL again exactly when the parts or the character change", function()
    local w = soundWorld()
    w.tick(1000, 0x1000) -- before the first full read: no parts
    w.tick(1016, 0x1000)
    w.parts = { 0x2000 }
    w.tick(1032, 0x1000)
    w.parts = { 0x2000, 0x5000 }
    w.tick(1048, 0x1000)
    w.tick(1064, 0x1100) -- a respawn: another character
    w.character._address = 0x1000
    w.tick(1080) -- no address from the tick: asked of the character (as before)
    eq(table.concat(w.mine, " | "), "4096 | 4096,8192 | 4096,8192,20480 | 4352,8192,20480 | 4096,8192,20480")
    eq(w.share._partIndex[0x5000], 2)
    eq(w.share._partIndex[0x2000], 1)
end)

-- the S message is byte-identical to 1.2.27's for the same sounds (a guard: it passes before and after the fix)
test("the S message is byte-identical: path, socket, volume, pitch, attenuation and part", function()
    local w = soundWorld({ prints = {} })
    local step, atten = w.cue(0x7000, STEP), w.atten(0x7100, ATTEN)
    w.parts = { 0x2000, 0x3000 }
    w.tick(1000, 0x1000)
    w.tap(step, atten, 0x3000, 0.8)
    w.tap(step, nil, 0x2000, 1)
    w.tick(1016, 0x1000)
    eq(#w.sent, 1)
    eq(w.sent[1], STEP .. ",FX_Foot_L,0.80,1.00," .. ATTEN .. ",2;" .. STEP .. ",FX_Foot_L,1.00,1.00,-,1")
end)

-- ---- item 7: the sound paths survive respawns and outfit changes (checked by their print) --------------------------
test("a respawn or an outfit change keeps the known sound paths: no new walk of every object", function()
    local w = soundWorld({ prints = {} })
    local step = w.cue(0x7000, STEP)
    w.parts = { 0x2000 }
    w.tick(1000, 0x1000)
    w.tap(step)
    w.tick(1016, 0x1000)
    eq(w.finds, 2, "the first sound: one walk (cues and attenuations)")
    eq(#w.sent, 1)
    w.tick(5000, 0x1100) -- respawned: another character object
    w.tap(step)
    w.tick(5016, 0x1100)
    eq(w.finds, 2, "a respawn: the path is still known")
    eq(#w.sent, 2, "and the sound is sent")
    w.parts = { 0x2000, 0x2100 } -- an outfit change: other parts
    w.tick(9000, 0x1100)
    w.tap(step)
    w.tick(9016, 0x1100)
    eq(w.finds, 2, "an outfit change: no walk")
    eq(#w.sent, 3)
    eq(w.sent[3], w.sent[1], "the same message")
end)

test("after a level change each known path is checked by its print once: kept when the same, looked up when not", function()
    local w = soundWorld({ prints = {} })
    local step, swing = w.cue(0x7000, STEP), w.cue(0x7200, SWING)
    w.tick(1000, 0x1000)
    w.tap(step); w.tap(swing)
    w.tick(1016, 0x1000)
    eq(w.finds, 2)
    eq(#w.sent, 1)
    w.level = "F03"
    -- the swing's address now holds another sound (its print differs): the old path must not be sent for it
    w.cues[2] = object(0x7200, STEP)
    w.prints[0x7200] = "SoundCue|" .. STEP .. "|other"
    w.tick(5000, 0x1000)
    local reads = w.printReads
    w.tap(step); w.tap(w.cues[2])
    w.tick(5016, 0x1000)
    eq(w.finds, 4, "the changed address was looked up again")
    eq(w.sent[2], STEP .. ",FX_Foot_L,1.00,1.00,-,1;" .. STEP .. ",FX_Foot_L,1.00,1.00,-,1", "its new path is sent")
    local checked = w.printReads - reads
    w.tap(step)
    w.tick(5032, 0x1000)
    eq(w.printReads - reads, checked, "checked once per level: not at every sound")
    eq(#w.sent, 3)
end)

test("a sound not loaded before a level change is looked for again after it, never twice within one", function()
    local w = soundWorld({ prints = {} })
    local late = object(0x7300, SWING)
    w.tick(1000, 0x1000)
    w.queue = string.format("%d:0:0:%d:0:77:0:1.00:1.00;", 0x7300, 0x1000)
    w.tick(1016, 0x1000)
    eq(w.finds, 2, "walked once: not found")
    eq(#w.sent, 0)
    w.queue = string.format("%d:0:0:%d:0:77:0:1.00:1.00;", 0x7300, 0x1000)
    w.tick(3000, 0x1000)
    eq(w.finds, 2, "known missing on this level: no walk")
    w.cues[#w.cues + 1] = late
    w.prints[0x7300] = "SoundCue|" .. SWING .. "|x"
    w.level = "F03"
    w.tick(5000, 0x1000)
    w.queue = string.format("%d:0:0:%d:0:77:0:1.00:1.00;", 0x7300, 0x1000)
    w.tick(5016, 0x1000)
    eq(w.finds, 4, "another level: looked for again")
    eq(#w.sent, 1)
end)

test("without the DLL's object print (an older DLL) a respawn forgets the paths as before", function()
    local w = soundWorld() -- no prints: no objectPrint
    local step = w.cue(0x7000, STEP)
    w.tick(1000, 0x1000)
    w.tap(step)
    w.tick(1016, 0x1000)
    eq(w.finds, 2)
    w.tick(5000, 0x1100)
    w.tap(step)
    w.tick(5016, 0x1100)
    eq(w.finds, 4, "walked again, as in 1.2.27")
    w.parts = { 0x2000 }
    w.tick(9000, 0x1100)
    w.tap(step)
    w.tick(9016, 0x1100)
    eq(w.finds, 6, "and after an outfit change")
    eq(#w.sent, 3)
end)

test("the kept sound paths are capped before a walk, never during it: every sound a walk finds is sent", function()
    local cap = SoundShare.MAX_PATHS
    SoundShare.MAX_PATHS = 3
    local ok, err = pcall(function()
        local w = soundWorld({ prints = {} })
        for i = 1, 5 do w.cue(0x8000 + i, "/Game/Sound/Motion/S" .. i .. ".S" .. i) end
        w.tick(1000, 0x1000)
        for i = 1, 5 do w.queue = w.queue .. string.format("%d:0:0:%d:0:77:0:1.00:1.00;", 0x8000 + i, 0x1000) end
        w.tick(1016, 0x1000)
        eq(#w.sent, 1)
        local lines = 0
        for _ in w.sent[1]:gmatch("[^;]+") do lines = lines + 1 end
        eq(lines, 5, "all five found by the walk are sent (none wiped by the cap mid-walk)")
        eq(w.share._missingCount, 0, "none taken for a missing one")
        -- the next walk (a new sound) makes room first: what is kept stays bounded
        w.cue(0x8010, "/Game/Sound/Motion/S10.S10")
        w.queue = string.format("%d:0:0:%d:0:77:0:1.00:1.00;", 0x8010, 0x1000)
        w.tick(3000, 0x1000)
        local n = 0
        for _ in pairs(w.share._paths) do n = n + 1 end
        truthy(n <= 3, "bounded again at the next walk, got " .. n)
        eq(#w.sent, 2)
    end)
    SoundShare.MAX_PATHS = cap
    if not ok then error(err, 0) end
    eq(SoundShare.MAX_PATHS, 8192)
end)

test("an outfit change looks again for a sound the walk did not find (as 1.2.27), keeping the known paths", function()
    local w = soundWorld({ prints = {} })
    local step = w.cue(0x7000, STEP)
    w.parts = { 0x2000 }
    w.tick(1000, 0x1000)
    w.tap(step)
    w.queue = w.queue .. string.format("%d:0:0:%d:0:77:0:1.00:1.00;", 0x7300, 0x1000) -- not loaded yet
    w.tick(1016, 0x1000)
    eq(w.finds, 2)
    eq(w.share._missingCount, 1)
    w.cues[#w.cues + 1] = object(0x7300, SWING)
    w.prints[0x7300] = "SoundCue|" .. SWING .. "|x"
    w.parts = { 0x2000, 0x2100 } -- an outfit change, same level and character
    w.tick(5000, 0x1000)
    w.queue = string.format("%d:0:0:%d:0:77:0:1.00:1.00;", 0x7300, 0x1000)
    w.tap(step)
    w.tick(5016, 0x1000)
    eq(w.finds, 4, "looked for again after the outfit change")
    eq(w.sent[#w.sent], SWING .. ",FX_Foot_L,1.00,1.00,-,1;" .. STEP .. ",FX_Foot_L,1.00,1.00,-,1", "and sent")
    eq(w.printReads > 0, true)
end)

-- ---- item 11: the tick resolves once and passes along ---------------------------------------------------------------
local WORLD, BODY = { "world" }, { "body" }

local function sessionWorld(opts)
    opts = opts or {}
    local s = { worlds = 0, bodies = 0, remoteTicks = {}, count = opts.count or 0, now = 1000 }
    local character = object(0x1000, "/Game/Eve", "SBCharacter")
    function character:IsAttachedToLevelSequenceWithoutPlayable() return opts.cutscene == true end
    function character:IsRunningInteraction() return false end
    if opts.cutscene then
        character.AttachedToLevelSequenceRefCount, character.PlayableWhenLevelSequenceRefCount = 1, 0
    end
    s.character = character
    local log = { info = function() end, warnOnce = function() end }
    local config = { KeepaliveSeconds = 5, ShareSounds = true }
    local sw = soundWorld()
    sw.character = character
    local d = {
        native = { now = function() return s.now end, beat = function() end,
            hostInfo = function() return false, 0, 0, false end },
        console = { flush = function() end },
        autoConnect = { tick = function() end },
        connection = { pump = function() end, target = function() return nil end, id = function() return 1 end,
            send = function() return true end },
        join = { tick = function() end },
        avatar = { refresh = function() return character end,
            world = function() s.worlds = s.worlds + 1; return WORLD end,
            bodyTransform = function() return nil end },
        broadcast = { tick = function() end, level = function() return "F02" end },
        remotes = { count = function() return s.count end,
            tick = function(_, _, world, body, _, hidden) s.remoteTicks[#s.remoteTicks + 1] = { world = world, body = body,
                hidden = hidden } end },
        invites = { tick = function() end }, autoAccept = { tick = function() end }, netCheck = { tick = function() end },
        config = config, log = log,
        fallbackBody = function() s.bodies = s.bodies + 1; return BODY end,
        cutscene = CutsceneWatch.new({ settings = { get = function() return nil end }, config = config, log = log }),
        sounds = sw.share,
    }
    s.session = CoopSession.new(d)
    function s.tick() s.now = s.now + 16; s.session:tick() end
    return s
end

test("the tick asks your character's address once (cutscene watch and sound sharing share it)", function()
    local s = sessionWorld()
    s.tick()
    eq(s.character.gets, 1, "one GetAddress a tick")
    s.tick()
    eq(s.character.gets, 2)
end)

test("with nobody to show, the tick reads neither the world nor your body mesh", function()
    local s = sessionWorld({ count = 0 })
    s.tick(); s.tick()
    eq(s.worlds, 0, "no GetWorld")
    eq(s.bodies, 0, "no body mesh")
    eq(#s.remoteTicks, 2, "the copies still tick")
    eq(s.remoteTicks[1].world, nil)
end)

test("in your cutscene (nothing is built) the tick reads neither the world nor your body mesh", function()
    local s = sessionWorld({ count = 1, cutscene = true })
    s.tick()
    eq(s.remoteTicks[1].hidden, true)
    eq(s.worlds, 0)
    eq(s.bodies, 0)
end)

-- a guard: with a copy to place, RemotePlayers gets the same world and body as in 1.2.27
test("with a copy to show, the copies get the world and your body mesh as before", function()
    local s = sessionWorld({ count = 1 })
    s.tick()
    eq(s.remoteTicks[1].world, WORLD)
    eq(s.remoteTicks[1].body, BODY)
    eq(s.worlds, 1)
    eq(s.bodies, 1)
end)
