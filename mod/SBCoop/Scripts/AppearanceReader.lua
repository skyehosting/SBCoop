-- Reads what the local player looks like into an Appearance document: every mesh component on
-- the character and on actors attached to her (outfit, hair, eyes, earrings, glasses, the sword
-- when it is drawn...), with its mesh, socket, offset, visibility, cloth physics asset and
-- materials, plus the skeletons that are streamed as pose tracks.
--
-- Nothing here is specific to one outfit: it mirrors whatever components the game (or an outfit
-- mod) has put on the character, so new costumes and accessories replicate without code changes.
local Appearance = require("Appearance")
local Quat = require("Quat")
local UObjects = require("UObjects")

local AppearanceReader = {}
AppearanceReader.__index = AppearanceReader

local CLASS_MESH = "/Script/Engine.MeshComponent"
local CLASS_SKINNED = "/Script/Engine.SkinnedMeshComponent"
local CLASS_STATIC = "/Script/Engine.StaticMeshComponent"
local RTS_WORLD = 0
-- The game's own character components by mesh slot (ESBSkelMeshSlot from SB-Win64-Shipping.exe: 0 body, 1 face,
-- 2 hair, 3 ponytail, 4 short ponytail, 5-8 weapons, 9-13 accessories, 14-15 extra): ASBCharacter's
-- GetSBSkeletalMeshComponent(slot), and for what it does not give, the game's component names.
local LAST_MESH_SLOT = 15
local SLOT_NAMES = { CharacterMesh0 = 0, Mesh_Face = 1, SBHair = 2, SBPonytail = 3, SBPonytailShort = 4,
    SBAccSlot1 = 9, SBAccSlot2 = 10, SBAccSlot3 = 11, SBAccSlot4 = 12, SBAccSlot5 = 13 }

local function noBeat() end

-- (1.2.28) What never changes for one live object (its asset path, its class name) is kept for at most this many
-- objects; past it the memory starts over.
local MAX_KNOWN = 4096

---@param beat fun(step: string)|nil  the freeze recorder's breadcrumb before a read (Bootstrap)
function AppearanceReader.new(objects, log, maxTracks, beat)
    return setmetatable({
        _objects = objects,
        _log = log,
        _maxTracks = maxTracks or 4,
        _beat = beat or noBeat,
        _boneNames = {}, -- mesh path -> { names }
        _tracked = {},   -- the parts that had a pose track at the last read: "address|mesh" -> its track (1.2.23)
        _known = {},     -- (1.2.28) object address -> { print, path, class }: plain text only, never the object
        _knownCount = 0,
    }, AppearanceReader)
end

local function call(fn, ...)
    local ok, result = pcall(fn, ...)
    if ok then return result end
    return nil
end

-- (1.2.28) The engine calls of the look check as module-level functions, called as call(fn, object, ...): the same
-- calls inside the same pcall, without a new closure at each one (hundreds per check).
local function getAddress(o) return o:GetAddress() end
local function isA(o, class) return o:IsA(class) end
local function getNumMaterials(c) return c:GetNumMaterials() end
local function getMaterial(c, slot) return c:GetMaterial(slot) end
local function getAttachParent(c) return c:GetAttachParent() end
local function getAttachSocketName(c) return c:GetAttachSocketName() end
local function isVisible(c) return c:IsVisible() end
local function hiddenInGame(c) return c.bHiddenInGame end
local function getOwner(c) return c:GetOwner() end
local function actorHidden(a) return a.bHidden end
local function skeletalMeshOf(c) return c.SkeletalMesh end
local function staticMeshOf(c) return c.StaticMesh end

local function address(object)
    if not UObjects.valid(object) then return 0 end
    return call(getAddress, object) or 0
end

-- Mesh components of the character and of actors attached to it, without duplicates. (1.2.28) Also, by the same
-- index, what was read about each on the way: { address, actor = the actor it was listed from, own = that actor is
-- the character }, so the pass does not ask again.
function AppearanceReader:components(character)
    local out, info, seen = {}, {}, {}
    local meshClass = self._objects:class(CLASS_MESH)
    if not meshClass then return out, info end
    local function addFrom(actor, own)
        local array = call(function() return actor:K2_GetComponentsByClass(meshClass) end)
        UObjects.each(array, function(component)
            local a = address(component)
            if a ~= 0 and not seen[a] and #out < Appearance.MAX_COMPONENTS then
                seen[a] = true
                out[#out + 1] = component
                info[#out] = { address = a, actor = actor, own = own }
            end
        end)
    end
    addFrom(character, true)
    local params = {}
    if call(function() character:GetAttachedActors(params, true) return true end) then
        UObjects.each(params.OutActors, function(actor)
            if UObjects.valid(actor) then addFrom(actor, false) end
        end)
    end
    return out, info
end

-- "SK", "SM" or nil. (1.2.28) `skinned` and `static`: the two classes, looked up once per pass by the caller.
function AppearanceReader:_kind(component, skinned, static)
    if call(isA, component, skinned or self._objects:class(CLASS_SKINNED)) then return "SK" end
    if call(isA, component, static or self._objects:class(CLASS_STATIC)) then return "SM" end
    return nil
end

local function meshOf(component, kind)
    if kind == "SK" then return call(skeletalMeshOf, component) end
    return call(staticMeshOf, component)
end

-- (1.2.28) What never changes while one object lives, kept by its address as plain text and checked against its
-- print each time (SBPose_ObjectPrint: the header bytes UObjects:hold/live check, its class, name and outer among
-- them, so an equal print is the same object with the same full name and class). `known`: its address, when this
-- tick already read it (0: not valid). Nil without prints (no SBCoopNet): then it is read every time, as before.
local function outerOf(print)
    if #print ~= 80 or print:find("[^%x]") then return 0 end -- not a header print (a test's fake): no outer to check
    local a = 0
    for i = 7, 0, -1 do a = (a << 8) | tonumber(print:sub(65 + 2 * i, 66 + 2 * i), 16) end
    return a
end

function AppearanceReader:_entry(object, known)
    local env = self._objects and self._objects._env
    local printOf = env and env.objectPrint
    if not printOf then return nil end
    local a = known or address(object)
    if a == 0 then return false end -- not valid: no path, no class
    local print = printOf(a)
    if type(print) ~= "string" then return nil end
    -- the header names its outer (its package, for an asset) by address only: that outer's own print is kept too, so
    -- a package freed and another put at its address (another folder, same object name) is not taken for the same
    -- one (review of 1.2.28)
    local outer = outerOf(print)
    local outerPrint = outer ~= 0 and printOf(outer) or ""
    if type(outerPrint) ~= "string" then outerPrint = "" end
    local entry = self._known[a]
    if entry and entry.print == print and entry.outer == outerPrint then return entry end
    if not entry then
        if self._knownCount >= MAX_KNOWN then self._known, self._knownCount = {}, 0 end
        self._knownCount = self._knownCount + 1
    end
    entry = { print = print, outer = outerPrint }
    self._known[a] = entry
    return entry
end

-- UObjects.assetPath, read once per live object (1.2.28: GetFullName builds a string each time, the costliest read).
function AppearanceReader:_assetPath(object, known)
    local entry = self:_entry(object, known)
    if entry == false then return "" end
    if not entry then return UObjects.assetPath(object) end
    if entry.path == nil then entry.path = UObjects.assetPath(object) end
    return entry.path
end

-- UObjects.className, read once per live object (1.2.28; the class is in the print).
function AppearanceReader:_className(object, known)
    local entry = self:_entry(object, known)
    if entry == false then return "" end
    if not entry then return UObjects.className(object) end
    if entry.class == nil then entry.class = UObjects.className(object) end
    return entry.class
end

-- A new character (a level change, LocalBroadcast): what was kept by address is let go (1.2.28).
function AppearanceReader:forget()
    self._known, self._knownCount = {}, 0
end

-- How the component is lit and marked: its lighting channels (a light lights only the parts that share one of
-- its channels; a game can light its heroine with her own channel), custom depth and its stencil (post-process
-- effects can pick out such parts). Nil when it cannot be read.
local function renderOf(component)
    local channels = call(function() return component.LightingChannels end)
    if channels == nil then return nil end
    local c0 = call(function() return channels.bChannel0 end)
    local c1 = call(function() return channels.bChannel1 end)
    local c2 = call(function() return channels.bChannel2 end)
    if type(c0) ~= "boolean" or type(c1) ~= "boolean" or type(c2) ~= "boolean" then return nil end
    local stencil = math.tointeger(tonumber(call(function() return component.CustomDepthStencilValue end)))
    return {
        channels = { c0, c1, c2 },
        customDepth = call(function() return component.bRenderCustomDepth end) == true,
        stencil = (stencil and stencil >= 0 and stencil <= 255) and stencil or 0,
    }
end

-- Material sections hidden at LOD 0 (IsMaterialSectionShown): outfit mods hide pieces of one mesh this way, the
-- Floria dress its unworn panel variants for one. Nil when none is hidden or it cannot be read.
-- (1.2.28) `n`: the component's GetNumMaterials, read once per pass by the caller.
local function hiddenSections(component, n)
    local hidden = {}
    for slot = 0, math.min(n, Appearance.MAX_SLOTS) - 1 do
        if call(function() return component:IsMaterialSectionShown(slot, 0) end) == false then hidden[#hidden + 1] = slot end
    end
    return #hidden > 0 and hidden or nil
end

-- Whether the component shows. (1.2.28) `actor` is the actor it was listed from (components()), whose bHidden is read
-- once per pass into `hidden` (actor -> bool): a component K2_GetComponentsByClass(actor) gives is one of that actor's
-- own (AActor::AddOwnedComponent checks GetOwner() == the actor), so it is what GetOwner() gave, asked per component
-- before. Without one, GetOwner() is asked, as before.
local function visible(component, actor, hidden)
    local shown = call(isVisible, component)
    if shown == false then return false end
    if call(hiddenInGame, component) == true then return false end
    if actor == nil then
        local owner = call(getOwner, component)
        if UObjects.valid(owner) and call(actorHidden, owner) == true then return false end
        return true
    end
    local h = hidden[actor]
    if h == nil then
        h = UObjects.valid(actor) and call(actorHidden, actor) == true
        hidden[actor] = h
    end
    return not h
end

-- A cheap fingerprint of the look: changes when a mesh, material, visibility or attachment changes.
-- (1.2.28) Also returns the pass: what it read, for a read() on the same tick (LocalBroadcast:_trackLook keeps it in a
-- local only: it holds engine objects, which must never outlive the tick).
function AppearanceReader:signature(character)
    self._beat("appearance signature")
    local list, info = self:components(character)
    local skinned, static = self._objects:class(CLASS_SKINNED), self._objects:class(CLASS_STATIC)
    local hidden = {}
    local pass = { list = list, info = info, hidden = hidden, parts = {} }
    local parts = {}
    for i, c in ipairs(list) do
        local kind = self:_kind(c, skinned, static)
        if kind then
            local mats, materials = {}, {}
            local n = call(getNumMaterials, c) or 0
            for slot = 0, math.min(n, Appearance.MAX_SLOTS) - 1 do
                local m = call(getMaterial, c, slot)
                local a = address(m)
                mats[#mats + 1] = a
                materials[slot] = { object = m, address = a }
            end
            local mesh = meshOf(c, kind)
            local meshAddress = address(mesh)
            local shown = visible(c, info[i].actor, hidden)
            local parent = call(getAttachParent, c)
            local parentAddress = address(parent)
            local socket = UObjects.text(call(getAttachSocketName, c))
            parts[#parts + 1] = table.concat({
                info[i].address, meshAddress, shown and 1 or 0, parentAddress, socket, table.concat(mats, ","),
            }, ":")
            pass.parts[i] = { kind = kind, mesh = mesh, meshAddress = meshAddress, visible = shown, parent = parent,
                parentAddress = parentAddress, socket = socket, n = n, materials = materials }
        end
    end
    return table.concat(parts, "|"), pass
end

function AppearanceReader:_bones(component, meshPath)
    local cached = self._boneNames[meshPath]
    if cached then return cached end
    local n = call(function() return component:GetNumBones() end) or 0
    if n <= 0 or n > Appearance.MAX_BONES then return nil end
    local names = {}
    for i = 0, n - 1 do
        names[i + 1] = UObjects.text(call(function() return component:GetBoneName(i) end))
    end
    self._boneNames[meshPath] = names
    return names
end

-- (1.2.28) `n`: its GetNumMaterials; `slots`: what the signature of this pass read of each slot ({ object, address }),
-- else each slot is read here.
function AppearanceReader:_materials(component, n, slots)
    local out = {}
    for slot = 0, math.min(n, Appearance.MAX_SLOTS) - 1 do
        local m, a
        if slots then
            m, a = slots[slot].object, slots[slot].address
        else
            m = call(getMaterial, component, slot)
            a = address(m)
        end
        if a ~= 0 then
            local entry = self:_material(m, a)
            if entry then out[slot] = entry end
        end
    end
    return out
end

-- (1.2.28) `known`: m's address, read on this tick.
function AppearanceReader:_material(m, known)
    local path = self:_assetPath(m, known)
    if path ~= "" then return { path = path, dynamic = false, scalars = {}, vectors = {}, textures = {} } end
    -- A runtime material (a MaterialInstanceDynamic, or a material instance an outfit mod made at runtime, under
    -- /Engine/Transient: no other game has it): send its asset parent plus the parameters set on it and on every
    -- runtime instance between them, the nearest one's value winning.
    if not self:_className(m, known):find("MaterialInstance", 1, true) then return nil end
    local entry = { path = "", dynamic = true, scalars = {}, vectors = {}, textures = {} }
    local seen = { scalars = {}, vectors = {}, textures = {} }
    local budget = Appearance.MAX_PARAMS
    local function nameOf(p)
        return UObjects.text(call(function() return p.ParameterInfo.Name end))
    end
    local function keep(kind, name, value)
        if budget <= 0 or name == "" or seen[kind][name] then return end
        seen[kind][name] = true
        budget = budget - 1
        value.name = name
        entry[kind][#entry[kind] + 1] = value
    end
    local level = m
    for _ = 1, 5 do
        UObjects.each(call(function() return level.ScalarParameterValues end), function(p)
            local v = call(function() return p.ParameterValue end)
            if type(v) == "number" then keep("scalars", nameOf(p), { value = v }) end
        end)
        UObjects.each(call(function() return level.VectorParameterValues end), function(p)
            local c = call(function() return p.ParameterValue end)
            local r = c ~= nil and call(function() return { R = c.R, G = c.G, B = c.B, A = c.A } end)
            if r and type(r.R) == "number" then keep("vectors", nameOf(p), r) end
        end)
        UObjects.each(call(function() return level.TextureParameterValues end), function(p)
            local texture = self:_assetPath(call(function() return p.ParameterValue end))
            if texture ~= "" then keep("textures", nameOf(p), { path = texture }) end
        end)
        local parent = call(function() return level.Parent end)
        local parentAddress = address(parent)
        if parentAddress == 0 then return nil end
        entry.path = self:_assetPath(parent, parentAddress)
        if entry.path ~= "" then return entry end
        if not self:_className(parent, parentAddress):find("MaterialInstance", 1, true) then return nil end
        level = parent
    end
    return nil
end

-- { [component address] = mesh slot } for the character's own game components (see SLOT_NAMES).
-- (1.2.28) `info`: components()'s, by the same index as `list` (its addresses are not read again).
function AppearanceReader:_slots(character, list, info)
    local slotOf = {}
    for slot = 0, LAST_MESH_SLOT do
        local c = call(function() return character:GetSBSkeletalMeshComponent(slot) end)
        local a = address(c)
        if a ~= 0 and slotOf[a] == nil then slotOf[a] = slot end
    end
    for i, c in ipairs(list) do
        local a = info[i].address
        if slotOf[a] == nil then
            local slot = SLOT_NAMES[UObjects.text(call(function() return c:GetFName() end))]
            if slot then slotOf[a] = slot end
        end
    end
    return slotOf
end

-- Reads the full document. Returns doc, sources (track -> source skeletal component) and parts (component index
-- -> { slot = the game's mesh slot or nil, own = it is the character's, not an attached actor's }), or nil.
-- (1.2.28) `pass`: signature()'s second result from this same tick (LocalBroadcast:_trackLook), or nil. With it the part
-- list, kinds, meshes, visibility, first attachment link and material slots are the ones the signature read moments
-- before, with nothing run on the game thread in between: the same values, not read twice. Every other value (offsets,
-- materials' parameters and parents, render, sections, cloth, shadow) is read here, as before.
function AppearanceReader:read(character, body, pass)
    self._beat("appearance read")
    if not UObjects.valid(character) or not UObjects.valid(body) then return nil end
    local list, info, hidden
    if pass then
        list, info, hidden = pass.list, pass.info, pass.hidden
    else
        list, info = self:components(character)
        hidden = {}
    end
    local skinned, static
    if not pass then skinned, static = self._objects:class(CLASS_SKINNED), self._objects:class(CLASS_STATIC) end
    local bodyAddress = address(body)
    local byAddress, entries = {}, {}
    for i, c in ipairs(list) do
        local signed = pass and pass.parts[i]
        local kind, mesh, meshAddress
        if pass then
            kind, mesh, meshAddress = signed and signed.kind, signed and signed.mesh, signed and signed.meshAddress
        else
            kind = self:_kind(c, skinned, static)
            mesh = kind and meshOf(c, kind)
        end
        local path = self:_assetPath(mesh, meshAddress)
        if kind and path ~= "" then
            local e = { component = c, kind = kind, mesh = path, address = info[i].address, actor = info[i].actor,
                own = info[i].own, signed = signed }
            entries[#entries + 1] = e
            byAddress[e.address] = e
        end
    end
    if not byAddress[bodyAddress] then return nil end
    -- (1.2.28) visibility once per part (the track passes, the starved check and the document all ask it)
    local function shown(e)
        if e.visible == nil then
            if e.signed then e.visible = e.signed.visible else e.visible = visible(e.component, e.actor, hidden) end
        end
        return e.visible
    end

    -- Nearest listed ancestor and the socket of the link into it.
    for _, e in ipairs(entries) do
        if e.address ~= bodyAddress then
            local socket, parent, parentAddress
            if e.signed then
                socket, parent, parentAddress = e.signed.socket, e.signed.parent, e.signed.parentAddress
            else
                socket = UObjects.text(call(getAttachSocketName, e.component))
                parent = call(getAttachParent, e.component)
                parentAddress = address(parent)
            end
            for _ = 1, 8 do
                if parentAddress == 0 or byAddress[parentAddress] then break end
                socket = UObjects.text(call(getAttachSocketName, parent))
                parent = call(getAttachParent, parent)
                parentAddress = address(parent)
            end
            e.parentEntry = parentAddress ~= 0 and byAddress[parentAddress] or nil
            e.socket = socket == "None" and "" or socket
        end
    end

    -- Order: body first, then every entry after its parent.
    local ordered, placed = { byAddress[bodyAddress] }, { [bodyAddress] = true }
    local progress = true
    while progress and #ordered < #entries do
        progress = false
        for _, e in ipairs(entries) do
            if not placed[e.address] and (e.parentEntry == nil or placed[e.parentEntry.address]) then
                ordered[#ordered + 1] = e
                placed[e.address] = true
                progress = true
            end
        end
    end
    for i, e in ipairs(ordered) do e.index = i end

    -- Pose tracks: the body, then parts that animate on their own (not following another mesh).
    local doc = Appearance.newDocument()
    local sources = {}
    local function addTrack(e)
        local bones = self:_bones(e.component, e.mesh)
        if not bones then return nil end
        local t = 0
        while doc.tracks[t] do t = t + 1 end
        doc.tracks[t] = { mesh = e.mesh, bones = bones }
        sources[t] = e.component
        e.track = t
        return t
    end
    if not addTrack(ordered[1]) then return nil end
    -- Parts that animate on their own get a track while there is room: the visible ones first, so a hidden part
    -- (an earring the game hides) never takes the place of one that shows (a drawn sword). Parents still come
    -- before their children within each pass.
    -- 1.2.23: a part that had a track at the last read keeps it, while it is there, so parts hiding and showing again
    -- (a Bayonetta-outfit dodge hides all of Eve for a moment) never reshuffle the tracks: a reshuffle is a new
    -- structure, which every receiver rebuilt the copy for (108 rebuilds in an evening, up to 3 in 4 s: frame drops).
    -- The tracks are handed out afresh only when a visible part would otherwise have none while a hidden one has one.
    local own = {}
    for i = 2, #ordered do
        local e = ordered[i]
        if e.kind == "SK" then
            e.master = UObjects.weak(call(function() return e.component.MasterPoseComponent end))
            local ownAnim = call(function() return e.component:GetAnimInstance() end)
            if not e.master and UObjects.valid(ownAnim) then
                own[#own + 1] = e
                -- its animation blueprint: receivers can run it themselves (hair physics from the copy's movement)
                e.animClass = self:_assetPath(call(function() return e.component.AnimClass end))
            end
        end
    end
    local function keyOf(e) return tostring(e.address) .. "|" .. tostring(e.mesh) end
    local function trackCount()
        local n = 0
        for _ in pairs(doc.tracks) do n = n + 1 end
        return n
    end
    local function assign(sticky)
        if sticky then -- last read's tracked parts first, in their old track order
            local kept = {}
            for _, e in ipairs(own) do
                if self._tracked[keyOf(e)] then kept[#kept + 1] = e end
            end
            table.sort(kept, function(x, y) return self._tracked[keyOf(x)] < self._tracked[keyOf(y)] end)
            for _, e in ipairs(kept) do
                if trackCount() < self._maxTracks then addTrack(e) end
            end
        end
        for pass = 1, 2 do
            for _, e in ipairs(own) do
                if not e.track and (pass == 1) == shown(e) and trackCount() < self._maxTracks then
                    addTrack(e)
                end
            end
        end
    end
    assign(true)
    local starved, hiddenHolds = false, false
    for _, e in ipairs(own) do
        if e.track and not shown(e) then hiddenHolds = true end
        if not e.track and shown(e) then starved = true end
    end
    if starved and hiddenHolds then -- a part that shows would go without: hand the tracks out afresh, visible first
        for t in pairs(doc.tracks) do
            if t ~= 0 then doc.tracks[t], sources[t] = nil, nil end
        end
        for _, e in ipairs(own) do e.track = nil end
        assign(false)
    end
    self._tracked = {}
    for _, e in ipairs(own) do
        if e.track then self._tracked[keyOf(e)] = e.track end
    end

    local bodyWorld = call(function() return body:K2_GetComponentToWorld() end)
    for i, e in ipairs(ordered) do
        local follow = -1
        if e.kind == "SK" then
            if e.track then
                follow = e.track
            elseif e.master then
                local m = byAddress[address(e.master)]
                follow = (m and m.track) or 0 -- following a mesh we do not stream: the body is closest
            elseif e.parentEntry == ordered[1] and (e.socket or "") == "" then
                follow = 0 -- sits on the body with no socket: shares its skeleton
            end
            -- otherwise (own small skeleton on a socket, e.g. a sword): rigid, ref pose
        end
        local rel = { location = { X = 0, Y = 0, Z = 0 }, rotation = { X = 0, Y = 0, Z = 0, W = 1 }, scale = { X = 1, Y = 1, Z = 1 } }
        if i > 1 then
            local world = call(function() return e.component:K2_GetComponentToWorld() end)
            local frame = bodyWorld
            if e.parentEntry then
                local socketName = self._objects:name(e.socket ~= "" and e.socket or "None")
                frame = call(function() return e.parentEntry.component:GetSocketTransform(socketName, RTS_WORLD) end)
            end
            if type(world) == "table" and type(frame) == "table" and world.Rotation and frame.Rotation then
                rel = Quat.relativeTransform(frame, world)
            end
        end
        local physics = ""
        if e.kind == "SK" then
            physics = self:_assetPath(call(function() return e.component.PhysicsAssetOverride end))
        end
        -- (1.2.28) its material count once, for its materials and its hidden sections
        local n = e.signed and e.signed.n or call(getNumMaterials, e.component) or 0
        doc.components[i] = {
            kind = e.kind,
            parent = e.parentEntry and e.parentEntry.index or -1,
            socket = e.socket or "",
            mesh = e.mesh,
            visible = shown(e),
            location = rel.location,
            rotation = Quat.toRotator(rel.rotation),
            scale = rel.scale,
            follow = follow,
            physics = physics,
            shadow = call(function() return e.component.CastShadow end) ~= false,
            materials = self:_materials(e.component, n, e.signed and e.signed.materials),
            render = renderOf(e.component),
            hiddenSections = e.kind == "SK" and hiddenSections(e.component, n) or nil,
            clothOff = e.kind == "SK" and call(function() return e.component.bDisableClothSimulation end) == true or nil,
            animClass = e.animClass ~= "" and e.animClass or nil,
        }
    end
    -- which of the game's own slots each part is (GameOutfit swaps and hides by them)
    local slotOf = self:_slots(character, list, info)
    local parts = {}
    for i, e in ipairs(ordered) do
        -- (1.2.28) whose part it is from the list: the actor it was listed from is its owner (see visible())
        parts[i] = { slot = slotOf[e.address], own = e.own, address = e.address }
    end
    return doc, sources, parts
end

return AppearanceReader
