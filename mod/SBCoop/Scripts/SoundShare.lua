-- Sound sharing (1.2.24): you hear the other players' footsteps, sword swings, parries and voice grunts from their copy,
-- in 3D with the game's own distance falloff, and they hear yours. Story dialogue is not shared.
--
-- Sending: the DLL's tap (SBSound_*, sound_tap.hpp) notes each sound the game starts on your character, already chosen
-- by the game for your outfit, the ground and the move (footsteps per surface and footwear; swings and voice from Eve's
-- sound set: research of 2026-12-01, .toolkit/plans/sound-sync-research.md). Here each one becomes its asset path, the
-- part and bone it plays on, its volume, pitch and attenuation, and goes out once per tick in one S message. Not while
-- you are in a cutscene, and only sounds from the folders of Eve's moves (ALLOWED): dialogue never leaves.
-- Receiving: each sound is played on the copy's same part and bone (UGameplayStatics.SpawnSoundAttached), with the same
-- attenuation, so it fades with distance like any sound in your world. The mirror (coop_mirror) gets yours.
-- The sound tap installs only on Stellar Blade build 26123051 after its checks (sound_tap.hpp); otherwise nothing is
-- sent and coop_dump says why. Config.ShareSounds = false turns all of it off.
local UObjects = require("UObjects")

local SoundShare = {}
SoundShare.__index = SoundShare

-- The folders of Eve's move sounds (asset paths from the research): footsteps, character sound effects, combat voice,
-- swings and skills. Anything else (story dialogue, music, ambience) is never sent.
SoundShare.ALLOWED = { "/Game/Sound/FootSteps/", "/Game/Sound/Character/", "/Game/Sound/Voice/PC/", "/Game/Sound/Motion/",
    "/Game/Sound/Skill/", "/Game/Sound/SkillActionVo/", "/Game/Sound/SoundAsset/" }
SoundShare.CACHE_EVERY_MS = 1000 -- the loaded sounds are walked again at most this often (FindAllOf walks every object;
                                 -- 1.2.26: a light walk now, addresses only), never for an address a walk did not find
SoundShare.MAX_PATHS = 8192      -- sound paths kept at most (1.2.28: kept across respawns and levels; wiped when full)
SoundShare.MAX_PER_SECOND = 40   -- sounds played per player per second at most
SoundShare.MAX_LINE = 300
SoundShare.SOCKETS = { "FX_Foot_L", "FX_Foot_R", "FX_Body", "FX_Head", "FX_Hand_L", "FX_Hand_R", "FX_Weapon" }
local NO_SOCKET = "-"

---@param deps { net: table, avatar: table, broadcast: table, remotes: table, objects: table, cutscene: table|nil,
---              FindAllOf: function|nil, StaticFindObject: function|nil, statics: fun(): any, config: table, log: table,
---              send: fun(text: string): boolean, online: fun(): boolean,
---              objectPrint: (fun(address: integer): string|nil)|nil }
--- deps.perf (1.3.0, PerfLog, optional): a walk of the loaded sounds is noted in the frame it happens (coop_perflog)
--- deps.objectPrint (1.2.28, PoseLink:objectPrint): an object's print, which keeps a known sound path past a respawn or
--- a level change while the object at its address is still the same; without it every path is forgotten then (1.2.27)
function SoundShare.new(deps)
    return setmetatable({ _d = deps, _installTried = false, _installed = false, _why = "not started",
        _paths = {}, _pathCount = 0, _epoch = 0, _printing = false, _placed = false,
        _pathsAt = -math.huge, _sockets = {}, _socketNames = 0, _mineKey = "", _mineParts = {},
        _sent = 0, _kept = 0, _blocked = 0, _unknown = 0, _played = 0, _playFailed = 0, _received = 0,
        _blockedExamples = {}, _budget = {}, _missing = {}, _missingCount = 0, _failedAssets = {} }, SoundShare)
end

function SoundShare:enabled() return self._d.config.ShareSounds ~= false end

local REFUSALS = { [1] = "not Stellar Blade build 26123051", [2] = "the sound function's table slots differ",
    [3] = "the sound function's code differs", [4] = "the audio component class differs",
    [5] = "the table could not be made writable" }

-- Installs the tap once (the default AudioComponent object names the class's own table, which the DLL checks).
function SoundShare:_install()
    if self._installTried then return self._installed end
    self._installTried = true
    local d = self._d
    local cdo = d.StaticFindObject and select(2, pcall(d.StaticFindObject, "/Script/Engine.Default__AudioComponent"))
    local address = UObjects.valid(cdo) and select(2, pcall(function() return cdo:GetAddress() end)) or nil
    if math.type(address) ~= "integer" then
        self._why = "the default AudioComponent object was not found"
    else
        local ok, refusal = d.net:soundInstall(address)
        self._installed = ok == true
        self._why = self._installed and "on" or (REFUSALS[refusal] or ("refused (" .. tostring(refusal) .. ")"))
    end
    d.log:info("sound sharing: %s", self._installed and "your character's sounds are shared" or ("off: " .. self._why))
    return self._installed
end

-- Whether the list `a` holds the same values as `b`, in the same order.
local function sameList(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do
        if a[i] ~= b[i] then return false end
    end
    return true
end

-- The addresses that are you (your character and each part, in the appearance's order), for the DLL's filter.
-- `address`: your character's, from the tick (nil: asked of the character here). 1.2.28 (hitch audit, item 17): the
-- list, the part index and the key are made again only when the character or the parts changed, not every tick.
function SoundShare:_refreshMine(character, address)
    local parts = self._d.broadcast:partAddresses()
    if address == nil then address = select(2, pcall(function() return character:GetAddress() end)) or 0 end
    if self._mineIndexed and address == self._mineChar and sameList(parts, self._mineParts) then return end
    self._mineIndexed, self._mineChar = true, address
    local list, kept = { tostring(address) }, {}
    self._partIndex = {}
    for i, a in ipairs(parts) do
        list[#list + 1] = tostring(a)
        kept[i] = a
        self._partIndex[a] = i
    end
    self._mineParts = kept -- a copy: the broadcast's own list is never relied on to stay as it is
    local key = table.concat(list, ",")
    if key ~= self._mineKey then
        self._mineKey = key
        self._d.net:soundSetMine(key)
    end
end

-- 1.2.28 (hitch audit, item 7): a new level or another character starts a new epoch. With the DLL's object print, the
-- known paths are kept and each is checked by its print once in the new epoch (_pathOf); only what the walk did not
-- find is forgotten (it may be loaded now). An outfit change (other parts) keeps everything: parts never decide which
-- sound sits at an address. Without the print (an older DLL), everything is forgotten as in 1.2.27.
function SoundShare:_place()
    local level = self._d.broadcast:level()
    local newEpoch = not self._placed or level ~= self._placeLevel or self._mineChar ~= self._placeChar
    local newParts = self._mineKey ~= self._placeMine
    self._placed, self._placeLevel, self._placeChar, self._placeMine = true, level, self._mineChar, self._mineKey
    if self._printing then
        if not newEpoch then
            -- other parts: the paths stay, but what the walk did not find is looked for again, as in 1.2.27 (review)
            if newParts then self._missing, self._missingCount = {}, 0 end
            return
        end
        self._epoch = self._epoch + 1
    elseif newEpoch or newParts then
        -- another level or character: addresses are reused for other objects; nothing old is trusted
        self._paths, self._pathCount = {}, 0
    else
        return
    end
    self._missing, self._missingCount = {}, 0
end

-- Keeps the path found for `address`, with its print when the DLL reads one (the cap is applied before a walk, by
-- _resolve, so a walk never drops what it just found).
function SoundShare:_remember(address, path)
    local print = self._d.objectPrint and self._d.objectPrint(address) or nil
    if type(print) == "string" then self._printing = true end
    if not self._paths[address] then self._pathCount = self._pathCount + 1 end
    self._paths[address] = { path = path, print = print, epoch = self._epoch }
end

-- The asset path of the loaded sound or attenuation object at `address`, once _resolve found it (nil: not yet).
-- 1.2.28: a path kept from an earlier epoch is used only while the object there has the same print (the same class,
-- name and outer: the same asset); otherwise it is forgotten and the address looked up again.
function SoundShare:_pathOf(address)
    if address == 0 then return nil end
    local known = self._paths[address]
    if not known then return nil end
    if known.epoch ~= self._epoch then
        local print = type(known.print) == "string" and self._d.objectPrint and self._d.objectPrint(address) or nil
        if print == nil or print ~= known.print then
            self._paths[address], self._pathCount = nil, self._pathCount - 1
            return nil
        end
        known.epoch = self._epoch
    end
    return known.path
end

-- Looks up the addresses in `addresses` that are neither known nor known missing, in one walk of the loaded sounds and
-- attenuations, at most every CACHE_EVERY_MS. 1.2.26 (stutter audit wis235za0): the walk notes only each object's
-- address; the full name (GetFullName, the costly part: thousands of them in one frame before) is built only for the
-- addresses asked for. An address the walk did not find is not walked for again.
function SoundShare:_resolve(addresses, now)
    local want, count = {}, 0
    for _, a in ipairs(addresses) do
        if a ~= 0 and not want[a] and not self._missing[a] and not self:_pathOf(a) then
            want[a], count = true, count + 1
        end
    end
    if count == 0 or now - self._pathsAt < SoundShare.CACHE_EVERY_MS or not self._d.FindAllOf then return end
    self._pathsAt = now
    -- at most MAX_PATHS kept: when this walk's finds could pass it, all are let go first (never in the middle of the
    -- walk: that dropped what it had just found, review of 1.2.28); the ones still asked for are among `want`
    if self._pathCount + count > SoundShare.MAX_PATHS then
        self._paths, self._pathCount = {}, 0
        for _, a in ipairs(addresses) do
            if a ~= 0 and not want[a] and not self._missing[a] then want[a], count = true, count + 1 end
        end
    end
    for _, class in ipairs({ "SoundCue", "SoundAttenuation" }) do
        local ok, all = pcall(self._d.FindAllOf, class)
        for _, o in ipairs(ok and type(all) == "table" and all or {}) do
            local a = select(2, pcall(function() return o:GetAddress() end))
            if want[a] then
                local p = UObjects.assetPath(o)
                if p ~= "" then
                    self:_remember(a, p)
                    want[a] = false -- found: not a missing one
                end
            end
        end
    end
    if self._d.perf then self._d.perf:note("sound walk") end -- (1.3.0) coop_perflog tags this frame
    for a, missing in pairs(want) do
        if missing and self._missingCount < 4096 then
            self._missing[a] = true
            self._missingCount = self._missingCount + 1
        end
    end
end

-- The name of a socket or bone by its FName comparison index (your bones and the game's FX sockets), or nil.
function SoundShare:_socketName(index)
    if index == 0 then return nil end
    local names = self._d.broadcast:boneNames()
    if self._socketNames ~= #names then
        self._socketNames = #names
        local function add(name)
            local ok, i = pcall(function() return self._d.objects:findIndex(name) end)
            if ok and math.type(i) == "integer" and i ~= 0 then self._sockets[i] = name end
        end
        for _, n in ipairs(names) do add(n) end
        for _, n in ipairs(SoundShare.SOCKETS) do add(n) end
    end
    return self._sockets[index]
end

local function allowed(path)
    for _, prefix in ipairs(SoundShare.ALLOWED) do
        if path:sub(1, #prefix) == prefix then return true end
    end
    return false
end

-- Every tick: the sounds the game started on you since the last, out in one S message (and to your mirror).
-- `address`: your character's, read once by the tick (1.2.28; nil: asked of the character here).
function SoundShare:tick(now, character, cutscene, address)
    local d = self._d
    if not self:enabled() or not character then return end
    local mirror = d.broadcast:mirrorOn()
    if not (mirror or d.online()) then return end
    if not self:_install() then return end
    self:_refreshMine(character, address)
    self:_place()
    local text = d.net:soundTake()
    if text == "" then return end
    -- nobody to hear it (nobody else on your level, no mirror): nothing is looked up
    if not mirror and d.remotes:count() == 0 then return end
    -- nothing of your cutscenes leaves (dialogue among it), whatever coop_cutscene is set to
    if cutscene or (d.cutscene and d.cutscene:inScene()) then return end
    local lines, entries, addresses = {}, {}, {}
    for entry in text:gmatch("[^;]+") do
        local e = { entry:match("^(%d+):(%d+):(%d+):(%d+):(%d+):(%d+):(%d+):([%d%.%-]+):([%d%.%-]+)$") }
        entries[#entries + 1] = e
        if e[1] then
            addresses[#addresses + 1] = math.tointeger(tonumber(e[1])) or 0
            addresses[#addresses + 1] = math.tointeger(tonumber(e[2])) or 0
        end
    end
    self:_resolve(addresses, now)
    for _, e in ipairs(entries) do
        local sound, atten, _, _, parent, sidx, _, vol, pitch = table.unpack(e)
        local path = sound and self:_pathOf(math.tointeger(tonumber(sound)) or 0)
        if not path then
            self._unknown = self._unknown + 1
        elseif not allowed(path) then
            self._blocked = self._blocked + 1
            if #self._blockedExamples < 8 then self._blockedExamples[#self._blockedExamples + 1] = path end
        elseif #lines < 16 then
            local attenPath = self:_pathOf(math.tointeger(tonumber(atten)) or 0) or NO_SOCKET
            local part = self._partIndex[math.tointeger(tonumber(parent)) or 0] or 1
            local socket = self:_socketName(math.tointeger(tonumber(sidx)) or 0) or NO_SOCKET
            lines[#lines + 1] = table.concat({ path, socket, string.format("%.2f", tonumber(vol) or 1),
                string.format("%.2f", tonumber(pitch) or 1), attenPath, tostring(part) }, ",")
            self._kept = self._kept + 1
        end
    end
    if #lines == 0 then return end
    local blob = table.concat(lines, ";")
    if d.online() and d.send(blob) then self._sent = self._sent + #lines end
    if mirror then self:onSound(0, blob, now) end
end

-- A peer's sounds (S message; the mirror's: id 0): each played on their copy.
function SoundShare:onSound(id, blob, now)
    local d = self._d
    if not self:enabled() or type(blob) ~= "string" or #blob > 8192 then return end
    local puppet = d.remotes:puppetOf(id)
    if not puppet or not puppet:alive() or puppet:away() then return end
    -- in your cutscene nobody else is heard, and nothing is loaded
    if d.cutscene and d.cutscene:active() then return end
    local loads = { left = 2 } -- at most two sound assets loaded per message (a moment of frame time each)
    local b = self._budget[id]
    if not b or now - b.since >= 1000 then
        b = { since = now, left = SoundShare.MAX_PER_SECOND }
        self._budget[id] = b
    end
    for entry in blob:gmatch("[^;]+") do
        if b.left <= 0 then break end
        b.left = b.left - 1
        self._received = self._received + 1
        local path, socket, vol, pitch, attenPath, part = entry:match("^([^,]+),([^,]+),([^,]+),([^,]+),([^,]+),(%d+)$")
        if path and allowed(path) then self:_play(puppet, path, socket, tonumber(vol), tonumber(pitch), attenPath,
            math.tointeger(tonumber(part)) or 1, loads) end
    end
end

function SoundShare:_play(puppet, path, socket, vol, pitch, attenPath, part, loads)
    local d = self._d
    local budgetBefore = loads.left
    local sound = not self._failedAssets[path] and d.objects:asset(path, "Sound", loads) or nil
    if not sound then
        -- out of this message's load budget: skipped, tried again next time; a load that failed: never again
        if budgetBefore > 0 then self._failedAssets[path] = true end
        self._playFailed = self._playFailed + 1
        return
    end
    local atten = attenPath ~= NO_SOCKET and not self._failedAssets[attenPath]
        and d.objects:asset(attenPath, "Attenuation", loads) or nil
    if attenPath ~= NO_SOCKET and not atten then self._failedAssets[attenPath] = true end
    local target = puppet:partFor(part)
    if not target then return end
    local statics = d.statics()
    -- a peer's text: looked up, never added to the game's name table (an unknown name attaches at the part's origin)
    local name = d.objects:peerName(socket ~= NO_SOCKET and socket or "None")
    local ok, err = pcall(function()
        return statics:SpawnSoundAttached(sound, target, name, { X = 0, Y = 0, Z = 0 }, { Pitch = 0, Yaw = 0, Roll = 0 },
            0, true, vol or 1.0, pitch or 1.0, 0.0, atten, nil, true)
    end)
    if ok then
        self._played = self._played + 1
    else
        self._playFailed = self._playFailed + 1
        d.log:warnOnce("sound-play", "cannot play a shared sound on a copy: %s", tostring(err))
    end
end

-- coop_dump lines.
function SoundShare:describe()
    local lines = { string.format("sound sharing: %s (%s)", self:enabled() and "on" or "off (Config.ShareSounds)", self._why),
        string.format("  sent %d, sent lines kept %d, not shared (other folders) %d, unknown sound %d",
            self._sent, self._kept, self._blocked, self._unknown),
        string.format("  received %d, played %d, failed %d", self._received, self._played, self._playFailed),
        "  tap: " .. tostring(self._d.net:soundStats()) }
    if #self._blockedExamples > 0 then
        lines[#lines + 1] = "  not shared, e.g.: " .. table.concat(self._blockedExamples, ", ")
    end
    return lines
end

return SoundShare
