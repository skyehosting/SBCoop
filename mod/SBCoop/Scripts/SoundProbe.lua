-- coop_soundprobe [seconds] (1.2.22): finds how Stellar Blade plays Eve's own sounds (sword, voice, parry, footsteps),
-- so that a later version can play them on the other players' copies. Reads only; it plays and changes nothing.
--
-- Why a probe: the game has no Wwise or FMOD; it plays Unreal's own sound through its own classes, and the sounds that
-- follow Eve's moves come from her animations' notifies (SBAnimNotify_CharSESound, SBAnimNotify_FootStep,
-- SBAnimNotifyState_PlaySound, AnimNotify_PlaySound: names read from the game's executable, 2026-11-30). Those run in
-- the game's native animation code, where a Lua hook never sees them; the copy can play the same notifies itself from
-- the same animation, if their sound data can be read. What their properties are called, and which animations Eve
-- runs as montages, is what this writes to Mods/SBCoop/soundprobe.txt:
--   1. every loaded object of those notify classes (up to a few each): its animation and every property with its value;
--   2. the sound components on your character, with their properties;
--   3. for `seconds` (default 30) while you play: each animation montage Eve runs, and the notifies in it with their
--      times (attacks, parries, dodges and jumps are usually montages; walking is not).
local UObjects = require("UObjects")

local SoundProbe = {}
SoundProbe.__index = SoundProbe

SoundProbe.NOTIFY_CLASSES = { "SBAnimNotify_CharSESound", "SBAnimNotify_FootStep", "SBAnimNotifyState_PlaySound",
    "AnimNotify_PlaySound", "SBAnimNotifyCharSE", "SBAnimNotifyFootStep" }
SoundProbe.PER_CLASS = 4      -- objects dumped per notify class
SoundProbe.MAX_PROPS = 60     -- properties dumped per object
SoundProbe.MAX_LINES = 6000
SoundProbe.MAX_MONTAGES = 60  -- distinct montages described in one capture

---@param deps { avatar: table, FindAllOf: function|nil, StaticFindObject: function|nil, open: function, path: string,
---              clock: fun(): number, say: fun(fmt: string, ...), log: table }
function SoundProbe.new(deps)
    return setmetatable({ _d = deps, _active = false }, SoundProbe)
end

local function try(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end

-- A short text for any value a property read gives.
local function show(v, depth)
    depth = depth or 0
    local kind = type(v)
    if v == nil then return "nil" end
    if kind == "number" or kind == "boolean" or kind == "string" then return tostring(v) end
    local full = try(function() return v:GetFullName() end)
    if type(full) == "string" then return full end
    local text = try(function() return v:ToString() end)
    if type(text) == "string" then return '"' .. text .. '"' end
    local n = try(function() return v:GetArrayNum() end)
    if math.type(n) == "integer" then
        if depth > 0 then return "array[" .. n .. "]" end
        local items = {}
        UObjects.each(v, function(e) if #items < 3 then items[#items + 1] = show(e, depth + 1) end end)
        return string.format("array[%d] {%s}", n, table.concat(items, ", "))
    end
    local inner = UObjects.unwrap(v)
    if inner ~= v and depth < 2 then return show(inner, depth + 1) end
    return tostring(v)
end

-- The property names of `object`'s class and its parents (up to MAX_PROPS).
local function propertyNames(object)
    local names, seen = {}, {}
    local class = try(function() return object:GetClass() end)
    for _ = 1, 8 do
        if not UObjects.valid(class) then break end
        pcall(function()
            class:ForEachProperty(function(p)
                local name = try(function() return p:GetFName():ToString() end)
                if type(name) == "string" and not seen[name] and #names < SoundProbe.MAX_PROPS then
                    seen[name] = true
                    names[#names + 1] = name
                end
            end)
        end)
        class = try(function() return class:GetSuperStruct() end)
    end
    return names
end

function SoundProbe:_add(fmt, ...)
    if #self._lines >= SoundProbe.MAX_LINES then
        if not self._truncated then
            self._truncated = true
            self._lines[#self._lines + 1] = "... truncated here (" .. SoundProbe.MAX_LINES .. " lines)"
        end
        return
    end
    local ok, text = pcall(string.format, fmt, ...)
    self._lines[#self._lines + 1] = ok and text or tostring(fmt)
end

function SoundProbe:_dumpObject(object, indent)
    self:_add("%s%s", indent, show(object))
    local names = propertyNames(object)
    if #names == 0 then self:_add("%s  (no properties readable: ForEachProperty gave none)", indent) end
    for _, name in ipairs(names) do
        local ok, value = pcall(function() return object[name] end)
        self:_add("%s  %s = %s", indent, name, ok and show(value) or ("<error: " .. tostring(value) .. ">"))
    end
end

-- coop_soundprobe [seconds]
function SoundProbe:start(seconds)
    local d = self._d
    seconds = math.tointeger(tonumber(seconds)) or 30
    if seconds < 5 or seconds > 300 then return "usage: coop_soundprobe [seconds 5-300]" end
    if self._active then return "the sound probe is already running" end
    local character = d.avatar:character()
    if not character then return "your character is not there (a menu or a loading screen?)" end
    self._lines, self._truncated = { "SBCoop sound probe (reads only)", "" }, false
    self:_add("== 1. the game's sound notify objects loaded now")
    for _, class in ipairs(SoundProbe.NOTIFY_CLASSES) do
        local all = d.FindAllOf and try(function() return d.FindAllOf(class) end)
        local count = type(all) == "table" and #all or 0
        self:_add("%s: %d loaded", class, count)
        for i = 1, math.min(count, SoundProbe.PER_CLASS) do self:_dumpObject(all[i], "  ") end
    end
    self:_add("")
    self:_add("== 2. sound components on your character")
    local componentClass = d.StaticFindObject and try(function() return d.StaticFindObject("/Script/Engine.ActorComponent") end)
    local found = 0
    UObjects.each(componentClass and try(function() return character:K2_GetComponentsByClass(componentClass) end), function(c)
        local name = UObjects.className(c)
        if name:find("Sound") or name:find("Audio") then
            found = found + 1
            self:_dumpObject(c, "  ")
        end
    end)
    if found == 0 then self:_add("  none found") end
    self:_add("")
    self:_add("== 3. montages while you play (%d s): attack, parry, dodge, jump", seconds)
    self._active, self._until, self._started = true, d.clock() + seconds * 1000, d.clock()
    self._montages, self._montageCount, self._current, self._dumped = {}, 0, nil, {}
    return { string.format("sound probe on for %d s: fight, parry, dodge, jump, walk and run now", seconds),
        "it writes Mods/SBCoop/soundprobe.txt when done (reads only: nothing is played or changed)" }
end

function SoundProbe:_describeMontage(montage)
    local notifies = try(function() return montage.Notifies end)
    local n = notifies and try(function() return notifies:GetArrayNum() end) or 0
    self:_add("  notifies: %s", tostring(n))
    local i = 0
    UObjects.each(notifies, function(e)
        i = i + 1
        if i > 40 then return end
        local fields = {}
        for _, f in ipairs({ "NotifyName", "Notify", "NotifyStateClass", "Duration", "TriggerTimeOffset", "LinkValue",
            "SegmentBeginTime", "TrackIndex", "TriggerWeightThreshold" }) do
            local ok, v = pcall(function() return e[f] end)
            if ok and v ~= nil then fields[#fields + 1] = f .. "=" .. show(v, 1) end
        end
        self:_add("    [%d] %s", i, #fields > 0 and table.concat(fields, " ") or ("<unreadable: " .. show(e, 1) .. ">"))
        -- a notify state's event has a null Notify (a wrapper that is not valid, not nil): take its state then
        local notify = try(function() return e.Notify end)
        if not UObjects.valid(notify) then notify = try(function() return e.NotifyStateClass end) end
        local cls = UObjects.className(notify)
        if (cls:find("Sound") or cls:find("SE") or cls:find("Foot")) and not self._dumped[cls] then
            self._dumped[cls] = true -- each class's properties once a capture (the timeline lines show the rest)
            self:_dumpObject(notify, "        ")
        end
    end)
end

-- Every tick while capturing: the montage Eve runs now.
function SoundProbe:tick(now)
    if not self._active then return end
    local d = self._d
    if now >= self._until then return self:_finish() end
    local character = d.avatar:character()
    local mesh = character and try(function() return character.Mesh end)
    local anim = mesh and try(function() return mesh:GetAnimInstance() end)
    local montage = anim and try(function() return anim:GetCurrentActiveMontage() end)
    if not UObjects.valid(montage) then
        self._current = nil
        return
    end
    local path = UObjects.assetPath(montage)
    if path == "" then path = show(montage) end
    local position = try(function() return anim:Montage_GetPosition(montage) end)
    if path ~= self._current then
        self._current = path
        self:_add("%.2f s: %s at %s", (now - self._started) / 1000, path, tostring(position))
        if not self._montages[path] and self._montageCount < SoundProbe.MAX_MONTAGES then
            self._montages[path] = true
            self._montageCount = self._montageCount + 1
            self:_describeMontage(montage)
        end
    end
end

function SoundProbe:_finish()
    local d = self._d
    self._active = false
    self._lines[#self._lines + 1] = "" -- always written, past the cap too
    self._lines[#self._lines + 1] = string.format("done: %d montage(s) seen%s", self._montageCount,
        self._truncated and " (the file was cut at its line cap)" or "")
    local ok, file = pcall(d.open, d.path, "w")
    if not ok or not file then return d.say("sound probe: could not write %s", tostring(d.path:match("[^\\/]*$"))) end
    pcall(function() file:write(table.concat(self._lines, "\n"), "\n") end)
    pcall(function() file:close() end)
    d.log:info("sound probe written (%d lines)", #self._lines)
    d.say("sound probe done: Mods/SBCoop/soundprobe.txt (%d montage(s) seen); send it over", self._montageCount)
end

function SoundProbe:active() return self._active end

return SoundProbe
