-- Finds where a SkeletalMeshComponent keeps the pose it has finished and draws: USkinnedMeshComponent's
-- ComponentSpaceTransformsArray[2] (two TArray<FTransform>, 16 bytes apart; neither is a UPROPERTY) and the int32
-- CurrentReadComponentTransforms that says which of the two the engine reads, so your pose is sent as the game shows
-- it at any moment of the frame (1.2.16).
--
-- Why: the local pose array read until 1.2.15 (BoneSpaceTransforms, SourcePoseLocator; the engine's copy read the
-- same array before 1.2.14) holds the animation's pose only, between the frame's animation evaluation and its
-- physics step, for the bones physics blends in (the ponytail chain Ab-TL-HairB01-09): a capture in that window sent
-- the animated chain, the next the physics one, and the copy's ponytail flipped between the two (investigation
-- wf_ce242bd0-007; UE 4.26 PhysAnim.cpp, SkeletalMeshComponent.cpp). The engine evaluates into the other buffer and
-- swaps the index only once a pose is complete, physics included.
--
-- How (read only, nothing is written): the native scan lists every in-object TArray of N sane transforms; the two
-- buffers are a pair 16 bytes apart, with the editable and the read index after them: this game's build has them at
-- +0xC8 and +0xCC (buffers at component+0x5A8, read index at +0x674: its inlined GetComponentSpaceTransforms, research
-- wf_fd45e922-26f), stock 4.26 at +0x40 and +0x44. The engine's own GetSocketTransform(bone, RTS_Component) reads the
-- read buffer, so it must match it, place and rotation, for every telling bone (the ponytail chain's among them). Both
-- buffers often hold the same pose (standing still), so a probe only counts where the two differ and the buffer the
-- field names matches while the other does not; and a candidate is confirmed only once such probes saw it name buffer 0
-- twice and buffer 1 twice (the engine swaps them every frame): a fixed 0/1 field never does. Until then the pose is
-- read as before. The DLL also checks at every read that the editable index is the other one (one buffer: no finished
-- pose). The layout is the class's, so it is found once a session. Distances are compared within the float rounding of
-- the engine's world-space round trip, which grows with how far from the map's origin you are.
local UObjects = require("UObjects")

local FinishedPoseLocator = {}
FinishedPoseLocator.__index = FinishedPoseLocator

local RTS_COMPONENT = 2
local RTS_PARENT_BONE_SPACE = 3
local MAX_CHECKED = 12
local MIN_TELLING = 2
-- where the read index may sit after buffer 0: this game's build, stock 4.26, then anywhere in the range (4-byte steps)
FinishedPoseLocator.READ_AFTER = { 0xCC, 0x44, 0x24 }
FinishedPoseLocator.SCAN_FROM, FinishedPoseLocator.SCAN_TO = 0x20, 0xD0
FinishedPoseLocator.SAMPLES = 2 -- telling probes needed with each buffer named
FinishedPoseLocator.CHAIN = { "Ab-TL-HairB01", "Ab-TL-HairB05", "Ab-TL-HairB09" } -- probed too: physics moves them
local ROTATION_DEGREES = 0.1 -- the engine's rotation and a buffer's agree to float rounding
-- Probed from the per-frame work (FrameHook), once every PROBE_EVERY frames: an odd count, so whatever the capture
-- cadence (every 2nd frame at 90-100 frames a second) probes land on both buffers; a probe that told is followed by one
-- on the very next frame. MAX_PROBES probes that could have told without a confirmation slow it to every SLOW_EVERY
-- frames (it never stops: a paused game or standing still tells nothing, and does not count).
FinishedPoseLocator.MAX_PROBES = 240
FinishedPoseLocator.PROBE_EVERY = 31
FinishedPoseLocator.SLOW_EVERY = 601

local function noBeat() end

---@param native table  PoseLink (findArrays, readInt32, readFinishedBone, readBoneLocation, hasFinishedPose)
---@param beat fun(step: string)|nil  the freeze recorder's breadcrumb before the probe's engine calls
---@param objects table|nil  UObjects (name): to find the ponytail chain's bones by name for the probe
function FinishedPoseLocator.new(native, log, beat, objects)
    return setmetatable({ _native = native, _log = log, _beat = beat or noBeat, _objects = objects, _found = nil,
        _probes = 0, _countdown = 0, _slow = false, _chain = nil,
        _seen = {},          -- "cs:index" -> { [0] = n, [1] = n }: telling probes where the field named each buffer
        _parentsByMesh = {}, -- mesh path -> its skeleton's parent indices (parentsOf)
        _agreed = {},        -- mesh path -> its finished pose read back as the engine's parent-space bones
    }, FinishedPoseLocator)
end

-- The parents of `source`'s skeleton (from the engine, once per mesh), or nil.
function FinishedPoseLocator:parentsFor(source, mesh, numBones)
    local path = UObjects.assetPath(mesh)
    local parents = path ~= "" and self._parentsByMesh[path] or nil
    if not parents or #parents ~= numBones then
        parents = FinishedPoseLocator.parentsOf(source, numBones)
        if parents and path ~= "" then self._parentsByMesh[path] = parents end
    end
    return parents
end

-- Whether track `t`'s source can be sent from the finished pose: its skeleton's parents are given to the DLL, the
-- finished pose turned with them gives the engine's own parent-space bones, and every bone of it turns into parent
-- space (one the DLL refuses refuses the whole frame; a mirrored bone is turned the engine's way since 1.2.17):
-- checked once per mesh. The parents; else nil and why (coop_dump, UE4SS.log).
function FinishedPoseLocator:prepare(t, source, mesh, numBones)
    local found = self._found
    if not found then return nil, "the drawn pose is not found yet" end
    local path = UObjects.assetPath(mesh)
    local parents = self:parentsFor(source, mesh, numBones)
    if not parents then return nil, "the skeleton's parents could not be read" end
    if not self._native:setParents(t, parents) then return nil, "SBCoopNet did not take the skeleton's parents" end
    if path ~= "" and self._agreed[path] then return parents end
    local agreed, why = self:agrees(source, parents, numBones)
    if not agreed then return nil, why end
    local ok, bad, reason = self._native:checkFinished(t, source:GetAddress(), found.cs, found.index, numBones)
    if not ok then
        local name = (math.type(bad) == "integer" and bad >= 0) and UObjects.text(source:GetBoneName(bad)) or nil
        return nil, string.format("%s cannot be turned into its parent's space: %s", name and ("bone " .. name)
            or "a bone", require("PoseLink").REFUSALS[reason or 0] or "SBCoopNet refused it")
    end
    if path ~= "" then self._agreed[path] = true end
    return parents
end

-- The finished pose of `mesh` was refused at sending: it is checked again before it is used again.
function FinishedPoseLocator:forget(mesh)
    local path = UObjects.assetPath(mesh)
    if path ~= "" then self._agreed[path] = nil end
end

-- { cs = offset of buffer 0, index = offset of the read index } once confirmed, else nil.
function FinishedPoseLocator:offsets() return self._found end

-- Probes that could have told so far, and whether it now probes only now and then (coop_dump).
function FinishedPoseLocator:probes() return self._probes, self._slow end

local function distance(a, b)
    local dx, dy, dz = a.X - b.X, a.Y - b.Y, a.Z - b.Z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

-- The angle between two rotations (degrees), whatever the sign of their quaternions; huge when one is missing.
local function turn(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return math.huge end
    local na = math.sqrt(a.X * a.X + a.Y * a.Y + a.Z * a.Z + a.W * a.W)
    local nb = math.sqrt(b.X * b.X + b.Y * b.Y + b.Z * b.Z + b.W * b.W)
    if na < 1e-6 or nb < 1e-6 then return math.huge end
    local dot = math.abs(a.X * b.X + a.Y * b.Y + a.Z * b.Z + a.W * b.W) / (na * nb)
    return math.deg(2 * math.acos(math.min(1, dot)))
end

-- Whether `mine` ({ location, rotation }) is where the engine's transform `engine` ({ Translation, Rotation }) says.
local function agree(mine, engine, match)
    return mine ~= nil and distance(mine.location, engine.Translation) <= match
        and turn(mine.rotation, engine.Rotation) <= ROTATION_DEGREES
end

-- Whether `name` (an FName) is also a socket of `component`'s mesh or skeleton: GetSocketTransform then gives the
-- socket, which wins over a bone of the same name (UE 4.26 USkinnedMeshComponent::GetSocketTransform), so the bone
-- cannot be compared by that name (SourcePoseLocator skips it too).
local function isSocket(component, name)
    local ok, socket = pcall(function() return component.SkeletalMesh:FindSocket(name) end)
    return ok and UObjects.valid(socket)
end
FinishedPoseLocator.isSocket = isSocket

-- The smallest absolute scale of a bone's (component-space) scale, or nil when unknown.
local function smallestScale(bone)
    local s = bone and bone.scale
    if type(s) ~= "table" then return nil end
    return math.min(math.abs(s.X), math.abs(s.Y), math.abs(s.Z))
end

-- How close the engine's figures and a buffer's agree, and how far another frame's pose sits (cm): float rounding of
-- a world-space round trip is about 1.2e-7 of the distance from the origin per operation.
function FinishedPoseLocator.tolerances(component)
    local ok, t = pcall(function() return component:K2_GetComponentToWorld() end)
    local far = 0
    if ok and type(t) == "table" and type(t.Translation) == "table" then
        far = distance(t.Translation, { X = 0, Y = 0, Z = 0 })
    end
    local match = 0.02 + 6e-7 * far
    return match, 2.5 * match
end

-- Once per frame while your pose is shared: probes `component` (the body, animating on its own) every PROBE_EVERY
-- calls until the layout is confirmed. Returns the offsets once confirmed.
function FinishedPoseLocator:poll(component)
    if self._found or self._none then return self._found end
    if not self._native:hasFinishedPose() then
        self._none = true -- an older DLL: never
        return nil
    end
    if self._countdown > 0 then
        self._countdown = self._countdown - 1
        return nil
    end
    self._countdown = self._slow and FinishedPoseLocator.SLOW_EVERY or FinishedPoseLocator.PROBE_EVERY
    if not UObjects.valid(component) then return nil end
    local ok, results, informative = pcall(self._probe, self, component)
    if ok and informative then self._probes = self._probes + 1 end
    if ok and results and #results > 0 then self._countdown = 0 end -- told: the next frame names the other buffer
    if ok and results then
        -- confirmed once a field was seen naming each buffer in turn (the engine swaps them every frame it
        -- animates): a fixed 0/1 field that happened to name the read buffer at some probes never is
        for _, result in ipairs(results) do
            local key = result.cs .. ":" .. result.index
            local seen = self._seen[key] or { [0] = 0, [1] = 0 }
            self._seen[key] = seen
            seen[result.read] = seen[result.read] + 1
            local enough = FinishedPoseLocator.SAMPLES
            if seen[0] >= enough and seen[1] >= enough and not self._found then
                self._found = { cs = result.cs, index = result.index }
                self._log:info("your pose is sent as the game draws it (finished pose at 0x%X, read index at 0x%X)",
                    result.cs, result.index)
            end
        end
    elseif not ok then
        self._log:warnOnce("finished-probe", "finished pose probe failed: %s", tostring(results))
    end
    if not self._found and not self._slow and self._probes >= FinishedPoseLocator.MAX_PROBES then
        self._slow = true
        self._log:info("could not confirm yet where the game keeps its finished pose; your pose is read as before, and "
            .. "it is looked for again every few seconds")
    end
    return self._found
end

-- The bones a probe looks at: spread over the skeleton, and the ponytail chain's (physics moves them the most).
function FinishedPoseLocator:_bones(component, numBones)
    local list, seen = {}, {}
    for k = 1, MAX_CHECKED do
        local index = math.max(1, math.floor((numBones - 1) * k / MAX_CHECKED))
        if not seen[index] then
            seen[index] = true
            list[#list + 1] = index
        end
    end
    if self._chain == nil then
        self._chain = {}
        for _, name in ipairs(self._objects and FinishedPoseLocator.CHAIN or {}) do
            local fname = self._objects:name(name)
            local index = select(2, pcall(function() return component:GetBoneIndex(fname) end))
            if math.type(index) == "integer" and index > 0 and index < numBones then self._chain[#self._chain + 1] = index end
        end
    end
    for _, index in ipairs(self._chain) do
        if not seen[index] and index < numBones then
            seen[index] = true
            list[#list + 1] = index
        end
    end
    return list
end

-- Bones whose component-space place differs from their parent-space one (only they tell a component-space buffer
-- from a local array), with where the engine has them now in component space.
function FinishedPoseLocator:_telling(component, numBones, differ)
    local checks = {}
    for _, index in ipairs(self:_bones(component, numBones)) do
        local name = component:GetBoneName(index)
        if not isSocket(component, name) then -- a socket of that name: the engine gives the socket, not the bone
            local inComponent = component:GetSocketTransform(name, RTS_COMPONENT)
            local inParent = component:GetSocketTransform(name, RTS_PARENT_BONE_SPACE)
            if type(inComponent) == "table" and inComponent.Translation and inComponent.Rotation
                and type(inParent) == "table" and inParent.Translation
                and distance(inComponent.Translation, inParent.Translation) > differ then
                checks[#checks + 1] = { index = index, engine = inComponent }
            end
        end
    end
    return checks
end

-- Where the read index may sit for a pair starting at `cs`: the stock places first, then the rest of the range.
local function indexCandidates(cs)
    local out, seen = {}, {}
    for _, d in ipairs(FinishedPoseLocator.READ_AFTER) do
        out[#out + 1] = cs + d
        seen[cs + d] = true
    end
    for d = FinishedPoseLocator.SCAN_FROM, FinishedPoseLocator.SCAN_TO, 4 do
        if not seen[cs + d] then out[#out + 1] = cs + d end
    end
    return out
end

-- How the buffer the index names, and the other one, compare with the engine's bones: "read" (it matches every
-- telling bone and the other differs in one: confirmed), "same" (it matches, and so does the other: not telling
-- yet), or nil (no match).
function FinishedPoseLocator:_verdict(address, numBones, cs, index, read, checks, match, differ)
    local otherDiffers = false
    for _, c in ipairs(checks) do
        local mine = self._native:readFinishedBone(address, cs, index, numBones, c.index, -2)
        if not agree(mine, c.engine, match) then return nil end
        local theirs = self._native:readBoneTransform(address, cs + 16 * (1 - read), numBones, c.index)
        if theirs and (distance(theirs.location, c.engine.Translation) > differ
            or turn(theirs.rotation, c.engine.Rotation) > 2.5 * ROTATION_DEGREES) then
            otherDiffers = true
        end
    end
    return otherDiffers and "read" or "same"
end

function FinishedPoseLocator:_probe(component)
    self._beat("finished pose probe")
    local numBones = component:GetNumBones()
    if type(numBones) ~= "number" or numBones < 4 then return nil end
    local address = component:GetAddress()
    local match, differ = FinishedPoseLocator.tolerances(component)
    local checks = self:_telling(component, numBones, differ)
    if #checks < MIN_TELLING then return nil, false end -- a pose that tells nothing (every bone on its parent)
    local arrays, isArray = self._native:findArrays(address, numBones), {}
    for _, offset in ipairs(arrays) do isArray[offset] = true end
    table.sort(arrays) -- buffer 0 is declared first
    -- every candidate that tells at this probe, in order of preference
    local results, same = {}, false
    for _, cs in ipairs(arrays) do
        if isArray[cs + 16] then
            for _, index in ipairs(indexCandidates(cs)) do
                local read, editable = self._native:readInt32(address, index), self._native:readInt32(address, index - 4)
                if (read == 0 or read == 1) and editable == 1 - (read or 0) then
                    local verdict = self:_verdict(address, numBones, cs, index, read, checks, match, differ)
                    if verdict == "read" then results[#results + 1] = { cs = cs, index = index, read = read } end
                    if verdict == "same" then same = true end
                end
            end
        end
    end
    -- it could have told: a candidate told, or none matched at all; buffers alike (standing still, a paused game) do not
    return results, #results > 0 or not same
end

-- Each bone's parent index (-1 for the root) of `component`'s skeleton, from the engine (GetBoneName, GetParentBone,
-- GetBoneIndex), or nil when it does not hold together (a parent out of range or after its child: the engine's
-- reference skeleton lists every parent before its children).
function FinishedPoseLocator.parentsOf(component, numBones)
    local parents = {}
    for i = 0, numBones - 1 do
        local name = component:GetBoneName(i)
        local parentName = component:GetParentBone(name)
        local text = UObjects.text(parentName)
        if text == "" or text == "None" then
            parents[i + 1] = -1
        else
            local p = component:GetBoneIndex(parentName)
            if math.type(p) ~= "integer" or p < 0 or p >= i then return nil end
            parents[i + 1] = p
        end
    end
    if parents[1] ~= -1 then return nil end
    return parents
end

FinishedPoseLocator.SHRUNK = 0.01 -- a parent scaled under this (a part hidden by shrinking) is not compared

-- Whether the finished pose of `component`, turned into parent space with `parents`, is what the engine gives as
-- the bones' parent-space transforms (GetSocketTransform(bone, RTS_ParentBoneSpace)): the layout, the parents and
-- the math together, checked once per skeleton before its pose is sent this way. Skipped: a bone whose name is also
-- a socket's (the engine gives the socket), and one whose parent is shrunk under SHRUNK (the engine's world-space
-- figure carries its float rounding divided by that scale); a bone whose parent is scaled under 1 is compared within
-- the tolerance divided by its scale. True; else false and why.
function FinishedPoseLocator:agrees(component, parents, numBones)
    local found = self._found
    if not found or type(parents) ~= "table" or #parents ~= numBones then return false, "no parents for the skeleton" end
    local address = component:GetAddress()
    local match = FinishedPoseLocator.tolerances(component)
    local checked = 0
    for _, index in ipairs(self:_bones(component, numBones)) do
        local name = component:GetBoneName(index)
        local parent = parents[index + 1]
        local parentScale = parent >= 0
            and smallestScale(self._native:readFinishedBone(address, found.cs, found.index, numBones, parent, -2)) or 1
        if not isSocket(component, name) and (parentScale == nil or parentScale >= FinishedPoseLocator.SHRUNK) then
            local within = match / math.min(1, parentScale or 1)
            local inParent = component:GetSocketTransform(name, RTS_PARENT_BONE_SPACE)
            local mine = self._native:readFinishedBone(address, found.cs, found.index, numBones, index, parent)
            if type(inParent) ~= "table" or not inParent.Translation or not inParent.Rotation then
                return false, string.format("the game gives no parent-space transform for bone %s", UObjects.text(name))
            end
            if not agree(mine, inParent, within) then
                if not mine then
                    return false, string.format("bone %s cannot be read from the drawn pose", UObjects.text(name))
                end
                return false, string.format("bone %s: the drawn pose has it %.3f cm and %.2f degrees from the game's "
                    .. "(within %.3f cm and %.2f degrees agrees)", UObjects.text(name),
                    distance(mine.location, inParent.Translation), turn(mine.rotation, inParent.Rotation), within,
                    ROTATION_DEGREES)
            end
            checked = checked + 1
        end
    end
    if checked == 0 then return false, "no bone could be compared" end
    return true
end

return FinishedPoseLocator
