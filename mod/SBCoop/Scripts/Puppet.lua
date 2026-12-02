-- One remote player, rebuilt in this world from their Appearance document and driven by their poses.
--
-- Layout of the spawned actor (collision off everywhere, so it never blocks or gets hit):
--   driver 0 (PoseableMeshComponent, root, not drawn)     <- pose track 0 (body skeleton)
--   driver n (PoseableMeshComponent, not drawn)           <- pose track n (hair etc. with own anim)
--   visible parts (SkeletalMeshComponent following a driver via master pose, or StaticMeshComponent
--   attached at the sender's socket). Following parts are real skeletal meshes, so their cloth
--   (dresses, ponytail) is simulated here, from the streamed animation, like the local player's.
local Appearance = require("Appearance")
local ComponentFactory = require("ComponentFactory")
local Quat = require("Quat")
local UObjects = require("UObjects")

local Puppet = {}
Puppet.__index = Puppet

local COMPONENT_SPACE = 1
local LOADS_PER_BUILD = 64 -- synchronous asset loads one appearance may cause

local function short(text)
    text = tostring(text)
    return #text > 120 and (text:sub(1, 117) .. "...") or text
end

local function noBeat() end

local MAX_LISTED = 12

local function listed(names)
    if #names <= MAX_LISTED then return table.concat(names, ", ") end
    return table.concat(names, ", ", 1, MAX_LISTED) .. string.format(" and %d more", #names - MAX_LISTED)
end

-- (1.2.28) The bone names of a skeletal mesh asset, by its asset path: { names = { [i + 1] = bone i }, index = name ->
-- bone }. A loaded mesh's reference skeleton never changes (and a path names the same mesh again after a reload), so a
-- rebuild (a new look, a level change, another copy in the same outfit) compares and remaps from these strings
-- instead of a GetBoneName or GetBoneIndex call per bone (~300 on the body; hitch audit item 13). Plain strings only:
-- no engine object or FName is kept. Shared by every puppet; cleared when full.
local MAX_BONE_LISTS = 64
local boneLists, boneListCount = {}, 0
-- UObjects:peerName's limit: a longer name, "", or "None" is None there and matches no bone; left to the engine
local MAX_PEER_NAME = UObjects.MAX_PATH

-- deps.beat (optional): the freeze recorder's breadcrumb, a constant text before each engine call
---@param deps { objects: table, native: table, locator: table, factory: table, log: table, config: table, beat: fun(step: string)|nil }
function Puppet.new(peerId, name, deps)
    return setmetatable({
        id = peerId,
        name = name,
        _deps = deps,
        _beat = deps.beat or noBeat,
        _actor = nil,
        _held = nil,    -- the actor, held (UObjects:hold): alive() checks it is still the same live one
        _doc = nil,
        _drivers = {},  -- track -> { component, address, numBones, rootBone }
        _parts = {},    -- component index -> component
        _snaps = {},     -- recent root transforms { t, location, rotation, scale }, oldest first
        _shown = nil,    -- last transform applied to the actor
        _interval = 50,  -- measured time between pose messages (ms)
        _jitter = 10,    -- how much that time varies (ms, a running mean of the difference)
        _delay = 60,     -- how far behind the copy is drawn, root and skeleton alike (ms; 1.2.22)
        _lastArrival = nil,
        _lastSeq = nil,
        _hidden = false, -- the whole actor hidden (SetActorHiddenInGame): your cutscene or theirs
        _away = false,   -- their last pose said they are in a cutscene
    }, Puppet)
end

-- Whether the puppet's actor still exists. It is held (UObjects:hold) and its print read again first: a level
-- change frees it with its world, and a freed actor is never touched again (the 1.2.9 main-menu crash). Its
-- drivers and parts are its own components: they live and go with it.
-- The component of part `index` (the appearance's order), else the body skeleton, else nil (1.2.24: a sound plays on it).
function Puppet:partFor(index)
    local part = self._parts[index]
    if UObjects.valid(part) then return part end
    local body = self._drivers[0] and self._drivers[0].component
    return UObjects.valid(body) and body or nil
end

function Puppet:alive()
    return self._deps.objects:live(self._held) ~= nil
end

function Puppet:document()
    return self._doc
end

local function rotatorOf(q) return Quat.toRotator(q) end

-- Spawns the actor and builds every part. Returns true when at least the body skeleton exists;
-- on any failure nothing is left behind.
function Puppet:build(world, doc, transform, fallbackBodyMesh)
    self._steps, self._lapAt = {}, os.clock()
    local ok, built = pcall(self._build, self, world, doc, transform, fallbackBodyMesh)
    self._lastSteps, self._steps = self._steps, nil
    if ok and built then return true end
    if not ok then
        self._deps.log:warnOnce("build:" .. tostring(self.id), "%s: could not build their puppet: %s", self.name, short(built))
    end
    self:destroy()
    return false
end

-- (1.2.28) Where a build's time goes (hitch audit item 0), for the "copy built in N ms" line: measurement only, no
-- engine call, nothing else changes. During a build each lap adds the time since the previous lap to `label`, so every
-- moment of the build counts once, on one step. Outside a build (update) it does nothing.
function Puppet:_lap(label)
    local steps = self._steps
    if not steps then return end
    local now = os.clock()
    steps[label] = (steps[label] or 0) + (now - self._lapAt)
    self._lapAt = now
end

-- The build's slowest `n` steps as "slowest: LoadAsset X 120.0 ms, ..." (1.2.28), nil before any build.
function Puppet:slowestSteps(n)
    local list = {}
    for label, seconds in pairs(self._lastSteps or {}) do list[#list + 1] = { label = label, seconds = seconds } end
    if #list == 0 then return nil end
    table.sort(list, function(a, b)
        if a.seconds ~= b.seconds then return a.seconds > b.seconds end
        return a.label < b.label
    end)
    local parts = {}
    for i = 1, math.min(n, #list) do parts[i] = string.format("%s %.1f ms", list[i].label, list[i].seconds * 1000) end
    return "slowest: " .. table.concat(parts, ", ")
end

-- d.objects:asset for a build step (1.2.28: the same call); a synchronous load (the budget went down) is timed on its
-- own as "LoadAsset <name>", the time before it on `label`.
function Puppet:_asset(path, kind, label)
    local budget = self._budget
    local before = budget and budget.left
    self:_lap(label)
    local object = self._deps.objects:asset(path, kind, budget)
    if budget and budget.left ~= before then self:_lap("LoadAsset " .. UObjects.shortName(path)) end
    return object
end

function Puppet:_build(world, doc, transform, fallbackBodyMesh)
    local d = self._deps
    self:destroy()
    self:_lap("destroy old copy")
    self._budget = d.objects:loadBudget(LOADS_PER_BUILD)
    local location = transform and transform.location or { X = 0, Y = 0, Z = 0 }
    local rotation = transform and transform.rotation or { X = 0, Y = 0, Z = 0, W = 1 }
    self._actor = d.factory:spawnActor(world, location, rotatorOf(rotation))
    self._hidden = false -- a new actor is shown
    self._held = d.objects:hold(self._actor)
    self:_lap("spawn")
    if not self._held then
        if self._actor then
            d.log:warnOnce("puppet-unheld", "cannot keep track of a puppet; remote players are not shown")
        end
        ComponentFactory.destroy(self._actor)
        self._actor = nil
        return false
    end
    self._doc = doc

    local trackIds = {}
    for t in pairs(doc.tracks) do trackIds[#trackIds + 1] = t end
    table.sort(trackIds)
    for n, t in ipairs(trackIds) do
        self:_buildDriver(t, doc.tracks[t], n == 1, fallbackBodyMesh)
        self:_lap("drivers")
    end
    if not self._drivers[0] then
        d.log:warnOnce("body:" .. tostring(self.id), "%s: cannot load their body skeleton (%s); is the outfit mod missing here?",
            self.name, short(doc.tracks[0] and doc.tracks[0].mesh or "?"))
        return false
    end
    for i, c in ipairs(doc.components) do
        self:_buildPart(i, c)
        self:_lap("parts")
    end
    self:_applyMaterials(doc, nil)
    self:_lap("materials")
    self:_applyRender(doc, nil)
    self:_lap("render")
    self:_applySections(doc, nil)
    self:_lap("sections")
    self:_applyCloth(doc, nil)
    self:_lap("cloth")
    self:_applyVisibility(doc)
    self:_lap("visibility")
    self:_logBuilt(doc)
    self._snaps, self._shown, self._lastArrival = {}, nil, nil
    self._clothReset = false -- its cloth starts over once the first streamed pose is on (_resetCloth)
    if transform then
        self._shown = transform
        d.factory:move(self._actor, transform.location, rotatorOf(transform.rotation), true)
    end
    self:_lap("place")
    return true
end

function Puppet:_buildDriver(t, track, isRoot, fallbackBodyMesh)
    local d = self._deps
    if not isRoot and not self._drivers[0] then return end -- nothing to attach to without the body
    local mesh = self:_asset(track.mesh, "SkeletalMesh", "drivers")
    local exact = mesh ~= nil
    if not mesh and t == 0 then mesh = fallbackBodyMesh end -- show something even without their outfit
    if not mesh then return end
    local driver = d.factory:add(self._actor, "PoseableMesh", isRoot)
    if not driver then return end
    self._beat("SetSkeletalMesh")
    if not pcall(function() driver:SetSkeletalMesh(mesh, true) end) then return end
    if not isRoot then
        local parent, socket, location, rotation, scale = self:_driverPlace(t)
        d.factory:attach(driver, parent, socket, location, rotation, scale)
    end
    ComponentFactory.hideButKeepUpdating(driver)
    local numBones = select(2, pcall(function() return driver:GetNumBones() end))
    if type(numBones) ~= "number" or numBones <= 0 then return end

    -- The same skeleton: bone i is bone i. Another (a fallback body, or the game's outfit sent for a body the sender
    -- wears from a mod: the stream is that body's bones): match bones by name.
    -- 1.2.28: from the names cached for this mesh asset (the fallback body by its own path); nil: asked one by one
    self:_lap("drivers")
    local known = self:_boneList(driver, exact and track.mesh or UObjects.assetPath(mesh), numBones)
    local remap = nil
    if not exact or numBones ~= #track.bones or not self:_sameBones(driver, track.bones, known) then
        remap = {}
        local unmatched = {}
        for i, boneName in ipairs(track.bones) do
            -- an exact name is bone names' only match (the engine's are unique, case aside); anything else (another
            -- case, a name peerName turns into None) is asked of the engine as before
            local index = known and type(boneName) == "string" and #boneName <= MAX_PEER_NAME and boneName ~= "None"
                and known.index[boneName] or nil
            if index == nil then
                index = select(2, pcall(function() return driver:GetBoneIndex(d.objects:peerName(boneName)) end))
            end
            remap[i] = type(index) == "number" and index or -1
            if remap[i] < 0 then unmatched[#unmatched + 1] = boneName end
        end
        -- their bones this skeleton lacks do not move here (1.2.16: says whether the ponytail chain is among them)
        if #unmatched > 0 then
            local text = string.format("%s: %d of their %d bones (track %d) have no match on %s: %s", self.name,
                #unmatched, #track.bones, t, UObjects.shortName(track.mesh), listed(unmatched))
            if text ~= self._lastUnmatched then
                self._lastUnmatched = text
                d.log:info("%s", text)
            end
        end
    end
    self:_lap("bone names")
    if not d.native:setRemap(self.id, t, remap) then
        d.log:warnOnce("remap:" .. t, "%s: could not map their skeleton (track %d); their pose may look wrong", self.name, t)
    end
    self._drivers[t] = {
        component = driver,
        address = driver:GetAddress(),
        numBones = numBones,
        rootBone = driver:GetBoneName(0),
    }
    self:_lap("drivers")
    d.locator:locate(driver)
    self:_lap("pose array probe")
end

-- (1.2.28) The bone names of `driver`'s mesh (asset `path`, `numBones` bones): from the cache, else read once and
-- kept. Nil when the path is unknown ("": a transient mesh) or a name cannot be read: the caller asks as before.
function Puppet:_boneList(driver, path, numBones)
    if type(path) ~= "string" or path == "" then return nil end
    local cached = boneLists[path]
    if cached and #cached.names == numBones then return cached end
    local names, index = {}, {}
    for i = 0, numBones - 1 do
        local ok, bone = pcall(function() return driver:GetBoneName(i) end)
        if not ok then return nil end
        local name = UObjects.text(bone)
        names[i + 1] = name
        if index[name] == nil then index[name] = i end
    end
    if not cached then
        if boneListCount >= MAX_BONE_LISTS then boneLists, boneListCount = {}, 0 end
        boneListCount = boneListCount + 1
    end
    cached = { names = names, index = index }
    boneLists[path] = cached
    return cached
end

-- Whether the driver's bones are the stream's, in the same order (bone names from the sender's document); from
-- `known` (_boneList, the same text) when there is one.
function Puppet:_sameBones(driver, bones, known)
    if known then
        for i, name in ipairs(bones) do
            if known.names[i] ~= name then return false end
        end
        return true
    end
    for i, name in ipairs(bones) do
        local ok, bone = pcall(function() return driver:GetBoneName(i - 1) end)
        if not ok or UObjects.text(bone) ~= name then return false end
    end
    return true
end

-- Where the skeleton of track `t` hangs: where the sender has the part it streams (the component that follows t
-- with the track's mesh), on the same socket of its parent at the same offset (hair on the head). Its parts follow
-- it there. The parent's skeleton is streamed too, so the socket moves as on the sender. Returns parent component,
-- socket, location, rotation, scale; the body's root without an offset when the parent is a rigid part.
function Puppet:_driverPlace(t)
    local doc, root = self._doc, self._drivers[0].component
    local mesh = doc.tracks[t] and doc.tracks[t].mesh
    for _, c in ipairs(doc.components) do
        if c.kind == "SK" and c.follow == t and c.mesh == mesh then
            local parent, socket, location, rotation, scale = self:_placeOf(c)
            if parent then return parent, socket, location, rotation, scale end
            break
        end
    end
    return root, "", nil, nil, nil
end

-- Where `c` sits on the sender, on this puppet: on its parent's skeleton (parent -1: the body's, AppearanceReader
-- measures from the body then) at the same socket and offset. Nil when the parent is a rigid part or its
-- skeleton is not built (yet).
function Puppet:_placeOf(c)
    local doc = self._doc
    local p = c.parent > 0 and doc.components[c.parent] or nil
    local parent = (c.parent <= 0 and self._drivers[0])
        or (p and p.kind == "SK" and p.follow >= 0 and self._drivers[p.follow]) or nil
    if not parent then return nil end
    return parent.component, c.socket, c.location, c.rotation, c.scale
end

-- The animation blueprint class `c` runs on its own (hair, earrings), when this game should run it on the puppet:
-- the part is not one whose motion is replayed (Config.ReplayedParts) and the class loads here. Else nil.
function Puppet:_ownAnimation(c)
    if c.kind ~= "SK" or not c.animClass then return nil end
    for _, pattern in ipairs(self._deps.config.ReplayedParts or {}) do
        if c.mesh:find(pattern, 1, true) then return nil end
    end
    return self:_asset(c.animClass, "AnimClass", "parts")
end

-- One UE4SS.log line per build that differs from the last: how many parts show, which are hidden or could not be
-- made, and how many skeletons drive them. Asset names only, so the log stays safe to share.
function Puppet:_logBuilt(doc)
    local shown, hidden, missing, skeletons = 0, {}, {}, 0
    for i, c in ipairs(doc.components) do
        if not self._parts[i] then
            missing[#missing + 1] = UObjects.shortName(c.mesh)
        elseif c.visible then
            shown = shown + 1
        else
            hidden[#hidden + 1] = UObjects.shortName(c.mesh)
        end
    end
    for _ in pairs(self._drivers) do skeletons = skeletons + 1 end
    local text = string.format("%s: puppet built: %d parts shown, %d skeletons", self.name, shown, skeletons)
    if #hidden > 0 then text = text .. "; hidden as on their side: " .. listed(hidden) end
    if #missing > 0 then text = text .. "; not built: " .. listed(missing) end
    if text ~= self._lastBuilt then
        self._lastBuilt = text
        self._deps.log:info("%s", text)
    end
end

function Puppet:_buildPart(i, c)
    local d = self._deps
    local mesh = self:_asset(c.mesh, c.kind == "SK" and "SkeletalMesh" or "StaticMesh", "parts")
    if not mesh then
        d.log:warnOnce("mesh:" .. tostring(self.id) .. ":" .. i, "%s wears %s, which this game install does not have",
            self.name, short(c.mesh))
        return
    end
    local part
    if c.kind == "SK" then
        part = d.factory:add(self._actor, "SkeletalMesh", false)
        if not part then return end
        self._beat("SetSkeletalMesh")
        if not pcall(function() part:SetSkeletalMesh(mesh, true) end) then return end
        if c.physics ~= "" then
            local physics = self:_asset(c.physics, "PhysicsAsset", "parts")
            if physics then
                self._beat("SetPhysicsAsset")
                pcall(function() part:SetPhysicsAsset(physics, true) end)
            end
        end
    else
        part = d.factory:add(self._actor, "StaticMesh", false)
        if not part then return end
        self._beat("SetStaticMesh")
        if not pcall(function() part:SetStaticMesh(mesh) end) then return end
    end
    local driver = c.follow >= 0 and self._drivers[c.follow]
    local animClass = self:_ownAnimation(c)
    local parent, socket, location, rotation, scale
    if animClass then parent, socket, location, rotation, scale = self:_placeOf(c) end
    if animClass and parent then
        -- It runs its own animation blueprint here, as on the sender: its physics (hair, earrings) follows this
        -- puppet's own movement instead of replaying the sender's. Placed where the sender has it.
        d.factory:attach(part, parent, socket, location, rotation, scale)
        self._beat("SetAnimClass")
        self:_lap("parts")
        if not pcall(function() part:SetAnimClass(animClass) end) then
            d.log:warnOnce("animclass", "SetAnimClass failed on a puppet part; its motion may freeze")
        end
        self:_lap("SetAnimClass")
    elseif c.kind == "SK" and driver then
        -- Follows a streamed skeleton: same frame as its driver, bones copied by name.
        d.factory:attach(part, driver.component, "", nil, nil, nil)
        self._beat("SetMasterPoseComponent")
        pcall(function() part:SetMasterPoseComponent(driver.component, true) end)
        ComponentFactory.alwaysRefreshBones(part)
    else
        -- Rigid part (static mesh, or a skeletal one with its own small skeleton) on a socket.
        local parent = (c.parent > 0 and self._parts[c.parent]) or self._drivers[0].component
        d.factory:attach(part, parent, c.socket, c.location, c.rotation, c.scale)
    end
    pcall(function() part:SetCastShadow(c.shadow) end)
    self._parts[i] = part
end

local function materialKey(m)
    if not m then return "" end
    local parts = { m.path, tostring(m.dynamic) }
    for _, p in ipairs(m.scalars) do parts[#parts + 1] = p.name .. "=" .. p.value end
    for _, p in ipairs(m.vectors) do parts[#parts + 1] = p.name .. "=" .. p.R .. "," .. p.G .. "," .. p.B .. "," .. p.A end
    for _, p in ipairs(m.textures) do parts[#parts + 1] = p.name .. "=" .. p.path end
    return table.concat(parts, ";")
end

-- Applies the materials of `doc`; with `previous`, only the slots that changed since it.
function Puppet:_applyMaterials(doc, previous)
    local d = self._deps
    for i, c in ipairs(doc.components) do
        local part = self._parts[i]
        local before = previous and previous.components[i] and previous.components[i].materials or {}
        if part then
            for slot, m in pairs(c.materials) do
                local material = (materialKey(m) ~= materialKey(before[slot]) or not previous)
                    and self:_asset(m.path, "Material", "materials")
                if material then
                    if m.dynamic then
                        self._beat("CreateDynamicMaterialInstance")
                        local mid = select(2, pcall(function()
                            return part:CreateDynamicMaterialInstance(slot, material, d.objects:name("None"))
                        end))
                        if UObjects.valid(mid) then
                            self._beat("material parameters")
                            for _, p in ipairs(m.scalars) do
                                pcall(function() mid:SetScalarParameterValue(d.objects:peerName(p.name), p.value) end)
                            end
                            for _, p in ipairs(m.vectors) do
                                pcall(function()
                                    mid:SetVectorParameterValue(d.objects:peerName(p.name), { R = p.R, G = p.G, B = p.B, A = p.A })
                                end)
                            end
                            for _, p in ipairs(m.textures) do
                                local texture = self:_asset(p.path, "Texture", "materials")
                                if texture then
                                    pcall(function() mid:SetTextureParameterValue(d.objects:peerName(p.name), texture) end)
                                end
                            end
                        end
                    else
                        self._beat("SetMaterial")
                        local current = select(2, pcall(function() return part:GetMaterial(slot) end))
                        if UObjects.assetPath(current) ~= m.path then
                            pcall(function() part:SetMaterial(slot, material) end)
                        end
                    end
                end
            end
        end
    end
end

-- Lights each part as the sender's is lit: the same lighting channels (a game can light its heroine with a channel
-- of her own, so a part without it looks darker), custom depth and stencil. With `previous`, only what changed;
-- a part that has none of it (a 1.2.4 sender) keeps the engine default.
function Puppet:_applyRender(doc, previous)
    for i, c in ipairs(doc.components) do
        local part = self._parts[i]
        local r = Appearance.renderOf(c)
        local before = previous and previous.components[i] and Appearance.renderOf(previous.components[i])
        if part and not (before and Appearance.sameRender(r, before))
            and not (not before and Appearance.sameRender(r, Appearance.DEFAULT_RENDER)) then
            self._beat("lighting channels")
            local ok = pcall(function() part:SetLightingChannels(r.channels[1], r.channels[2], r.channels[3]) end)
            ok = pcall(function() part:SetRenderCustomDepth(r.customDepth) end) and ok
            ok = pcall(function() part:SetCustomDepthStencilValue(r.stencil) end) and ok
            if not ok then
                self._deps.log:warnOnce("render", "could not copy a part's lighting channels or custom depth; it may look darker")
            end
        end
    end
end

local function sectionSet(c)
    local set = {}
    for _, slot in ipairs(c and c.hiddenSections or {}) do set[slot] = true end
    return set
end

-- Hides the material sections the sender hides (ShowMaterialSection at LOD 0, as outfit mods do it to show one
-- variant of a piece). With `previous`, hides the newly hidden ones and shows again the ones shown again.
function Puppet:_applySections(doc, previous)
    for i, c in ipairs(doc.components) do
        local part = self._parts[i]
        if part and c.kind == "SK" then
            local now, before = sectionSet(c), sectionSet(previous and previous.components[i])
            for slot in pairs(now) do
                if not before[slot] then
                    self._beat("ShowMaterialSection")
                    pcall(function() part:ShowMaterialSection(slot, 0, false, 0) end)
                end
            end
            for slot in pairs(before) do
                if not now[slot] then
                    self._beat("ShowMaterialSection")
                    pcall(function() part:ShowMaterialSection(slot, 0, true, 0) end)
                end
            end
        end
    end
end

-- Switches cloth simulation off on the parts where the sender has it off (bDisableClothSimulation): a mesh can
-- carry cloth data the game does not use, and a fresh component would simulate it on top of the streamed bones.
function Puppet:_applyCloth(doc, previous)
    for i, c in ipairs(doc.components) do
        local part = self._parts[i]
        local off = c.clothOff == true
        local before = previous and previous.components[i] and previous.components[i].clothOff == true or false
        if part and c.kind == "SK" and off ~= before then
            self._beat("cloth simulation")
            pcall(function() part.bDisableClothSimulation = off end)
        end
    end
end

function Puppet:_applyVisibility(doc)
    self._beat("visibility")
    for i, c in ipairs(doc.components) do
        local part = self._parts[i]
        if part then ComponentFactory.setVisible(part, c.visible) end
    end
end

-- Applies a new document. Returns false when the parts changed and the puppet must be rebuilt.
function Puppet:update(doc)
    if not self:alive() or not Appearance.sameStructure(self._doc, doc) then return false end
    local previous = self._doc
    self._doc = doc
    self._budget = self._deps.objects:loadBudget(LOADS_PER_BUILD)
    self:_applyMaterials(doc, previous)
    self:_applyRender(doc, previous)
    self:_applySections(doc, previous)
    self:_applyCloth(doc, previous)
    self:_applyPlaces(doc, previous)
    self:_applyVisibility(doc)
    return true
end

local function placeKey(c)
    local function v(t, a, b, cc) return t and string.format("%.2f,%.2f,%.2f", t[a] or 0, t[b] or 0, t[cc] or 0) or "-" end
    -- a part's rotation is a rotator (Appearance: Pitch, Yaw, Roll)
    return table.concat({ tostring(c.socket), v(c.location, "X", "Y", "Z"), v(c.rotation, "Pitch", "Yaw", "Roll"),
        v(c.scale, "X", "Y", "Z") }, "|")
end

-- 1.2.26: a part whose socket or offset changed (a sword drawn or sheathed) is moved there on this copy, as a fresh
-- build would place it (Puppet:_buildPart): the skeleton it is streamed on, and the part itself when it runs its own
-- animation or is rigid (a part that follows its streamed skeleton moves with it).
function Puppet:_applyPlaces(doc, previous)
    local d = self._deps
    for i, c in ipairs(doc.components) do
        local was = previous and previous.components[i]
        if was and placeKey(was) ~= placeKey(c) then
            local streamed = c.kind == "SK" and c.follow > 0 and self._drivers[c.follow]
                and doc.tracks[c.follow] and doc.tracks[c.follow].mesh == c.mesh
            if streamed then
                local parent, socket, location, rotation, scale = self:_driverPlace(c.follow)
                d.factory:attach(self._drivers[c.follow].component, parent, socket, location, rotation, scale)
            end
            local part = self._parts[i]
            if part then
                local animClass = self:_ownAnimation(c)
                local parent, socket, location, rotation, scale
                if animClass then parent, socket, location, rotation, scale = self:_placeOf(c) end
                if animClass and parent then
                    d.factory:attach(part, parent, socket, location, rotation, scale)
                elseif not (c.kind == "SK" and c.follow >= 0 and self._drivers[c.follow]) then
                    local rigidParent = (c.parent > 0 and self._parts[c.parent]) or self._drivers[0].component
                    d.factory:attach(part, rigidParent, c.socket, c.location, c.rotation, c.scale)
                end
            end
        end
    end
end

-- A decoded pose message (PoseMessage.decode) arrived at `now` (ms). Tracks are decoded natively
-- by RemotePlayers; here only the root transform is buffered.
local MAX_SNAPS = 16 -- over 250 ms at 60 a second: more than the longest delay
-- 1.2.22: the copy is drawn a delay behind on ONE timeline for its root (here) and its skeleton (the DLL keeps the
-- poses with their arrival times: SBPose_ApplyDelayed). The delay covers the send interval plus the network's jitter,
-- so a late packet never freezes the copy and then jumps it (what made quick turns look like snaps), and every frame of
-- a turn or a sword swing shows. Before, the root was drawn one interval behind (about 16 ms: any jitter stalled it) and
-- the skeleton chased the newest pose on its own clock.
Puppet.DELAY_MIN_MS = 50
Puppet.DELAY_MAX_MS = 150

function Puppet:onPose(msg, now)
    if self._lastSeq and msg.seq <= self._lastSeq and self._lastSeq - msg.seq < 1000000 then return end
    self._lastSeq = msg.seq
    local away = msg.cutscene == true
    if away ~= self._away then
        -- into or out of their cutscene: a new path starts here (no glide from where they were before it)
        self._away = away
        self._snaps, self._lastArrival = {}, nil
    end
    if self._lastArrival and not away then -- their cutscene's slow heartbeat says nothing of their send rate
        local since = now - self._lastArrival
        if since > 0 then
            self._interval = math.min(250, math.max(15, self._interval * 0.8 + math.min(300, since) * 0.2))
            self._jitter = self._jitter * 0.9 + math.min(200, math.abs(since - self._interval)) * 0.1
            self._delay = math.min(Puppet.DELAY_MAX_MS,
                math.max(Puppet.DELAY_MIN_MS, self._interval + 2.5 * self._jitter + 10))
        end
    end
    self._lastArrival = now
    local snaps = self._snaps
    local last = snaps[#snaps]
    if last and not away and now - last.t > 1.5 * self._interval then
        -- a gap (nothing sent while still): the last transform held until one interval before this one, so the copy
        -- moves only over that interval, not slowly across the whole gap (review wf_67b98c6b-ac9)
        snaps[#snaps + 1] = { t = now - self._interval, location = last.location, rotation = last.rotation, scale = last.scale }
    end
    snaps[#snaps + 1] = { t = now, location = msg.location, rotation = Quat.normalize(msg.rotation), scale = msg.scale }
    while #snaps > MAX_SNAPS do table.remove(snaps, 1) end
end

-- The root transform to show at `now`: snapshots are rendered _delay ms in the past (the skeleton the same: one
-- timeline), so there is (almost) always a pair to blend between. Returns transform, teleport.
function Puppet:_sample(now)
    local snaps = self._snaps
    if #snaps == 0 then return nil end
    local renderAt = now - self._delay
    if renderAt <= snaps[1].t then return snaps[1], false end
    for i = #snaps - 1, 1, -1 do
        local a, b = snaps[i], snaps[i + 1]
        if renderAt >= a.t then
            if renderAt >= b.t or b.t <= a.t then return b, false end
            if Quat.distance(a.location, b.location) > self._deps.config.TeleportDistance then return b, true end
            local alpha = (renderAt - a.t) / (b.t - a.t)
            return {
                location = Quat.lerpVector(a.location, b.location, alpha),
                rotation = Quat.nlerp(a.rotation, b.rotation, alpha),
                scale = b.scale,
            }, false
        end
    end
    return snaps[#snaps], false
end

local function changed(a, b)
    if not a then return true end
    if Quat.distance(a.location, b.location) > 0.01 then return true end
    local dot = a.rotation.X * b.rotation.X + a.rotation.Y * b.rotation.Y + a.rotation.Z * b.rotation.Z + a.rotation.W * b.rotation.W
    return math.abs(dot) < 0.9999999
end

-- Whether their last pose said they are in one of the game's cutscenes (they are hidden here until it ends).
function Puppet:away() return self._away end

function Puppet:hidden() return self._hidden end

-- Hides or shows the whole puppet (SetActorHiddenInGame), only when that changes. Shown again where they are now
-- (moved and posed first, at `now`), each part as their document says.
function Puppet:setHidden(on, now)
    on = on == true
    if self._hidden == on then return end
    local actor = self._deps.objects:live(self._held)
    if not actor then return end
    if not on and now then
        self._hidden = false
        self._clothReset = false -- shown again where they are now (1.2.24: after off screen too): cloth starts over
        self:tick(now)
    end
    self._beat("hide puppet")
    if ComponentFactory.setActorHidden(actor, on) then
        self._hidden = on
        if not on and self._doc then self:_applyVisibility(self._doc) end
    else
        self._hidden = not on -- as it was: tried again at the next tick
        self._deps.log:warnOnce("puppet-hide:" .. tostring(self.id), "%s: cannot %s their puppet", self.name,
            on and "hide" or "show")
    end
end

-- Per-frame: move the root along the buffered path and write the streamed bone poses (not while hidden).
function Puppet:tick(now)
    if not self:alive() then return end
    local d = self._deps
    local shown, teleport = self:_sample(now)
    if shown and changed(self._shown, shown) then
        if self._shown and Quat.distance(self._shown.location, shown.location) > d.config.TeleportDistance then teleport = true end
        d.factory:move(self._actor, shown.location, rotatorOf(shown.rotation), teleport)
        self._shown = shown
    end
    -- hidden (off screen, your cutscene, a shared seat): the copy still follows its player, so their sounds come from
    -- where they are (review wf_387d20ee-835); its bones wait until it shows again
    if self._hidden then return end
    local offset = d.locator:offset()
    if not offset then return end
    local applied = false
    for t, driver in pairs(self._drivers) do
        self._beat("pose apply")
        local ok, root = d.native:applyDelayed(self.id, t, driver.address, offset, driver.numBones, self._delay)
        if ok then
            -- Re-setting bone 0 to where it already is marks the pose dirty so the engine refreshes it.
            self._beat("SetBoneLocationByName")
            pcall(function() driver.component:SetBoneLocationByName(driver.rootBone, root, COMPONENT_SPACE) end)
            applied = true
        end
    end
    if applied and not self._clothReset then self:_resetCloth() end
end

-- Once a new puppet has its first streamed pose: its cloth starts over from there. The engine made each part's cloth
-- from the mesh's reference pose when the part was set up, and the first pose moves every anchor at once, which threw
-- the cloth (a ponytail "up in the air before settling"; 1.2.16, investigation wf_ce242bd0-007).
function Puppet:_resetCloth()
    self._clothReset = true
    for i, c in ipairs(self._doc and self._doc.components or {}) do
        local part = self._parts[i]
        if part and c.kind == "SK" and c.follow and c.follow >= 0 then
            self._beat("ForceClothNextUpdateTeleportAndReset")
            pcall(function() part:ForceClothNextUpdateTeleportAndReset() end)
        end
    end
end

-- Destroys the actor if it still exists (a freed one is let go of untouched).
function Puppet:destroy()
    local actor = self._deps.objects:live(self._held)
    if actor then
        self._beat("destroy actor")
        ComponentFactory.destroy(actor)
    end
    self._actor, self._held = nil, nil
    self._drivers, self._parts = {}, {}
end

return Puppet
