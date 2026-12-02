-- SBCoopNet.dll's pose half (the SBPose_* globals): finding a poseable's bone array, encoding our
-- poses and decoding, interpolating and writing other players' poses. Tests pass a fake api table.
local PoseLink = {}
PoseLink.__index = PoseLink

---@param api table  table holding the SBPose_* functions (the DLL's globals, or a fake)
function PoseLink.new(api)
    return setmetatable({ _api = api }, PoseLink)
end

-- Offsets (highest first) where `address` may hold a TArray<FTransform> of `numBones`.
function PoseLink:findArrays(address, numBones)
    local out = {}
    local text = self._api.SBPose_FindArrays(address, numBones) or ""
    for n in text:gmatch("(%-?%d+)") do out[#out + 1] = tonumber(n) end
    return out
end

-- Translation of bone `index` in the array at address+offset, or nil.
function PoseLink:readBoneLocation(address, offset, numBones, index)
    local x, y, z = self._api.SBPose_ReadBone(address, offset, numBones, index)
    if x == nil then return nil end
    return { X = x, Y = y, Z = z }
end

-- Bone `index` of the array at address+offset as { location, rotation }, or nil.
function PoseLink:readBoneTransform(address, offset, numBones, index)
    local x, y, z, qx, qy, qz, qw = self._api.SBPose_ReadBone(address, offset, numBones, index)
    if x == nil then return nil end
    return { location = { X = x, Y = y, Z = z }, rotation = { X = qx, Y = qy, Z = qz, W = qw } }
end

function PoseLink:encode(slot, address, offset, numBones, keyframe, rotDeadband, transDeadband)
    return self._api.SBPose_Encode(slot, address, offset, numBones, keyframe == true, rotDeadband, transDeadband)
end

-- ---- the finished pose (SBCoopNet 1.2.16): what a skeletal mesh component draws -------------------------------
-- Whether this DLL can read it (an older one cannot: the mod then reads the local array as before).
function PoseLink:hasFinishedPose()
    return type(self._api.SBPose_EncodeFinished) == "function" and type(self._api.SBPose_ReadFinishedBone) == "function"
        and type(self._api.SBPose_SetParents) == "function" and type(self._api.SBPose_ReadInt32) == "function"
        and type(self._api.SBPose_CheckFinished) == "function"
end

-- Whether every bone of the finished pose turns into parent space with track `slot`'s parents (nothing is encoded);
-- when not, the first bone that does not (-1: none in particular; nil from a 1.2.16 DLL) and why (PoseLink.REFUSALS).
function PoseLink:checkFinished(slot, address, csOffset, indexOffset, numBones)
    local ok, bad, why = self._api.SBPose_CheckFinished(slot, address, csOffset, indexOffset, numBones)
    return ok == true, math.tointeger(bad), math.tointeger(why)
end

-- SBPose_CheckFinished's reasons (native pose_space.hpp TurnRefusal).
PoseLink.REFUSALS = { [1] = "its parent's rotation is no unit quaternion", [2] = "the skeleton's parents do not fit",
    [3] = "the pose could not be read", [4] = "the result is not a number" }

-- The int32 at address+offset (read only), or nil.
function PoseLink:readInt32(address, offset)
    local ok, v = pcall(self._api.SBPose_ReadInt32, address, offset)
    return ok and math.type(v) == "integer" and v or nil
end

-- Each bone's parent index (-1 for a root) for local track `slot`; true when the DLL took it.
function PoseLink:setParents(slot, parents)
    local parts = {}
    for i, v in ipairs(parents) do parts[i] = tostring(v) end
    return self._api.SBPose_SetParents(slot, table.concat(parts, ",")) == true
end

-- Encodes the finished pose (ComponentSpaceTransformsArray[read index] at address+csOffset, its read index at
-- address+indexOffset) in each bone's parent space: the text; nil when nothing moved; false when it could not be read
-- or turned into parent space this time (the caller sends that frame another way).
function PoseLink:encodeFinished(slot, address, csOffset, indexOffset, numBones, keyframe, rotDeadband, transDeadband)
    return self._api.SBPose_EncodeFinished(slot, address, csOffset, indexOffset, numBones, keyframe == true, rotDeadband,
        transDeadband)
end

-- Bone `index` of the finished pose as { location, rotation, scale }: in component space (parent nil or < 0), else
-- relative to bone `parent`. Nil when unreadable. (A 1.2.16 DLL gives no scale: nil there.)
function PoseLink:readFinishedBone(address, csOffset, indexOffset, numBones, index, parent)
    local x, y, z, qx, qy, qz, qw, sx, sy, sz = self._api.SBPose_ReadFinishedBone(address, csOffset, indexOffset,
        numBones, index, parent or -2)
    if x == nil then return nil end
    return { location = { X = x, Y = y, Z = z }, rotation = { X = qx, Y = qy, Z = qz, W = qw },
        scale = sx ~= nil and { X = sx, Y = sy, Z = sz } or nil }
end

function PoseLink:resetEncoder(slot) self._api.SBPose_ResetEncoder(slot) end

function PoseLink:decode(peer, track, text) return self._api.SBPose_Decode(peer, track, text) end

-- remap[i] = receiver bone index for sender bone i (0-based), or -1; nil/empty = identity.
function PoseLink:setRemap(peer, track, remap)
    local parts = {}
    for i, v in ipairs(remap or {}) do parts[i] = tostring(v) end
    return self._api.SBPose_SetRemap(peer, track, table.concat(parts, ","))
end

-- Writes the interpolated pose; returns ok and the receiver root bone's new location.
function PoseLink:apply(peer, track, address, offset, numBones, alpha)
    local ok, x, y, z = self._api.SBPose_Apply(peer, track, address, offset, numBones, alpha or -1)
    if not ok then return false end
    return true, { X = x, Y = y, Z = z }
end

-- The pose as it was `delayMs` ago (1.2.22, SBPose_ApplyDelayed), on the puppet root's timeline; an older DLL has only
-- the newest-pose blend (SBPose_Apply).
function PoseLink:applyDelayed(peer, track, address, offset, numBones, delayMs)
    local fn = self._api.SBPose_ApplyDelayed
    if type(fn) ~= "function" then return self:apply(peer, track, address, offset, numBones, -1) end
    local ok, x, y, z = fn(peer, track, address, offset, numBones, delayMs)
    if not ok then return false end
    return true, { X = x, Y = y, Z = z }
end

function PoseLink:forget(peer) self._api.SBPose_Forget(peer) end

-- The print of the object at `address` (its lasting header bytes, read without faulting), or nil when no live
-- object is readable there. The same print later means the same live object (UObjects:hold/live).
function PoseLink:objectPrint(address)
    local fn = self._api.SBPose_ObjectPrint
    if type(fn) ~= "function" or type(address) ~= "number" then return nil end
    local ok, print = pcall(fn, address)
    return ok and type(print) == "string" and print or nil
end

return PoseLink
