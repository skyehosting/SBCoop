-- coop_enemyprobe [seconds] (1.2.27): finds how Stellar Blade marks the enemies fighting you, so that a later version
-- can stream a friend's enemies (research wf_17c20a76-777: the game's executable names IsBattle, bBattleState,
-- GetLockOnTargetCharacter, LockOnCharacter, ...TargetedByEnemy and ActorDead, but not which classes have them, nor
-- whether they are true for an enemy hunting you). Reads only: it calls no function that changes anything and holds
-- no object between ticks. Writes Mods/SBCoop/enemyprobe.txt:
--   1. once per class seen (your character, the characters near you, their controllers): the class and its parents,
--      every function and property whose name speaks of battle, target, lock-on, aggro, death, HP..., and the
--      character's mesh components with their mesh and bone count;
--   2. every half second: whether you are in battle and locked on, and to what;
--   3. every second: each character within RADIUS_M of you, with the values of those fields.
-- (1.3.0) v2, for enemy streaming (spec section 6), still reading only and holding no object between ticks:
--   4. at start and every ACTORS_EVERY_MS: GetAllActorsOfClass(world, Character), the shape of the table its out param
--      comes back in (UE4SS 3.0.1's C++ leaves open whether the elements land in params.OutActors or in params itself)
--      and how long the call took (deps.now, high-res), to settle whether EnemyFinder can scan with it;
--   5. once per enemy class: its body's material slots, each with its Parent chain and the scalar, vector and texture
--      parameters set at every level, and the blend mode where GetBlendMode answers (what a fade of the copies needs);
--   6. every second, for each enemy within MID_RADIUS_M: the scalars of its slots' runtime MIDs, written when they
--      change (to catch the parameter the game moves when an enemy dies and dissolves);
--   7. once per enemy mesh: whether its finished (drawn) pose reads as the game's bones (FinishedPoseLocator:agrees,
--      read only) and its bone count. Not FinishedPoseLocator:prepare: it gives the DLL the skeleton's parents on an
--      encoder track (setParents) and fills the locator's caches, which the live sender uses; nor the DLL's per-bone
--      check, which needs those parents set.
-- 5 and 7 are heavy (hundreds of engine calls for a 150-bone skeleton): at most HEAVY_PER_SCAN of them a scan, the
-- nearest first; the rest wait for a later scan (which finds the character again: nothing is kept).
local UObjects = require("UObjects")
local FinishedPoseLocator = require("FinishedPoseLocator")

local EnemyProbe = {}
EnemyProbe.__index = EnemyProbe

EnemyProbe.RADIUS_M = 30
EnemyProbe.MAX_NEAR = 8          -- characters written per scan, nearest first
EnemyProbe.MAX_MEMBERS = 80      -- matching functions and properties written per class chain
EnemyProbe.MAX_LINES = 6000
EnemyProbe.KEYWORDS = { "battle", "target", "lockon", "lock_on", "aggro", "dead", "death", "die", "hp", "health", "enemy",
    "detect", "threat", "hostile", "focus", "combat", "despawn", "alive", "perception", "blackboard", "team", "faction" }
-- functions read on every character (no arguments, read only), when its class has them
EnemyProbe.READS = { "IsBattle", "IsLockOn", "GetLockOnTargetCharacter", "GetLookAtTargetCharacter", "IsDead", "IsAlive",
    "GetFocusActor" }
-- properties read on every character, when its class has them
EnemyProbe.FIELDS = { "bBattleState", "LockOnCharacter", "pLookAtTargetActor", "pRotationTargetCharacter" }
-- (1.3.0) v2
EnemyProbe.ACTORS_EVERY_MS = 10000 -- GetAllActorsOfClass read this often (and at start)
EnemyProbe.MID_RADIUS_M = 10       -- enemies whose runtime MIDs are watched
EnemyProbe.MAX_SLOTS = 16          -- material slots written per body
EnemyProbe.MAX_CHAIN = 6           -- Parent levels followed per slot
EnemyProbe.MAX_PARAMS = 48         -- parameters written per material level
EnemyProbe.MAX_KEYS = 12           -- keys of GetAllActorsOfClass's out table written
EnemyProbe.HEAVY_PER_SCAN = 1      -- material dumps and finished-pose checks per scan

---@param deps { avatar: table, FindAllOf: function|nil, StaticFindObject: function|nil, open: function, path: string,
---              clock: fun(): number, say: fun(fmt: string, ...), log: table,
---              now: (fun(): number)|nil, statics: (fun(): any)|nil, world: (fun(): any)|nil, objects: table|nil,
---              finished: table|nil }
--- (1.3.0) now: a high-res ms clock to time GetAllActorsOfClass (else clock); statics: Default__GameplayStatics (else
--- found by StaticFindObject); world: the world (else your character's GetWorld()); objects: UObjects (for the
--- Character class; else StaticFindObject); finished: the FinishedPoseLocator, only read (else the check says so).
function EnemyProbe.new(deps)
    return setmetatable({ _d = deps, _active = false }, EnemyProbe)
end

local function try(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end

local function nameOf(object)
    return try(function() return object:GetFName():ToString() end) or "?"
end

local function show(v)
    if v == nil then return "nil" end
    local kind = type(v)
    if kind == "number" or kind == "boolean" or kind == "string" then return tostring(v) end
    if UObjects.valid(v) then
        return UObjects.className(v) .. " " .. nameOf(v)
    end
    local text = try(function() return v:ToString() end)
    if type(text) == "string" then return '"' .. text .. '"' end
    local inner = UObjects.unwrap(v)
    if inner ~= v then return show(inner) end
    return tostring(v)
end

local function matches(name)
    local lower = name:lower()
    for _, k in ipairs(EnemyProbe.KEYWORDS) do
        if lower:find(k, 1, true) then return true end
    end
    return false
end

-- The object's class and its parents: { {class=, name=}, ... }.
local function chain(object)
    local out = {}
    local class = try(function() return object:GetClass() end)
    for _ = 1, 16 do
        if not UObjects.valid(class) then break end
        out[#out + 1] = { class = class, name = nameOf(class) }
        class = try(function() return class:GetSuperStruct() end)
    end
    return out
end

-- name -> true for every function (fn) and property (prop) of the chain.
local function members(classes)
    local fns, props = {}, {}
    for _, c in ipairs(classes) do
        pcall(function() c.class:ForEachFunction(function(f) fns[nameOf(f)] = fns[nameOf(f)] or c.name end) end)
        pcall(function() c.class:ForEachProperty(function(p) props[nameOf(p)] = props[nameOf(p)] or c.name end) end)
    end
    return fns, props
end

function EnemyProbe:_add(fmt, ...)
    if #self._lines >= EnemyProbe.MAX_LINES then
        if not self._truncated then
            self._truncated = true
            self._lines[#self._lines + 1] = "... truncated here (" .. EnemyProbe.MAX_LINES .. " lines)"
        end
        return
    end
    local ok, text = pcall(string.format, fmt, ...)
    self._lines[#self._lines + 1] = ok and text or tostring(fmt)
end

-- Once per class: what it is and which of its functions and properties may tell battle, target and death.
function EnemyProbe:_describeClass(object, label)
    local classes = chain(object)
    local key = classes[1] and classes[1].name or "?"
    if self._classes[key] then return self._classes[key] end
    local fns, props = members(classes)
    local info = { fns = fns, props = props }
    self._classes[key] = info
    local names = {}
    for _, c in ipairs(classes) do names[#names + 1] = c.name end
    self:_add("")
    self:_add("-- class %s (%s): %s", key, label, table.concat(names, " < "))
    local listed = {}
    for name, owner in pairs(fns) do
        if matches(name) then listed[#listed + 1] = string.format("  fn   %s:%s", owner, name) end
    end
    for name, owner in pairs(props) do
        if matches(name) then listed[#listed + 1] = string.format("  prop %s:%s", owner, name) end
    end
    table.sort(listed)
    if next(fns) == nil and next(props) == nil then self:_add("  (ForEachFunction / ForEachProperty gave nothing)") end
    for i = 1, math.min(#listed, EnemyProbe.MAX_MEMBERS) do self:_add("%s", listed[i]) end
    if #listed > EnemyProbe.MAX_MEMBERS then self:_add("  ... %d more", #listed - EnemyProbe.MAX_MEMBERS) end
    self:_meshes(object)
    local controller = fns.GetController and try(function() return object:GetController() end)
    if UObjects.valid(controller) then self:_describeClass(controller, "its controller") end
    return info
end

-- The character's skinned meshes: class, mesh asset, bone count (what streaming its body would send).
function EnemyProbe:_meshes(object)
    local d = self._d
    local class = d.StaticFindObject and try(function() return d.StaticFindObject("/Script/Engine.SkinnedMeshComponent") end)
    if not class then return end
    local n = 0
    UObjects.each(try(function() return object:K2_GetComponentsByClass(class) end), function(c)
        n = n + 1
        if n > 12 then return end
        local mesh = try(function() return c.SkeletalMesh end)
        self:_add("  mesh %s %s: %s, %s bones, visible %s", UObjects.className(c), nameOf(c),
            UObjects.valid(mesh) and UObjects.assetPath(mesh) or "none",
            tostring(try(function() return c:GetNumBones() end)), tostring(try(function() return c:IsVisible() end)))
    end)
    if n == 0 and object.K2_GetComponentsByClass then self:_add("  (no skinned mesh components)") end
end

-- The values of READS and FIELDS that `object`'s class has.
function EnemyProbe:_values(object, info)
    local out = {}
    for _, f in ipairs(EnemyProbe.READS) do
        if info.fns[f] then
            local ok, v = pcall(function() return object[f](object) end)
            out[#out + 1] = f .. "=" .. (ok and show(v) or "<error>")
        end
    end
    for _, f in ipairs(EnemyProbe.FIELDS) do
        if info.props[f] then
            local ok, v = pcall(function() return object[f] end)
            out[#out + 1] = f .. "=" .. (ok and show(v) or "<error>")
        end
    end
    local controller = info.fns.GetController and try(function() return object:GetController() end)
    if UObjects.valid(controller) then
        local cinfo = self:_describeClass(controller, "a controller")
        if cinfo.fns.GetFocusActor then
            out[#out + 1] = "controller focus=" .. show(try(function() return controller:GetFocusActor() end))
        end
    end
    return table.concat(out, " ")
end

local function distanceM(a, b)
    if not (a and b) then return nil end
    local dx, dy, dz = (a.X or 0) - (b.X or 0), (a.Y or 0) - (b.Y or 0), (a.Z or 0) - (b.Z or 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz) / 100
end

local function locationOf(actor)
    return try(function() return actor:K2_GetActorLocation() end)
end

-- ---- (1.3.0) v2 ----------------------------------------------------------------------------------------------------

local CHARACTER_CLASS = "/Script/Engine.Character"

-- A number as short as it reads (0.25, 1, 1e-05).
local function num(v)
    if type(v) ~= "number" then return tostring(v) end
    return string.format("%.6g", v)
end

local function count(v)
    return math.tointeger(tonumber(v) or 0) or 0
end

-- An error's text without the chunk's "path:line: " (a path on the operator's disk stays out of the file).
local function errorText(err)
    return (tostring(err):gsub("^.-:%d+: ", "")):sub(1, 160)
end

-- What a value of GetAllActorsOfClass's out table is: a UObject (with its class), a TArray, or its Lua type.
local function kindOf(v)
    if UObjects.valid(v) then return "UObject " .. UObjects.className(v) end
    if type(v) == "userdata" and try(function() return v.ForEach ~= nil end) then return "TArray" end
    return type(v)
end

local function fullName(object)
    local name = try(function() return object:GetFullName() end)
    return type(name) == "string" and name or show(object)
end

-- ", blend mode N" from GetBlendMode when it answers; else the BlendMode field (a UMaterial's); and what an instance
-- overrides it to (BasePropertyOverrides), when it does.
local function blendMode(m)
    local ok, v = pcall(function() return m:GetBlendMode() end)
    local text
    if ok and v ~= nil then
        text = ", blend mode " .. show(v)
    else
        local field = try(function() return m.BlendMode end)
        text = field ~= nil and (", BlendMode " .. show(field)) or ", GetBlendMode not callable"
    end
    local override = try(function()
        local o = m.BasePropertyOverrides
        return o.bOverride_BlendMode == true and o.BlendMode or nil
    end)
    if override ~= nil then text = text .. " (the instance overrides it: " .. show(override) .. ")" end
    return text
end

-- How the out param of GetAllActorsOfClass came back, and how long the call took: once at start and every
-- ACTORS_EVERY_MS. UE4SS 3.0.1 wants a Lua table for a TArray out param and writes it back after the call; whether
-- the elements land in params.OutActors or in params itself is what this line settles (research wf_be31f1ed-d70).
function EnemyProbe:_actorsOfClass(t, character)
    local d = self._d
    local statics = d.statics and try(d.statics)
        or (d.StaticFindObject and try(function() return d.StaticFindObject("/Script/Engine.Default__GameplayStatics") end))
    if not UObjects.valid(statics) then
        return self:_add("%6.1f s  GetAllActorsOfClass: not called (no GameplayStatics)", t)
    end
    local world = d.world and try(d.world) or try(function() return character:GetWorld() end)
    if not UObjects.valid(world) then return self:_add("%6.1f s  GetAllActorsOfClass: not called (no world)", t) end
    local class = d.objects and try(function() return d.objects:class(CHARACTER_CLASS) end)
        or (d.StaticFindObject and try(function() return d.StaticFindObject(CHARACTER_CLASS) end))
    if not UObjects.valid(class) then
        return self:_add("%6.1f s  GetAllActorsOfClass: not called (no %s)", t, CHARACTER_CLASS)
    end
    local now = d.now or d.clock
    local timer = d.now and "" or " (session clock)"
    local params = {}
    local before = now()
    local ok, err = pcall(function() statics:GetAllActorsOfClass(world, class, params) end)
    local ms = now() - before
    if not ok then
        return self:_add("%6.1f s  GetAllActorsOfClass(world, Character): failed after %.3f ms%s: %s", t, ms, timer,
            errorText(err))
    end
    local keys = {}
    for k, v in pairs(params) do keys[#keys + 1] = tostring(k) .. "=" .. kindOf(v) end
    table.sort(keys)
    local more = #keys > EnemyProbe.MAX_KEYS and string.format(" +%d more", #keys - EnemyProbe.MAX_KEYS) or ""
    local shown = table.concat(keys, " ", 1, math.min(#keys, EnemyProbe.MAX_KEYS))
    local out
    if params.OutActors ~= nil then
        local n, first = 0, nil
        UObjects.each(params.OutActors, function(e)
            n = n + 1
            if n == 1 then first = e end
        end)
        out = string.format("OutActors: %s, %d element(s)%s", kindOf(params.OutActors), n,
            first ~= nil and (", first " .. (UObjects.valid(first) and UObjects.className(first) or kindOf(first))) or "")
    else
        out = string.format("no OutActors (%d element(s) in the table itself)", #params)
    end
    self:_add("%6.1f s  GetAllActorsOfClass(world, Character): %.3f ms%s; out table keys {%s}%s; %s", t, ms, timer,
        shown, more, out)
end

-- The parameters set on one material level (the ones its ScalarParameterValues, VectorParameterValues and
-- TextureParameterValues hold), one line each, at most MAX_PARAMS.
function EnemyProbe:_parameters(level, indent)
    local n = 0
    local function list(field, kind, text)
        UObjects.each(try(function() return level[field] end), function(p)
            n = n + 1
            if n > EnemyProbe.MAX_PARAMS then return end
            local name = UObjects.text(try(function() return p.ParameterInfo.Name end))
            self:_add("%s%s %s = %s", indent, kind, name, text(try(function() return p.ParameterValue end)))
        end)
    end
    list("ScalarParameterValues", "scalar", num)
    list("VectorParameterValues", "vector", function(c)
        return try(function() return string.format("(%s, %s, %s, %s)", num(c.R), num(c.G), num(c.B), num(c.A)) end)
            or show(c)
    end)
    list("TextureParameterValues", "texture", function(texture)
        local path = UObjects.assetPath(texture)
        return path ~= "" and path or show(texture)
    end)
    if n > EnemyProbe.MAX_PARAMS then self:_add("%s... %d more parameter(s)", indent, n - EnemyProbe.MAX_PARAMS) end
end

-- Once per enemy class: each material slot of its body (GetMaterial i), its Parent chain, every level's parameters
-- and blend mode: what a fade of the streamed copies could use, and whether the game's own materials can be made
-- partly transparent at all (an opaque material cannot).
function EnemyProbe:_materials(key, mesh)
    self:_add("")
    if not UObjects.valid(mesh) then return self:_add("-- materials of %s: no body mesh (Mesh)", key) end
    local slots = count(try(function() return mesh:GetNumMaterials() end))
    self:_add("-- materials of %s (%s, %s, %d slot(s))", key, nameOf(mesh), UObjects.className(mesh), slots)
    for i = 0, math.min(slots, EnemyProbe.MAX_SLOTS) - 1 do
        local m = try(function() return mesh:GetMaterial(i) end)
        if not UObjects.valid(m) then
            self:_add("  slot %d: none", i)
        else
            self:_add("  slot %d: %s%s", i, fullName(m), blendMode(m))
            self:_parameters(m, "    ")
            local level = m
            for depth = 1, EnemyProbe.MAX_CHAIN do
                local parent = try(function() return level.Parent end)
                if not UObjects.valid(parent) then break end
                self:_add("    parent %d: %s%s", depth, fullName(parent), blendMode(parent))
                self:_parameters(parent, "      ")
                level = parent
            end
        end
    end
    if slots > EnemyProbe.MAX_SLOTS then self:_add("  ... %d more slot(s)", slots - EnemyProbe.MAX_SLOTS) end
end

-- Every second, for an enemy within MID_RADIUS_M: the scalars set on its slots' runtime MIDs (no asset path: made
-- by the game at runtime), written only when they changed since the last line for that enemy and slot (kept as text
-- by address: no object is kept).
function EnemyProbe:_mids(c, t)
    local mesh = try(function() return c.Mesh end)
    if not UObjects.valid(mesh) then return end
    local address = try(function() return c:GetAddress() end) or 0
    local slots = math.min(count(try(function() return mesh:GetNumMaterials() end)), EnemyProbe.MAX_SLOTS)
    for i = 0, slots - 1 do
        local m = try(function() return mesh:GetMaterial(i) end)
        local class = UObjects.className(m)
        if class:find("MaterialInstance", 1, true) and UObjects.assetPath(m) == "" then
            local values = {}
            UObjects.each(try(function() return m.ScalarParameterValues end), function(p)
                if #values >= EnemyProbe.MAX_PARAMS then return end
                values[#values + 1] = UObjects.text(try(function() return p.ParameterInfo.Name end)) .. "="
                    .. num(try(function() return p.ParameterValue end))
            end)
            local text = #values > 0 and table.concat(values, " ") or "(no scalars set)"
            local key = tostring(address) .. ":" .. i
            if self._mid[key] ~= text then
                self._mid[key] = text
                self:_add("%6.1f s  MID %s slot %d (%s): %s", t, nameOf(c), i, class, text)
            end
        end
    end
end

-- Whether the finished (drawn) pose of an enemy's mesh reads as the game's own bones, read only: the skeleton's
-- parents from the engine (FinishedPoseLocator.parentsOf) and FinishedPoseLocator:agrees, which only reads (the
-- DLL's readFinishedBone and the engine's GetSocketTransform). Not prepare (it sets the parents on an encoder track
-- the live sender uses, and fills the locator's caches) and so not the DLL's per-bone check, which needs them set.
-- Returns 1 when the heavy check ran, else 0; marks `key` done unless it waits for the drawn pose to be found.
function EnemyProbe:_finishedPose(c, mesh, key)
    local finished = self._d.finished
    local bones = count(try(function() return mesh:GetNumBones() end))
    local asset = UObjects.assetPath(try(function() return mesh.SkeletalMesh end))
    local head = string.format("  finished pose %s (%s, %s, %d bones): ", nameOf(mesh), UObjects.className(mesh),
        asset ~= "" and asset or "no mesh asset", bones)
    local function write(text)
        self:_add("")
        self:_add("-- finished pose check of %s %s", UObjects.className(c), nameOf(c))
        self:_add("%s%s", head, text)
    end
    if not finished then
        self._poses[key] = true
        write("not checked: no finished-pose locator (SendDrawnPose is off); bone count and class only")
        return 0
    end
    if not try(function() return finished:offsets() end) then
        if self._poses[key] ~= "waiting" then
            self._poses[key] = "waiting" -- checked once it is found (your own pose, while it is shared, finds it)
            write("not checked: the drawn pose is not found yet (share your pose for a while first)")
        end
        return 0
    end
    self._poses[key] = true
    if bones < 1 then
        write("not checked: no bones")
        return 0
    end
    local okParents, parents = pcall(FinishedPoseLocator.parentsOf, mesh, bones)
    if not okParents or not parents then
        write("does not agree: the skeleton's parents could not be read")
        return 1
    end
    local ok, agreed, why = pcall(finished.agrees, finished, mesh, parents, bones)
    if not ok then
        write("check failed: " .. errorText(agreed))
    elseif agreed then
        write("agrees with the game's bones (the DLL's own per-bone check is not run: it needs the parents set on an "
            .. "encoder track)")
    else
        write("does not agree: " .. tostring(why))
    end
    return 1
end

-- At most `budget` heavy reads for character `c`: its class's materials first, then its mesh's finished pose.
-- Returns how many were used.
function EnemyProbe:_heavy(c, budget)
    if budget <= 0 then return 0 end
    local key = UObjects.className(c)
    local mesh = try(function() return c.Mesh end)
    if not self._materialsDone[key] then
        self._materialsDone[key] = true
        self:_materials(key, mesh)
        return 1
    end
    if not UObjects.valid(mesh) then return 0 end
    local poseKey = UObjects.assetPath(try(function() return mesh.SkeletalMesh end))
    if poseKey == "" then poseKey = key end
    if self._poses[poseKey] == true then return 0 end
    return self:_finishedPose(c, mesh, poseKey)
end

-- coop_enemyprobe [seconds]
function EnemyProbe:start(seconds)
    local d = self._d
    seconds = math.tointeger(tonumber(seconds)) or 30
    if seconds < 5 or seconds > 300 then return "usage: coop_enemyprobe [seconds 5-300]" end
    if self._active then return "the enemy probe is already running" end
    local character = d.avatar:character()
    if not character then return "your character is not there (a menu or a loading screen?)" end
    self._lines, self._truncated, self._classes = { "SBCoop enemy probe (reads only)" }, false, {}
    self._samples, self._near = 0, 0
    -- (1.3.0) v2: classes whose materials were written, meshes whose finished pose was checked ("waiting": for the
    -- drawn pose to be found), and the last MID line per "enemy address:slot" (text only: no object is kept)
    self._materialsDone, self._poses, self._mid = {}, {}, {}
    self:_describeClass(character, "you")
    self:_add("")
    self:_add("== while you play (%d s): you every 0.5 s, characters within %d m every 1 s", seconds, EnemyProbe.RADIUS_M)
    self:_add("== GetAllActorsOfClass at start and every %d s; each enemy class's materials and finished-pose check "
        .. "once; runtime MID scalars of enemies within %d m every 1 s, when they change",
        EnemyProbe.ACTORS_EVERY_MS // 1000, EnemyProbe.MID_RADIUS_M)
    self._active, self._until, self._started = true, d.clock() + seconds * 1000, d.clock()
    self._nextYou, self._nextScan = -math.huge, -math.huge
    self._nextActors = self._started + EnemyProbe.ACTORS_EVERY_MS
    self:_actorsOfClass(0, character)
    return { string.format("enemy probe on for %d s: start a fight now, lock on, take a hit, kill one", seconds),
        "it writes Mods/SBCoop/enemyprobe.txt when done (reads only: nothing is changed)" }
end

function EnemyProbe:tick(now)
    if not self._active then return end
    local d = self._d
    if now >= self._until then return self:_finish() end
    local character = d.avatar:character()
    if not character then return end
    local t = (now - self._started) / 1000
    if now >= self._nextActors then
        self._nextActors = now + EnemyProbe.ACTORS_EVERY_MS
        self:_actorsOfClass(t, character)
    end
    if now >= self._nextYou then
        self._nextYou = now + 500
        local info = self:_describeClass(character, "you")
        self:_add("%6.1f s  you: %s", t, self:_values(character, info))
        local target = info.fns.GetLockOnTargetCharacter and try(function() return character:GetLockOnTargetCharacter() end)
        if UObjects.valid(target) then
            self:_describeClass(target, "your lock-on target")
            self:_add("%6.1f s  lock-on target %s at %.1f m", t, show(target),
                distanceM(locationOf(character), locationOf(target)) or -1)
        end
    end
    if now >= self._nextScan and d.FindAllOf then
        self._nextScan = now + 1000
        self._samples = self._samples + 1
        local here = locationOf(character)
        local myAddress = try(function() return character:GetAddress() end)
        local near = {}
        for _, c in ipairs(try(function() return d.FindAllOf("Character") end) or {}) do
            local m = distanceM(here, locationOf(c))
            if m and m <= EnemyProbe.RADIUS_M and try(function() return c:GetAddress() end) ~= myAddress then
                near[#near + 1] = { c = c, m = m }
            end
        end
        table.sort(near, function(a, b) return a.m < b.m end)
        self:_add("%6.1f s  %d character(s) within %d m", t, #near, EnemyProbe.RADIUS_M)
        local heavy = EnemyProbe.HEAVY_PER_SCAN -- (1.3.0) material dumps and pose checks, nearest first
        for i = 1, math.min(#near, EnemyProbe.MAX_NEAR) do
            local c = near[i].c
            local info = self:_describeClass(c, "near you")
            self._near = self._near + 1
            self:_add("          %s at %.1f m: %s", show(c), near[i].m, self:_values(c, info))
            if near[i].m <= EnemyProbe.MID_RADIUS_M then self:_mids(c, t) end
            heavy = heavy - self:_heavy(c, heavy)
        end
    end
end

function EnemyProbe:_finish()
    local d = self._d
    self._active = false
    local classes = 0
    for _ in pairs(self._classes) do classes = classes + 1 end
    self._lines[#self._lines + 1] = ""
    self._lines[#self._lines + 1] = string.format("done: %d class(es), %d sighting(s) of characters near you%s", classes,
        self._near, self._truncated and " (the file was cut at its line cap)" or "")
    local ok, file = pcall(d.open, d.path, "w")
    if not ok or not file then return d.say("enemy probe: could not write %s", tostring(d.path:match("[^\\/]*$"))) end
    pcall(function() file:write(table.concat(self._lines, "\n"), "\n") end)
    pcall(function() file:close() end)
    d.log:info("enemy probe written (%d lines)", #self._lines)
    d.say("enemy probe done: Mods/SBCoop/enemyprobe.txt (%d class(es), %d sighting(s)); send it over", classes, self._near)
end

function EnemyProbe:active() return self._active end

return EnemyProbe
