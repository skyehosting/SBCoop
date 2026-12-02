-- How often the body's local pose array (what the mod sent until 1.2.15) differs from the pose the game draws, on the
-- ponytail chain: the measure of the flip 1.2.16 removes (cause R1 of investigation wf_ce242bd0-007), and whether the
-- chain simulates physics at all. Read only, sampled every EVERY captures; coop_dump shows it.
local Quat = require("Quat")
local UObjects = require("UObjects")

local ChainFlipCheck = {}
ChainFlipCheck.__index = ChainFlipCheck

ChainFlipCheck.BONES = { "Ab-TL-HairB01", "Ab-TL-HairB05", "Ab-TL-HairB09" }
ChainFlipCheck.CONTROL = "Bip001-Spine1" -- animated only: should never differ
ChainFlipCheck.FLIP_DEGREES = 2
ChainFlipCheck.EVERY = 4

---@param native table   PoseLink (readBoneTransform, readFinishedBone)
---@param objects table  UObjects (name: FNames for bone lookups)
function ChainFlipCheck.new(native, objects)
    return setmetatable({ _native = native, _objects = objects, _bones = {}, _countdown = 0, compared = 0, flips = 0,
        controlFlips = 0, largest = 0, simulating = nil }, ChainFlipCheck)
end

local function angleDegrees(a, b)
    local n = Quat.normalize(a)
    local m = Quat.normalize(b)
    local dot = math.abs(n.X * m.X + n.Y * m.Y + n.Z * m.Z + n.W * m.W)
    return math.deg(2 * math.acos(math.min(1, dot)))
end

-- At each sync of the body (track 0): its chain bones (those it has), their parents, and which simulate physics.
-- Measured whenever the drawn pose is found and the skeleton's parents are known, whichever way the body goes out.
function ChainFlipCheck:sync(body, numBones, parents)
    self._bones = {}
    self.simulating = nil
    self._measuring = type(parents) == "table"
    if not UObjects.valid(body) or type(parents) ~= "table" then return end
    local simulating = 0
    local names = { ChainFlipCheck.CONTROL }
    for _, name in ipairs(ChainFlipCheck.BONES) do names[#names + 1] = name end
    for _, name in ipairs(names) do
        local fname = self._objects:name(name)
        local index = select(2, pcall(function() return body:GetBoneIndex(fname) end))
        if math.type(index) == "integer" and index > 0 and index < numBones and parents[index + 1] then
            local sim = select(2, pcall(function() return body:IsSimulatingPhysics(fname) end))
            self._bones[#self._bones + 1] = { name = name, index = index, parent = parents[index + 1],
                control = name == ChainFlipCheck.CONTROL }
            if name ~= ChainFlipCheck.CONTROL and sim == true then simulating = simulating + 1 end
        end
    end
    local chain = #self._bones - ((self._bones[1] and self._bones[1].control) and 1 or 0)
    self.simulating = chain > 0 and simulating or nil
end

-- From the capture of track 0: compares the local array at `localOffset` with the finished pose (`finished` =
-- FinishedPoseLocator offsets) for each chain bone, every EVERY calls.
function ChainFlipCheck:sample(address, numBones, localOffset, finished)
    if not localOffset or not finished or #self._bones == 0 then return end
    if self._countdown > 0 then
        self._countdown = self._countdown - 1
        return
    end
    self._countdown = ChainFlipCheck.EVERY
    local flipped, any = false, false
    for _, b in ipairs(self._bones) do
        local array = self._native:readBoneTransform(address, localOffset, numBones, b.index)
        local drawn = self._native:readFinishedBone(address, finished.cs, finished.index, numBones, b.index, b.parent)
        if array and drawn then
            local degrees = angleDegrees(array.rotation, drawn.rotation)
            if b.control then
                if degrees > ChainFlipCheck.FLIP_DEGREES then self.controlFlips = self.controlFlips + 1 end
            else
                any = true
                if degrees > self.largest then self.largest = degrees end
                if degrees > ChainFlipCheck.FLIP_DEGREES then flipped = true end
            end
        end
    end
    if any then
        self.compared = self.compared + 1
        if flipped then self.flips = self.flips + 1 end
    end
end

-- Lines for coop_dump.
function ChainFlipCheck:describe()
    if not self._measuring then return { "  ponytail chain: not measured (the drawn pose is not found yet)" } end
    if #self._bones == 0 then return { "  ponytail chain: none of " .. table.concat(ChainFlipCheck.BONES, ", ") .. " on your body" } end
    local names = {}
    for _, b in ipairs(self._bones) do if not b.control then names[#names + 1] = b.name end end
    return {
        string.format("  ponytail chain (%s): %s simulate physics", table.concat(names, ", "),
            self.simulating == nil and "?" or tostring(self.simulating)),
        string.format("  captures where the local array differed from the drawn pose by more than %d degrees on the "
            .. "chain: %d of %d (the 1.2.15 flip; largest %.1f degrees); on %s: %d", ChainFlipCheck.FLIP_DEGREES,
            self.flips, self.compared, self.largest, ChainFlipCheck.CONTROL, self.controlFlips),
    }
end

return ChainFlipCheck
