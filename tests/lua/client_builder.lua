-- Builds a fake game client: a world with an Eve-like character, the real SBCoop Bootstrap wired
-- to fake UE4SS globals and a fake SBCoopNet, and helpers to tick it and type console commands.
local Fake = require("fake_ue")
local FakeNet = require("fake_net")
local FakeSave = require("fake_save")
local Bootstrap = require("Bootstrap")
local CodeText = require("CodeText")
local Config = require("Config")
local FrameHook = require("FrameHook")
local Log = require("Log")
local NetLink = require("NetLink")
local PoseLink = require("PoseLink")

local Builder = {}

Builder.EPOCH = 1764380000 -- the fake wall clock (Unix seconds) at FakeNet.clock 0
Builder.SETTINGS = "C:/fake/SBCoop/settings.txt"
Builder.MOD_VERSION = "9.9.9-test" -- what main.lua would pass as MOD_VERSION

local P = "/Game/Art/Character/PC/"
Builder.BODY = P .. "CH_P_EVE_09/CH_P_EVE_09.CH_P_EVE_09"
Builder.BODY2 = P .. "CH_P_EVE_16/CH_P_EVE_16.CH_P_EVE_16"
Builder.MODBODY = "/Game/OutfitMods/Yorha/VK_Nier.VK_Nier"
Builder.HAIR = P .. "Hair/SK_Hair_Pony.SK_Hair_Pony"
Builder.EYES = P .. "Eyes/SK_Eyes.SK_Eyes"
Builder.EARRING = "/Game/Art/Acc/SM_Earring_03.SM_Earring_03"
Builder.SWORD = "/Game/Art/Weapon/SK_BloodEdge.SK_BloodEdge"
Builder.PONY_PA = P .. "Hair/PA_Pony.PA_Pony"
Builder.HAIR_ANIM = P .. "Hair/ABP_Hair_Pony.ABP_Hair_Pony_C" -- the hair's own animation blueprint (physics)
Builder.DRESS_MAT = P .. "CH_P_EVE_09/MI_Dress.MI_Dress"
Builder.SKIN_MAT = P .. "CH_P_EVE_09/MI_Skin.MI_Skin"
Builder.ALT_MAT = P .. "CH_P_EVE_09/MI_Dress_Red.MI_Dress_Red"
Builder.PATTERN = P .. "CH_P_EVE_09/T_Pattern.T_Pattern"
Builder.MOD_PART = "/Game/Floria338/SK_Stocking.SK_Stocking" -- a part an outfit mod adds to the character
-- (1.3.0) an enemy's body and its material (enemy streaming)
Builder.ENEMY_MESH = "/Game/Art/Character/Monster/CH_M_NA_34/CH_M_NA_34.CH_M_NA_34"
Builder.ENEMY_MAT = "/Game/Art/Character/Monster/CH_M_NA_34/MI_NA_34.MI_NA_34"
local ENEMY_BONES = { "root", "pelvis", "spine", "head", "claw_r" }

local BODY_BONES = { "root", "pelvis", "spine", "head", "hand_r", "pony_root" }

function Builder.defineAssets()
    Fake.material(Builder.DRESS_MAT)
    Fake.material(Builder.SKIN_MAT)
    Fake.material(Builder.ALT_MAT)
    Fake.texture(Builder.PATTERN)
    Fake.skeletalMesh(Builder.BODY, BODY_BONES, { Fake.assets[Builder.DRESS_MAT], Fake.assets[Builder.SKIN_MAT] })
    Fake.skeletalMesh(Builder.BODY2, BODY_BONES, { Fake.assets[Builder.SKIN_MAT] })
    Fake.skeletalMesh(Builder.MODBODY, { "root", "pelvis", "spine", "head", "hand_r", "pony_root", "skirt_1" },
        { Fake.assets[Builder.SKIN_MAT] })
    Fake.skeletalMesh(Builder.HAIR, { "root", "head", "pony_1", "pony_2" }, {})
    Fake.skeletalMesh(Builder.EYES, { "root", "head", "eye_l", "eye_r" }, {})
    Fake.skeletalMesh(Builder.SWORD, { "Root", "Blade" }, {})
    Fake.staticMesh(Builder.EARRING, {})
    Fake.physicsAsset(Builder.PONY_PA)
    Fake.animClass(Builder.HAIR_ANIM)
    Fake.skeletalMesh(Builder.SUIT_MESH, BODY_BONES, {}) -- the game's own mesh of the equipped suit BS_08
    Fake.skeletalMesh(Builder.MOD_PART, BODY_BONES, {})
    Fake.material(Builder.ENEMY_MAT)
    Fake.skeletalMesh(Builder.ENEMY_MESH, ENEMY_BONES, { Fake.assets[Builder.ENEMY_MAT] })
end

local ANIM = { IsValid = function() return true end }

-- What the game's equipment menu has on (ESBEquipType slots): a stat gear, the suit, the hair (its flag is
-- false in real saves too) and earrings.
Builder.EQUIPPED = { [1] = { alias = "Gear_Common_1" }, [5] = { alias = "BS_08" }, [8] = { alias = "Hair_000", equiped = false },
    [10] = { alias = "Earring_001" } }
Builder.SUIT_MESH = P .. "CH_P_EVE_16/CH_P_EVE_16.CH_P_EVE_16"

-- Where the game keeps this account's saves (%LOCALAPPDATA%/SB/Saved/SaveGames/<online account id>/): the save being
-- played (StellarBladeSave01, named by the controller's CurrentLoadContext) holds Builder.EQUIPPED unless
-- options.equipped, and an older playthrough's StellarBladeSave00 holds the new-game suit.
Builder.LOCALAPPDATA = "C:\\Users\\Tester\\AppData\\Local"
Builder.ACCOUNT = "76561190000000001"
Builder.SAVES = "C:\\Users\\Tester\\AppData\\Local/SB/Saved/SaveGames/" .. Builder.ACCOUNT .. "/"
Builder.SAVE_SLOT = "StellarBladeSave01"

-- The game dressing `client`'s character: its NotifyBP_SetMesh(slot) runs (the hook UE4SS calls after it).
local function param(v) return { get = function() return v end } end
function Builder.dress(client, slot)
    local fn = client.hooks[require("GameMeshWatch").FUNCTION]
    assert(fn, "the mod watches the game dressing you once your character exists (one tick)")
    fn(param(client.character), param(slot))
end

-- The CustomNanosuitSystem mod's catalog of stock meshes for Builder.EQUIPPED (VanillaCatalog), added to `files`
-- under Builder.CATALOG: pass options.config = { VanillaCatalogFolder = Builder.CATALOG }.
Builder.CATALOG = "C:/fake/cns/"
function Builder.catalogFiles(files)
    files[Builder.CATALOG .. "DekCNS-DefaultOutfitsEve.dekcns.json"] = '[{"UniqueFitID": "BS_08", "CharacterID": "Eve", '
        .. '"DisplayName": "Black Kunoichi", "FitMeshType": "Body", "OutfitPaths": ["' .. Builder.SUIT_MESH .. '"], '
        .. '"PonyPhysics": "/Game/Art/Character/PC/CH_P_EVE_16/CH_P_EVE_16_PonytailPhysicsAsset.CH_P_EVE_16_PonytailPhysicsAsset"}, '
        .. '{"UniqueFitID": "LilyCostume_001", "CharacterID": "Lily", "FitMeshType": "Body", "OutfitPaths": ["/Game/Art/Lily/L.L"]}]'
    files[Builder.CATALOG .. "DekCNS-DefaultHairs.dekcns.json"] = '[{"UniqueFitID": "Hair_000", "FitMeshType": "Hair", '
        .. '"OutfitPaths": ["' .. Builder.HAIR .. '"], "AnimationBP": "' .. Builder.HAIR_ANIM:gsub("_C$", "") .. '", '
        .. '"UserConfigs": {"ShapeKeys": [], "MaterialToggles": [{"MaterialIndex": 1, "Value": true}]}}]'
    files[Builder.CATALOG .. "DekCNS-DefaultEarrings.dekcns.json"] = '[{"UniqueFitID": "Earring_001", "FitMeshType": "Ears", '
        .. '"OutfitPaths": ["' .. Builder.EARRING .. '"]}]'
    return files
end

-- The game's item tables with rows for Builder.EQUIPPED.
function Builder.defineItemTables()
    Fake.dataTable("/Game/Local/Data/ItemTable.ItemTable", {
        { "BS_08", { Category = "NanoSuit", EquipmentAlias = "Body_BS_08", EquipmentAlias2 = "None" } },
        { "Hair_000", { Category = "Hair", EquipmentAlias = "Hair_Default_Part1", EquipmentAlias2 = "Hair_Default_Part2" } },
        { "Earring_001", { Category = "EarRing", EquipmentAlias = "Earring_001", EquipmentAlias2 = "None" } },
    })
    Fake.dataTable("/Game/Local/Data/EquipmentTable.EquipmentTable", {
        { "Body_BS_08", { Type = "Body", MountingResourcePath = "SkeletalMesh'" .. Builder.SUIT_MESH .. "'" } },
        { "Hair_Default_Part1", { Type = "Hair1", MountingResourcePath = "SkeletalMesh'" .. Builder.HAIR .. "'",
            AnimAssetPath = Builder.HAIR_ANIM } },
        { "Earring_001", { Type = "Accessory1", MountingResourcePath = "StaticMesh'" .. Builder.EARRING .. "'",
            AttachSocket = "ear_l" } },
    })
end

local function at(x, y, z) return { Translation = { X = x, Y = y, Z = z }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } } end

-- An Eve: body (animated), ponytail hair with its own anim, eyes following the body, an earring
-- on a socket, and a sword on an attached weapon actor (sheathed = hidden).
function Builder.character(world)
    local ch = Fake.actor(world, Fake.EVE_CLASS, "CH_P_EVE_01_Blueprint_C_1")
    local body = Fake.component("SkeletalMeshComponent", ch, { anim = ANIM, world = at(100, 200, 50) })
    body:SetSkeletalMesh(Fake.assets[Builder.BODY], true)
    body.sockets = { ear_l = at(100, 210, 210), weapon_r = at(140, 200, 120) }
    body.materials[1] = Fake.mid(Fake.assets[Builder.DRESS_MAT], { Gloss = 0.5 }, { Tint = { R = 1, G = 0.2, B = 0.1, A = 1 } },
        { Pattern = Fake.assets[Builder.PATTERN] })
    ch.Mesh = body

    local hair = Fake.component("SkeletalMeshComponent", ch, { anim = ANIM, world = at(100, 200, 50), attachParent = body })
    hair:SetSkeletalMesh(Fake.assets[Builder.HAIR], true)
    hair.PhysicsAssetOverride = Fake.assets[Builder.PONY_PA]

    local eyes = Fake.component("SkeletalMeshComponent", ch, { world = at(100, 200, 50), attachParent = body })
    eyes:SetSkeletalMesh(Fake.assets[Builder.EYES], true)
    eyes.MasterPoseComponent = body

    local earring = Fake.component("StaticMeshComponent", ch, { world = at(100, 212, 205), attachParent = body, socket = "ear_l" })
    earring:SetStaticMesh(Fake.assets[Builder.EARRING])

    local weaponActor = Fake.actor(world, "/Script/Engine.Actor", "BP_Weapon_BloodEdge_C_1")
    local sword = Fake.component("SkeletalMeshComponent", weaponActor, { world = at(140, 200, 130), attachParent = body,
        socket = "weapon_r", visible = false })
    sword:SetSkeletalMesh(Fake.assets[Builder.SWORD], true)
    weaponActor.components = { sword }
    ch.attached = { weaponActor }
    -- ACharacter::CharacterMovement (tp's safe landing, 1.2.22): DisableMovement sets MOVE_None (0); `modes` records
    -- every SetMovementMode(mode, custom)
    ch.CharacterMovement = { mode = 1, modes = {},
        DisableMovement = function(self) self.mode = 0 end,
        IsFalling = function(self) return self.mode == 3 end, -- a test sets mode = 1 when she lands
        SetMovementMode = function(self, mode, custom)
            assert(math.type(mode) == "integer" and math.type(custom) == "integer", "SetMovementMode(EMovementMode, uint8)")
            self.mode = mode
            self.modes[#self.modes + 1] = mode
        end }

    ch.components = { body, hair, eyes, earring }
    -- ASBCharacter's own counts of the level sequences playing it, and of those that leave you control (cutscenes)
    ch.AttachedToLevelSequenceRefCount = 0
    ch.PlayableWhenLevelSequenceRefCount = 0
    -- ASBCharacter's components by the game's mesh slot (0 body, 2 hair); anything else is no slot. Like the game's,
    -- it only ever gives a part the character still has.
    ch.slots = { [0] = body, [2] = hair }
    ch.GetSBSkeletalMeshComponent = function(self, slot)
        assert(math.type(slot) == "integer", "GetSBSkeletalMeshComponent(ESBSkelMeshSlot)")
        local c = self.slots[slot]
        if c then
            for _, has in ipairs(self.components) do
                if has == c then return c end
            end
        end
        return Fake.invalid
    end
    body.animPose = { { X = 1, Y = 0, Z = 0, tag = "idle" }, { X = 0, Y = 0, Z = 90, tag = "idle" },
        { X = 0, Y = 0, Z = 20, tag = "idle" }, { X = 0, Y = 0, Z = 30, tag = "idle" }, { X = 0, Y = 0, Z = 10, tag = "idle" },
        { X = 0, Y = 0, Z = 5, tag = "idle" } }
    hair.animPose = { { X = 0, Y = 0, Z = 0, tag = "sway" }, { X = 0, Y = 0, Z = 160, tag = "sway" },
        { X = 0, Y = -5, Z = 150, tag = "sway" }, { X = 0, Y = -12, Z = 140, tag = "sway" } }
    return ch, { body = body, hair = hair, eyes = eyes, earring = earring, sword = sword, weapon = weaponActor }
end

-- (1.3.0) An enemy in `client`'s world at (x, y) (its feet; its capsule's middle 90 cm above them): one skeletal body
-- (CharacterMesh0, as coop_enemyprobe saw), IsBattle() from `enemy.battle` (true) and GetLookAtTargetCharacter() from
-- `enemy.target` (the client's character; nil: nobody). `step(enemy, n)` moves its claw (its animation).
local enemies = 0
function Builder.enemy(client, x, y)
    enemies = enemies + 1
    local e = Fake.actor(client.world, Fake.ENEMY_CLASS, "CH_M_NA_34_Blueprint_C_" .. (2147471383 + enemies))
    local body = Fake.component("SkeletalMeshComponent", e, { anim = ANIM, world = at(x, y, 50) })
    body:SetSkeletalMesh(Fake.assets[Builder.ENEMY_MESH], true)
    body.animPose = { { X = 0, Y = 0, Z = 0, tag = "fight" }, { X = 0, Y = 0, Z = 80, tag = "fight" },
        { X = 0, Y = 0, Z = 30, tag = "fight" }, { X = 0, Y = 0, Z = 40, tag = "fight" }, { X = 20, Y = 0, Z = 0, tag = "fight" } }
    e.Mesh, e.components, e.body = body, { body }, body
    e.location = { X = x, Y = y, Z = 140 }
    e.battle, e.target = true, client.character
    e.IsBattle = function(self) return self.battle == true end
    e.GetLookAtTargetCharacter = function(self) return self.target or Fake.invalid end
    return e
end

-- The enemy's animation moves on (its claw), so its poses change.
function Builder.animate(enemy, n)
    local pose = Fake.copy(enemy.body.animPose)
    pose[5] = { X = 20 + n % 7, Y = 0, Z = 0, tag = "fight" }
    enemy.body.animPose = pose
end

-- Moves an enemy (its actor and its body).
function Builder.moveEnemy(enemy, x, y)
    enemy.location = { X = x, Y = y, Z = 140 }
    enemy.body.world = at(x, y, 50)
end

-- `client` fights: its character is in battle (it scans the world for the enemies fighting it).
function Builder.fight(client, on)
    rawset(client.character, "IsBattle", function() return on ~= false end)
end

-- The pose the game draws found on `client` (LocalBroadcast's probe confirms it over a few hundred frames in game;
-- enemies are streamed only once it is): as test_freeze's capture tests do, the fake's layout set as found.
function Builder.drawnPoseFound(client)
    client.app.finished._found = { cs = Fake.SK_CS_OFFSET, index = Fake.SK_READ_INDEX }
end

-- The copy of enemy `eid` streamed by player `sender` in `client`'s world (EnemyStream's internals), or nil.
function Builder.enemyCopyOf(client, sender, eid)
    local list = client.app.enemyStream._senders[sender]
    local e = list and list[eid]
    return e and e.puppet, e
end

-- An in-memory file system with Windows rules: rename fails onto an existing file. `fs.log` records
-- every open for writing, rename and remove; `fs.failWrite[path]` makes opening that path for writing fail.
local function memoryFs(files)
    local fs = { log = {}, failWrite = {} }
    function fs.open(path, mode)
        if mode == "r" or mode == "rb" then
            if not files[path] then return nil, path .. ": No such file or directory" end
            local data = files[path]
            local lines = {}
            for line in data:gmatch("[^\n]+") do lines[#lines + 1] = line end
            return { lines = function() local i = 0 return function() i = i + 1 return lines[i] end end,
                read = function(_, n) return n == "a" and data or data:sub(1, n) end, close = function() return true end }
        end
        fs.log[#fs.log + 1] = "write " .. path
        if fs.failWrite[path] then return nil, path .. ": Permission denied" end
        local buffer = {}
        return {
            write = function(self, ...) for _, v in ipairs({ ... }) do buffer[#buffer + 1] = tostring(v) end return self end,
            close = function() files[path] = table.concat(buffer) return true end,
        }
    end
    function fs.rename(from, to)
        fs.log[#fs.log + 1] = "rename " .. from .. " " .. to
        if not files[from] then return nil, from .. ": No such file or directory" end
        if files[to] then return nil, to .. ": File exists" end
        files[to], files[from] = files[from], nil
        return true
    end
    function fs.remove(path)
        fs.log[#fs.log + 1] = "remove " .. path
        if not files[path] then return nil, path .. ": No such file or directory" end
        files[path] = nil
        return true
    end
    return fs
end
Builder.memoryFs = memoryFs

-- UE4SS 3.0.1's Key table (a part): its NUM_ZERO is numpad 9's code, as in UE4SS
Builder.KEYS = { NUM_ZERO = 0x69, NUM_ONE = 0x61, NUM_TWO = 0x62, NUM_THREE = 0x63, NUM_FOUR = 0x64, NUM_FIVE = 0x65,
    NUM_SIX = 0x66, NUM_SEVEN = 0x67, NUM_EIGHT = 0x68, NUM_NINE = 0x69, F1 = 0x70, F2 = 0x71, F3 = 0x72, F4 = 0x73,
    F5 = 0x74, F6 = 0x75, F7 = 0x76, F8 = 0x77, F9 = 0x78, F10 = 0x79, F11 = 0x7A, F12 = 0x7B, PAGE_UP = 0x21,
    PAGE_DOWN = 0x22, END = 0x23, HOME = 0x24, INSERT = 0x2D, K = 0x4B, FIVE = 0x35 }

local function validObject(fields)
    local o = fields or {}
    o.valid = o.valid ~= false
    o.IsValid = function(self) return self.valid end
    return o
end

-- options: files (a settings.txt and others, shared by a relaunch), config (Config overrides), net (the
-- fake network place: lan, public, publicPort, flags, stun; see fake_net), noConsole (the in-game
-- console does not exist yet: set client.viewport.ViewportConsole.valid = true to make it), prepare (called
-- with the fake api before the mod starts: an older DLL, say).
function Builder.client(name, relays, map, options)
    options = options or {}
    local client = { name = name, files = options.files or {}, logs = {}, commands = {}, loops = {}, queue = {},
        consoleLines = {}, replies = {}, keybinds = {}, hooks = {}, unhooked = {}, findAllOf = {}, queued = 0, loopRuns = 0,
        noFrameFunction = options.noFrameFunction == true, loopDue = {}, inAsync = false, asyncCalls = {} }
    client.viewport = validObject({ ViewportConsole = validObject({ valid = not options.noConsole }) })
    client.localPlayer = validObject({ ViewportClient = client.viewport }) -- the ULocalPlayer outlives every level
    client.world = Fake.world(map or "F02")
    client.character, client.parts = Builder.character(client.world)
    -- the game's save data: what its equipment menu has on (Builder.EQUIPPED unless options.equipped)
    client.saveGame = Fake.saveGame("/Engine/Transient.SBSaveGame_" .. name, options.equipped or Builder.EQUIPPED)
    -- the save files on disk (options.noSaves: none), and the save object that names the account they are kept under
    if not options.noSaves then
        local saves = Builder.SAVES
        client.files[saves .. Builder.SAVE_SLOT .. ".sav"] = client.files[saves .. Builder.SAVE_SLOT .. ".sav"]
            or FakeSave.file(300, FakeSave.entries(options.equipped or Builder.EQUIPPED))
        client.files[saves .. "StellarBladeSave00.sav"] = client.files[saves .. "StellarBladeSave00.sav"]
            or FakeSave.file(100, { { 5, "BS_Green_Suit", true } })
    end
    client.saveBase = validObject({ OnlineAccountInfo = { OnlineAccountID = { ToString = function() return Builder.ACCOUNT end } } })
    -- the player controller: an actor of the current world, freed with it at a level change (a new one is made there)
    local function spawnController()
        client.controller = Fake.playerController(client.world, {
            Player = client.localPlayer,
            Pawn = client.character,
            CurrentSaveContext = { SaveGameData = client.saveGame },
            CurrentLoadContext = { SlotName = { ToString = function() return Builder.SAVE_SLOT end } },
            _onMessage = function(text) client.consoleLines[#client.consoleLines + 1] = text end,
        })
        return client.controller
    end
    spawnController()
    client.api = FakeNet.api(relays, options.net)
    if options.prepare then options.prepare(client.api) end
    client.netOptions = options.net
    local config = {}
    for k, v in pairs(Config) do config[k] = v end
    for k, v in pairs(options.config or {}) do config[k] = v end
    client.config = config
    local log = Log.new("[" .. name .. "] ", function(text) client.logs[#client.logs + 1] = text end, true, CodeText.forLog)
    client.fs = memoryFs(client.files)
    client.kismet = Fake.kismetLibrary() -- this game's console variables (KismetSystemLibrary)
    local env = {
        FName = Fake.FName,
        EFindName = Fake.EFindName,
        StaticFindObject = function(path)
            if path == Fake.KISMET then return client.kismet end
            -- client.noFrameFunction (options.noFrameFunction): a game whose player objects implement none of the
            -- per-frame functions (a test can make it appear later)
            if client.noFrameFunction and path == Fake.EVE_TICK then return Fake.invalid end
            -- assets, classes and default objects only: in the game, UE4SS's StaticFindObject cannot find a spawned
            -- actor or component by its path (bUseUObjectArrayCache; 1.2.11 relied on it and found no player)
            return Fake.StaticFindObject(path)
        end,
        LoadAsset = Fake.LoadAsset,
        FindAllOf = function(className)
            assert(type(className) == "string", "FindAllOf(string)")
            client.findAllOf[className] = (client.findAllOf[className] or 0) + 1 -- each walks every object in the game
            if className == "SBSaveGame" then return { client.saveGame } end
            if className == "SBSaveBase" then return { client.saveBase } end
            if client.loaded and client.loaded[className] then return client.loaded[className] end -- a test's objects
            if className == "PlayerController" then
                local c = client.controller -- nil while a level change has none (dropController)
                return (c and not rawget(c, "_freed") and rawget(c, "_valid")) and { c } or nil
            end
            return nil
        end,
        RegisterConsoleCommandGlobalHandler = function(command, fn) client.commands[command] = fn end,
        -- each loop runs once its interval has passed since it last ran (UE4SS: process_delayed_actions)
        LoopAsync = function(ms, fn)
            assert(math.type(ms) == "integer" and type(fn) == "function", "LoopAsync(integer, function)")
            client.loops[#client.loops + 1] = fn
            client.loopDue[fn] = { every = ms, due = FakeNet.clock + ms }
        end,
        -- client.queued: every call (UE4SS 3.0.1 makes a Lua thread on the calling thread at each one)
        ExecuteInGameThread = function(fn)
            client.queued = client.queued + 1
            client.queue[#client.queue + 1] = fn
        end,
        -- UE4SS's key binds (1.2.27): the callbacks of each key, fired by client:press (UE4SS's update thread)
        RegisterKeyBind = function(key, fn)
            assert(math.type(key) == "integer" and type(fn) == "function", "RegisterKeyBind(integer, function)")
            client.keybinds[key] = client.keybinds[key] or {}
            table.insert(client.keybinds[key], fn)
        end,
        Key = Builder.KEYS,
        RegisterHook = function(path, fn)
            assert(type(path) == "string" and type(fn) == "function", "RegisterHook(string, function)")
            client.hooks[path] = fn
            client.hookIds = (client.hookIds or 0) + 1
            return client.hookIds, client.hookIds -- a Blueprint function's hook: UE4SS gives the same id twice
        end,
        UnregisterHook = function(path, pre, post)
            assert(type(path) == "string" and type(pre) == "number" and type(post) == "number", "UnregisterHook(string, int, int)")
            client.unhooked[#client.unhooked + 1] = path
            client.hooks[path] = nil
        end,
        getenv = function(variable) return variable == "LOCALAPPDATA" and Builder.LOCALAPPDATA or nil end,
        io = client.fs,
        os = client.fs,
        time = function() return Builder.EPOCH + FakeNet.clock // 1000 end,
    }
    if options.ueHelpers then
        -- UE4SS's UEHelpers.GetPlayerController / GetPlayer as main.lua passed them up to 1.2.10: the controller is
        -- kept between calls and asked IsValid() at every call (Mods/shared/UEHelpers/UEHelpers.lua:66-96)
        local cache = Fake.invalid
        local function controller()
            if cache:IsValid() then return cache end
            for _, c in ipairs(env.FindAllOf("PlayerController") or {}) do
                if c:IsValid() and c:IsLocalPlayerController() then cache = c break end
            end
            return cache
        end
        env.GetPlayerController = controller
        env.GetPlayer = function()
            local c = controller()
            if c:IsValid() and c.Pawn then return c.Pawn end
            return Fake.invalid
        end
    end
    -- client.asyncCalls: every UE4SS function and SBCoopNet binding the mod calls from UE4SS's async thread (a
    -- LoopAsync callback), by name
    local function counted(name, fn)
        return function(...)
            if client.inAsync then client.asyncCalls[#client.asyncCalls + 1] = name end
            return fn(...)
        end
    end
    for k, v in pairs(env) do if type(v) == "function" then env[k] = counted(k, v) end end
    for k, v in pairs(client.api) do if type(v) == "function" and k:match("^SB") then client.api[k] = counted(k, v) end end
    client.app = Bootstrap.start(env, NetLink.new(client.api), PoseLink.new(client.api), config, log, "C:/fake/SBCoop/",
        Builder.MOD_VERSION)

    -- A hard level change under way: the player controller is destroyed and none exists until newController().
    function client:dropController()
        self.controller:K2_DestroyActor()
        self.controller = nil
    end
    function client:newController() return spawnController() end

    -- The game's per-frame functions this frame: the pawn's ReceiveTick, called by the engine on its game thread every
    -- frame while the pawn lives (a hooked one runs its hook, as UE4SS does).
    function client:frame()
        local pawn = self.character
        if not (pawn and rawget(pawn, "_valid") and not rawget(pawn, "_freed")) then return end
        local fn = self.hooks[Fake.EVE_TICK]
        if fn then fn({ get = function() return pawn end }, { get = function() return 0.016 end }) end
    end

    -- One rendered frame: the engine's frame counter moves; the game starts the player once a new controller is there
    -- (ClientRestart, on the game thread); the player's objects tick (client:frame); then UE4SS's async loops run (one
    -- whose callback returns true ends, as in UE4SS) and what they queued.
    function client:tick()
        self.kismet.frame = self.kismet.frame + 1
        local restart = self.hooks[FrameHook.RESTART]
        local controller = self.controller
        if restart and controller and rawget(controller, "_valid") and self.restarted ~= controller then
            self.restarted = controller
            restart({ get = function() return controller end }, { get = function() return self.character end })
        end
        self:frame()
        local loops = self.loops
        self.loops = {}
        for _, loop in ipairs(loops) do
            local done = false
            local at = self.loopDue[loop]
            if not at or FakeNet.clock >= at.due then
                self.loopRuns = self.loopRuns + 1 -- the mod's Lua on UE4SS's async thread
                self.inAsync = true
                done = loop()
                self.inAsync = false
                assert(type(done) == "boolean", "a LoopAsync callback returns a boolean")
                if at then at.due = FakeNet.clock + at.every end
            end
            if not done then self.loops[#self.loops + 1] = loop end
        end
        local queue = self.queue
        self.queue = {}
        for _, fn in ipairs(queue) do fn() end
    end

    function client:command(line)
        local words = {}
        for w in line:gmatch("%S+") do words[#words + 1] = w end
        local name_ = table.remove(words, 1)
        local out = {}
        local ar = { Log = function(_, text) out[#out + 1] = text; self.replies[#self.replies + 1] = text end }
        local handler = assert(self.commands[name_], "no command " .. tostring(name_))
        assert(handler(line, words, ar) == true, "handlers must return true")
        return table.concat(out, "\n")
    end

    function client:moveTo(map)
        -- a level change: the old world goes away with everything in it, and the map load's garbage
        -- collection frees all of it (touching any of it afterwards crashes the real game)
        local old = self.world
        for _, a in ipairs(old.actors) do a:K2_DestroyActor() end
        Fake.freeWorld(old) -- the old player controller with it
        self.world = Fake.world(map)
        self.character, self.parts = Builder.character(self.world)
        spawnController()
    end

    function client:logText() return table.concat(self.logs) end
    -- A key pressed while the game has focus: UE4SS runs every callback registered for it.
    function client:press(key)
        for _, fn in ipairs(self.keybinds[key] or {}) do fn() end
    end
    function client:consoleText() return table.concat(self.consoleLines, "\n") end
    -- How many in-game console lines contain `text`.
    function client:said(text)
        local n = 0
        for _, line in ipairs(self.consoleLines) do if line:find(text, 1, true) then n = n + 1 end end
        return n
    end
    function client:settingsText() return self.files[Builder.SETTINGS] or "" end
    return client
end

-- The same player starting the game again: the old game quits (its socket closes), the new one
-- reads the settings the old one saved.
function Builder.relaunch(client, relays, options)
    client.api.SBNet_Disconnect()
    if client.api.quit then client.api.quit() end -- a host's socket closes with the game
    options = options or {}
    options.files = client.files
    options.net = options.net or client.netOptions
    return Builder.client(client.name, relays, client.world.map, options)
end

function Builder.step(clients, ticks)
    for _ = 1, ticks or 1 do
        FakeNet.clock = FakeNet.clock + 16
        for _, c in ipairs(clients) do c:tick() end
    end
end

-- The same as step: every tick renders a frame (1.2.17; kept for the tests written before).
Builder.frames = Builder.step

-- The puppet actor of peer `id` in `client`'s world (via RemotePlayers' internals), or nil.
function Builder.puppetOf(client, id)
    local peer = client.app.remotes._peers[id]
    return peer and peer.puppet
end

return Builder
