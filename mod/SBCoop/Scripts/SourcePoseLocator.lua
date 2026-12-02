-- Finds where a SkeletalMeshComponent keeps its local bone pose (TArray<FTransform> BoneSpaceTransforms, not a
-- UPROPERTY), so your pose is read straight from your own parts instead of copied through the engine.
--
-- Why: UPoseableMeshComponent::CopyPoseFromSkeletalComponent copies the source's array and then reads bone 0 of
-- the result; a source whose array is empty at that moment (taken down and set up again while it keeps its mesh)
-- makes the engine read address 0 (the 1.2.13 crash when the player jumped, F-20261130-0011). Read directly, an
-- array that is not exactly N bones is simply not read this tick (SBCoopNet checks the array header).
--
-- How (read only, nothing is written): the native scan lists every in-object TArray that looks like N sane
-- transforms (the local pose, the component-space caches, the engine's cached copy of the local pose). The engine
-- gives each bone in its parent's space (GetSocketTransform(bone, RTS_ParentBoneSpace)) and in the component's
-- (RTS_Component); only bones where the two differ tell the arrays apart, and the local pose is the lowest array
-- matching every such bone in parent space. With fewer than two telling bones (a pose where they coincide) nothing
-- is decided and the next look read tries again. The offset is a property of the class (subclasses add their
-- members after it), so it is found once.
local UObjects = require("UObjects")

local SourcePoseLocator = {}
SourcePoseLocator.__index = SourcePoseLocator

local RTS_COMPONENT = 2
local RTS_PARENT_BONE_SPACE = 3
local TOLERANCE = 0.05 -- cm
local MAX_ATTEMPTS = 5
local MAX_CHECKED = 8
local MIN_TELLING = 2

local function noBeat() end

---@param native table  PoseLink (findArrays, readBoneLocation)
---@param beat fun(step: string)|nil  the freeze recorder's breadcrumb before the probe's engine calls
function SourcePoseLocator.new(native, log, beat)
    return setmetatable({ _native = native, _log = log, _beat = beat or noBeat, _offset = nil, _attempts = 0 },
        SourcePoseLocator)
end

function SourcePoseLocator:offset() return self._offset end

-- The offset for `component` (a registered, animating SkeletalMeshComponent with a mesh), or nil.
function SourcePoseLocator:locate(component)
    if self._offset then return self._offset end
    if self._attempts >= MAX_ATTEMPTS or not UObjects.valid(component) then return nil end
    self._attempts = self._attempts + 1
    local ok, result = pcall(self._probe, self, component)
    if ok and result then
        self._offset = result
        self._log:info("your pose is read from your own parts (bone array at 0x%X)", result)
        return result
    end
    if not ok then self._log:warn("source pose array probe failed: %s", tostring(result)) end
    if self._attempts >= MAX_ATTEMPTS then
        self._log:warn("could not find the bone array of SkeletalMeshComponent; your pose is copied through the engine")
    end
    return nil
end

local function near(a, b, tolerance)
    tolerance = tolerance or TOLERANCE
    return math.abs(a.X - b.X) < tolerance and math.abs(a.Y - b.Y) < tolerance and math.abs(a.Z - b.Z) < tolerance
end

function SourcePoseLocator:_probe(component)
    self._beat("source pose array probe")
    local numBones = component:GetNumBones()
    if type(numBones) ~= "number" or numBones < 4 then return nil end
    local address = component:GetAddress()
    -- the engine's parent-space figures come through world space: their float rounding grows with the distance from
    -- the map's origin (1.2.16; at 0.05 cm alone a probe far out never matched)
    local FinishedPoseLocator = require("FinishedPoseLocator")
    local tolerance = math.max(TOLERANCE, (FinishedPoseLocator.tolerances(component)))
    -- what the engine says, for bones spread over the skeleton (not the root: it has no parent bone); only bones
    -- whose parent-space and component-space places differ tell the local pose from a component-space cache. A bone
    -- named like a socket is skipped: the engine gives the socket for that name (1.2.17)
    local checks, seen = {}, {}
    for k = 1, MAX_CHECKED do
        local index = math.max(1, math.floor((numBones - 1) * k / MAX_CHECKED))
        local name = not seen[index] and component:GetBoneName(index) or nil
        if name and FinishedPoseLocator.isSocket(component, name) then name = nil end
        if not seen[index] and name then
            seen[index] = true
            local inParent = component:GetSocketTransform(name, RTS_PARENT_BONE_SPACE)
            local inComponent = component:GetSocketTransform(name, RTS_COMPONENT)
            if type(inParent) == "table" and inParent.Translation and type(inComponent) == "table"
                and inComponent.Translation and not near(inParent.Translation, inComponent.Translation, 2.5 * tolerance) then
                checks[#checks + 1] = { index = index, at = inParent.Translation }
            end
        end
    end
    if #checks < MIN_TELLING then return nil end
    local best = nil
    for _, offset in ipairs(self._native:findArrays(address, numBones)) do
        local matches = true
        for _, c in ipairs(checks) do
            local bone = self._native:readBoneLocation(address, offset, numBones, c.index)
            if not bone or not near(bone, c.at, tolerance) then
                matches = false
                break
            end
        end
        -- the local pose is declared before the engine's cached copies of it: the lowest match
        if matches and (best == nil or offset < best) then best = offset end
    end
    return best
end

return SourcePoseLocator
