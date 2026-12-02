-- Finds where a UPoseableMeshComponent keeps its local bone pose (TArray<FTransform>
-- BoneSpaceTransforms), so SBCoopNet can copy whole poses in one call instead of one UFunction
-- per bone.
--
-- The native scan lists every in-object TArray that looks like N sane transforms. To pick the
-- right one, move bone 0 through the engine (SetBoneLocationByName, component space; bone 0 has
-- no parent, so its local transform is set directly and synchronously) and keep the candidate whose
-- memory changed at once. The cached component-space arrays only change on the next tick, so they
-- fail the probe. The offset is a property of the class, so it is found once and reused.
local UObjects = require("UObjects")

local PoseArrayLocator = {}
PoseArrayLocator.__index = PoseArrayLocator

local COMPONENT_SPACE = 1
local PROBE = 1234.5
local MAX_ATTEMPTS = 5

local function noBeat() end

---@param beat fun(step: string)|nil  the freeze recorder's breadcrumb before the probe's engine calls (Bootstrap)
function PoseArrayLocator.new(native, log, beat)
    return setmetatable({ _native = native, _log = log, _beat = beat or noBeat, _offset = nil, _attempts = 0 },
        PoseArrayLocator)
end

function PoseArrayLocator:offset()
    return self._offset
end

-- Returns the offset for `poseable` (a registered PoseableMeshComponent with a mesh), or nil.
function PoseArrayLocator:locate(poseable)
    if self._offset then return self._offset end
    if self._attempts >= MAX_ATTEMPTS or not UObjects.valid(poseable) then return nil end
    self._attempts = self._attempts + 1
    local ok, result = pcall(function() return self:_probe(poseable) end)
    if ok and result then
        self._offset = result
        self._log:info("pose array found at offset 0x%X", result)
        return result
    end
    if not ok then self._log:warn("pose array probe failed: %s", tostring(result)) end
    if self._attempts >= MAX_ATTEMPTS then
        self._log:warn("could not find the pose array of PoseableMeshComponent; remote players will not animate")
    end
    return nil
end

function PoseArrayLocator:_probe(poseable)
    self._beat("pose array probe")
    local numBones = poseable:GetNumBones()
    if not numBones or numBones <= 0 then return nil end
    local address = poseable:GetAddress()
    local bone0 = poseable:GetBoneName(0)
    for _, offset in ipairs(self._native:findArrays(address, numBones)) do
        local before = self._native:readBoneLocation(address, offset, numBones, 0)
        if before then
            local moved = { X = before.X + PROBE, Y = before.Y, Z = before.Z }
            self._beat("probe SetBoneLocationByName")
            local set = pcall(function() poseable:SetBoneLocationByName(bone0, moved, COMPONENT_SPACE) end)
            local after = set and self._native:readBoneLocation(address, offset, numBones, 0) or nil
            -- always put bone 0 back, even when the engine call failed half way
            pcall(function() poseable:SetBoneLocationByName(bone0, before, COMPONENT_SPACE) end)
            if after and math.abs(after.X - moved.X) < 0.05 and math.abs(after.Y - before.Y) < 0.05 then
                return offset
            end
        end
    end
    return nil
end

return PoseArrayLocator
