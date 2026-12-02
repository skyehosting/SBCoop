-- Whether you are in one of the game's cutscenes, read once per tick from your character. From the game's own code
-- (research wf_088f3a3b-1c3): ASBCharacter counts the level sequences that play it in AttachedToLevelSequenceRefCount,
-- and those that leave you control in PlayableWhenLevelSequenceRefCount. A cutscene: the first above 0, the second 0.
-- The game's IsAttachedToLevelSequenceWithoutPlayable() is exactly "the first above 0": it stands in when the counts
-- cannot be read. The FloriaDress338 mod reads the same in the Zion story scene, boss intros and at the camp chair,
-- so resting at a camp may count as one too.
--
-- A cutscene starts at the first tick that says so. It ends once no tick has said so for END_MS (the game attaches
-- your character again a few frames after a cut to the next take), and at once when your character changes or goes
-- (a respawn, a level load, the menu): a count the game left behind cannot keep the others hidden past that.
-- coop_cutscene show (or Config.HideOthersInCutscenes = false) turns it off. coop_dump shows the counts now and their
-- last changes, so a scene that is missed (or a rest that should not count) can be told from them.
--
-- Resting in a chair (1.2.24): the game plays the sit as a level sequence, so it counted as a cutscene and the others
-- disappeared while you rested. Seated is told the way the FloriaDress338 mod tells it: your character runs an
-- interaction (IsRunningInteraction) whose point or origin component belongs to one of the game's chairs
-- (Env_Camp_Chair_C, Env_Chair_01_C .. Env_Chair_08_C). Seated, the sequence is a rest, not a cutscene, unless the
-- camera has left your character (the view target is another actor: a real cutscene playing while you sit).
local UObjects = require("UObjects")

local CutsceneWatch = {}
CutsceneWatch.__index = CutsceneWatch

CutsceneWatch.SETTING = "cutscenes" -- settings.txt: cutscenes=hide | cutscenes=show
CutsceneWatch.END_MS = 500
CutsceneWatch.LONG_MS = 5 * 60 * 1000 -- a cutscene this long is said once in UE4SS.log (a count left behind?)
local HISTORY = 32

---@param deps { settings: table, config: table, log: table, controller: (fun(): any)|nil }
function CutsceneWatch.new(deps)
    return setmetatable({ _d = deps, _active = false, _since = 0, _seenAt = -math.huge, _character = 0, _saidLong = false,
        _reading = nil, _history = {}, _seated = false }, CutsceneWatch)
end

CutsceneWatch.CHAIRS = { ["/Game/GameDesign/Level/ZoneEnv/Env_Camp_Chair.Env_Camp_Chair_C"] = true }
for i = 1, 8 do
    CutsceneWatch.CHAIRS[string.format("/Game/GameDesign/Level/ZoneEnv/Env_Chair_0%d.Env_Chair_0%d_C", i, i)] = true
end

-- Whether `character` sits in one of the game's chairs now (its running interaction belongs to a chair).
function CutsceneWatch.seatedIn(character)
    local ok, running = pcall(function() return character:IsRunningInteraction() end)
    if not ok or running ~= true then return false end
    for _, field in ipairs({ "InteractionPointComponent", "InteractionOriginComponent" }) do
        local c = select(2, pcall(function() return character[field] end))
        local owner = UObjects.valid(c) and select(2, pcall(function() return c:GetOwner() end)) or nil
        local class = UObjects.valid(owner) and select(2, pcall(function() return owner:GetClass() end)) or nil
        if UObjects.valid(class) and CutsceneWatch.CHAIRS[UObjects.assetPath(class)] then return true end
    end
    return false
end

-- Whether the camera has left `character` (the view target is another actor). Nil when it cannot be read.
local function cameraElsewhere(controller, character)
    if not UObjects.valid(controller) then return nil end
    local ok, target = pcall(function() return controller:GetViewTarget() end)
    if not ok or not UObjects.valid(target) then return nil end
    local function at(object)
        local got, a = pcall(function() return object:GetAddress() end)
        return got and type(a) == "number" and a or 0
    end
    return at(target) ~= at(character)
end

local function addressOf(object)
    local ok, a = pcall(function() return object:GetAddress() end)
    return ok and type(a) == "number" and a or 0
end

-- What the character says: in a cutscene (nil: cannot tell), and the two counts (nil where unread).
local function read(character)
    local ok, attached, playable = pcall(function()
        return character.AttachedToLevelSequenceRefCount, character.PlayableWhenLevelSequenceRefCount
    end)
    if ok and type(attached) == "number" then
        if type(playable) ~= "number" then playable = nil end
        return attached > 0 and (playable or 0) <= 0, attached, playable
    end
    local called, yes = pcall(function() return character:IsAttachedToLevelSequenceWithoutPlayable() end)
    if called and type(yes) == "boolean" then return yes, nil, nil end
    return nil, nil, nil
end

function CutsceneWatch:enabled()
    local mode = self._d.settings:get(CutsceneWatch.SETTING)
    if mode == "hide" then return true end
    if mode == "show" then return false end
    return self._d.config.HideOthersInCutscenes ~= false
end

-- coop_cutscene hide | show
function CutsceneWatch:setEnabled(on)
    self._d.settings:set(CutsceneWatch.SETTING, on and "hide" or "show")
    self._d.settings:save()
end

function CutsceneWatch:active() return self._active end

-- Whether you sit in one of the game's chairs now (read at the last update; 1.2.24: the others sharing your seat).
function CutsceneWatch:seated() return self._seated end

-- Whether the game plays a cutscene on you now, whatever coop_cutscene is set to (read at the last update).
function CutsceneWatch:inScene() return self._inScene == true end

-- From the tick, with your character (nil while there is none): whether you are in a cutscene now.
-- `address`: the character's, read once by the tick (1.2.28; nil: read here).
function CutsceneWatch:update(character, now, address)
    if character == nil then
        address = 0
    elseif address == nil then
        address = addressOf(character)
    end
    if address ~= self._character then
        -- another character (or none): what the old one said does not hold the hide
        self._character = address
        self._seenAt = -math.huge
    end
    local inScene = false
    local enabled = self:enabled()
    if not enabled then self._seenAt = -math.huge end -- switched off: the hide ends now
    local said, attached, playable = nil, nil, nil
    self._seated = false
    if address ~= 0 then
        said, attached, playable = read(character)
        -- the chair check only while a sequence plays on you (a sit is one): not one call more per frame (1.2.25)
        if said == true then
            if not self._toldChair then
                self._toldChair = true
                self._d.log:info("first chair check (IsRunningInteraction)")
            end
            self._seated = CutsceneWatch.seatedIn(character)
        end
        if said == true and self._seated then
            -- seated: a rest, unless the camera left you for a real cutscene
            local controller = self._d.controller and self._d.controller()
            if cameraElsewhere(controller, character) ~= true then said = false end
        end
    end
    -- what the game says, whatever coop_cutscene is set to (sound sharing never sends a cutscene's sounds)
    self._inScene = said == true
    if address ~= 0 and enabled then
        self:_note(now, said, attached, playable, self._seated)
        if said == nil then
            self._d.log:warnOnce("cutscene-unreadable",
                "cannot tell when you are in a cutscene: the other players stay shown in cutscenes")
        end
        inScene = said == true
    end
    if inScene then
        self._seenAt = now
        if not self._active then self:_set(true, now) end
    elseif self._active and now - self._seenAt >= CutsceneWatch.END_MS then
        self:_set(false, now)
    end
    if self._active and not self._saidLong and now - self._since >= CutsceneWatch.LONG_MS then
        self._saidLong = true
        self._d.log:info("a cutscene has kept the other players hidden for 5 minutes (is the game stuck in one?); "
            .. "coop_cutscene show turns the hiding off")
    end
    return self._active
end

function CutsceneWatch:_set(on, now)
    self._active = on
    if on then self._since, self._saidLong = now, false end
    self._d.log:info(on and "you are in a cutscene: the other players are hidden until it ends"
        or "cutscene over: the other players are shown again")
end

-- A history line each time what your character says changes (coop_dump).
function CutsceneWatch:_note(now, said, attached, playable, seated)
    local key = tostring(said) .. "/" .. tostring(attached) .. "/" .. tostring(playable) .. "/" .. tostring(seated)
    if key == self._reading then return end
    self._reading = key
    local h = self._history
    h[#h + 1] = string.format("%.1f s: sequences %s, with control %s%s -> %s", now / 1000, tostring(attached or "?"),
        tostring(playable or "?"), seated and ", seated in a chair" or "",
        said == nil and "cannot tell" or (said and "cutscene" or (seated and "resting" or "gameplay")))
    if #h > HISTORY then table.remove(h, 1) end
end

-- Lines for coop_cutscene and coop_dump. With your character and controller, what they say now.
function CutsceneWatch:describe(character, controller)
    local lines = { "  in your cutscenes: " .. (self:enabled()
        and "the other players are hidden (coop_cutscene show: shown)" or "the other players stay shown (coop_cutscene hide: hidden)") }
    lines[#lines + 1] = "  in a cutscene now: " .. (self._active and "yes, the others are hidden" or "no")
    if UObjects.valid(character) then
        local values = {}
        for _, field in ipairs({ "AttachedToLevelSequenceRefCount", "PlayableWhenLevelSequenceRefCount",
            "LookAtTargetLevelSequenceRefCount", "bSequencerAnimMode", "bCharacterHiddenInGame", "bHidden" }) do
            local ok, v = pcall(function() return character[field] end)
            values[#values + 1] = field .. "=" .. ((ok and (type(v) == "number" or type(v) == "boolean")) and tostring(v) or "?")
        end
        local called, yes = pcall(function() return character:IsAttachedToLevelSequenceWithoutPlayable() end)
        values[#values + 1] = "IsAttachedToLevelSequenceWithoutPlayable=" .. (called and tostring(yes) or "?")
        lines[#lines + 1] = "  your character: " .. table.concat(values, " ")
    end
    if UObjects.valid(controller) then
        local ok, target = pcall(function() return controller:GetViewTarget() end)
        local cinematic = select(2, pcall(function() return controller.bCinematicMode end))
        lines[#lines + 1] = string.format("  view target: %s%s; cinematic mode: %s",
            (ok and UObjects.valid(target)) and UObjects.className(target) or "?",
            (ok and UObjects.valid(target) and UObjects.valid(character) and addressOf(target) == addressOf(character))
                and " (your character)" or "", type(cinematic) == "boolean" and tostring(cinematic) or "?")
    end
    if #self._history > 0 then
        lines[#lines + 1] = "  last changes:"
        for _, line in ipairs(self._history) do lines[#lines + 1] = "    " .. line end
    end
    return lines
end

return CutsceneWatch
