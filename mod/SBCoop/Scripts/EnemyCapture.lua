-- The poses of the enemies you fight, for enemy streaming (1.3.0): each streamed enemy's body is encoded from the pose
-- the game draws (FinishedPoseLocator's read buffer, turned into each bone's parent space natively), the way your own
-- body goes out since 1.2.16, on its own encoder slot: 4..7 (slot = 3 + the enemy's index), never your tracks 0..3.
--
-- Spread over ticks: checking a skeleton (FinishedPoseLocator:prepare: its parents from the engine, about 450 engine
-- calls for a 150-bone enemy the first time its mesh is seen, then a read-back against the engine's own bones) is done
-- once per (slot, mesh), and at most ONE a tick; an enemy whose slot is not prepared yet waits and sends nothing. An
-- enemy whose drawn pose does not read back as the game's is refused: it is not streamed (no fallback through a spawned
-- copy, the path of the 1.2.6 and 1.2.13 crashes), and its mesh is not checked again this session.
--
-- The mesh component is held (UObjects:hold) and checked live right before every native read: an enemy killed and
-- despawned is freed with its components, and a freed object is never touched again.
local PoseMessage = require("PoseMessage")
local Quat = require("Quat")
local UObjects = require("UObjects")

local EnemyCapture = {}
EnemyCapture.__index = EnemyCapture

EnemyCapture.FIRST_SLOT, EnemyCapture.LAST_SLOT = 4, 7
EnemyCapture.MAX_REFUSALS = 5 -- drawn-pose encodes refused in a row before that mesh is refused (PoseCapture's rule)

local function noBeat() end

---@param deps { pose: table, finished: table, objects: table, log: table, beat: fun(step: string)|nil,
---              config: table|nil }
--- deps.pose: PoseLink (encodeFinished, resetEncoder); deps.finished: FinishedPoseLocator (offsets, prepare);
--- deps.config: RotationDeadband / TranslationDeadband (Config), defaults 2 and 2
function EnemyCapture.new(deps)
    return setmetatable({ _d = deps, _beat = deps.beat or noBeat,
        _slots = {},          -- slot -> { held (the mesh component), address, path, numBones, seq, forceKey, last }
        _refusedPaths = {},   -- mesh path -> why its drawn pose was refused (this session)
        _prepareLeft = 1,     -- prepares left this tick
        prepared = 0, refused = 0, refusedEncodes = 0, waiting = 0,
    }, EnemyCapture)
end

-- The encoder slot of the enemy at `index` (1-based), or nil past slot 7.
function EnemyCapture.slotFor(index)
    if math.type(index) ~= "integer" or index < 1 then return nil end
    local slot = EnemyCapture.FIRST_SLOT - 1 + index
    if slot > EnemyCapture.LAST_SLOT then return nil end
    return slot
end

local function validSlot(slot)
    return math.type(slot) == "integer" and slot >= EnemyCapture.FIRST_SLOT and slot <= EnemyCapture.LAST_SLOT
end

-- (1.2.28 style) Module-level functions called as pcall(fn, object): no closure at every capture.
local function getAddressOf(o) return o:GetAddress() end
local function skeletalMeshOf(c) return c.SkeletalMesh end
local function numBonesOf(c) return c:GetNumBones() end
local function worldOf(c) return c:K2_GetComponentToWorld() end

local function addressOf(object)
    local ok, address = pcall(getAddressOf, object)
    return ok and type(address) == "number" and address or 0
end

-- A new game tick: one more prepare may run (EnemyWatch:tick).
function EnemyCapture:newTick()
    self._prepareLeft = 1
end

-- Makes slot `slot` ready to send `mesh` (the enemy's body, a SkeletalMeshComponent) from its drawn pose: true; else
-- nil, why ("waiting": not this tick, or the drawn pose is not found yet; else the refusal) and whether it was refused
-- (that enemy is not streamed). The slot's encoder is reset and its next capture is a keyframe.
function EnemyCapture:prepare(slot, mesh, numBones)
    if not validSlot(slot) then return nil, "no such slot", true end
    local finished = self._d.finished
    if not (finished and finished:offsets()) then
        self.waiting = self.waiting + 1
        return nil, "waiting" -- your own body's drawn pose must be found first (FinishedPoseLocator:poll)
    end
    local held = self._d.objects:hold(mesh)
    if not held then return nil, "gone" end
    local okAsset, asset = pcall(skeletalMeshOf, mesh)
    local path = okAsset and UObjects.assetPath(asset) or ""
    if path == "" then return nil, "its mesh cannot be read", true end
    local why = self._refusedPaths[path]
    if why then return nil, why, true end
    if self._prepareLeft <= 0 then
        self.waiting = self.waiting + 1
        return nil, "waiting"
    end
    self._prepareLeft = self._prepareLeft - 1
    if math.type(numBones) ~= "integer" or numBones < 1 then
        local okBones, n = pcall(numBonesOf, mesh)
        numBones = okBones and math.tointeger(n) or nil
        if not numBones or numBones < 1 then return nil, "its bones cannot be read", true end
    end
    self._beat("enemy finished pose check")
    local ok, parents, refusal = pcall(finished.prepare, finished, slot, mesh, asset, numBones)
    if not ok or not parents then
        why = ok and tostring(refusal or "its drawn pose does not read back as the game's")
            or ("the check failed: " .. tostring(parents))
        self._refusedPaths[path] = why
        self.refused = self.refused + 1
        self._slots[slot] = nil
        return nil, why, true
    end
    self._d.pose:resetEncoder(slot)
    self._slots[slot] = { held = held, address = held.address, path = path, numBones = numBones, seq = 0,
        forceKey = true, refusals = 0, last = nil }
    self.prepared = self.prepared + 1
    return true
end

-- The slot no longer sends this mesh (its enemy went with Z): the next one on it is prepared afresh.
function EnemyCapture:release(slot)
    self._slots[slot] = nil
end

local function moved(last, t)
    if not last then return true end
    return Quat.distance(last.location, t.Translation) >= 0.1 or Quat.distance(last.rotation, t.Rotation) >= 1e-5
end

-- One pose of `mesh` on slot `slot`: the PoseMessage blob (one track, 0; its root the mesh's world transform), and
-- whether it was a keyframe; nil, why and whether it is refused when nothing goes out this time ("prepared" and
-- "waiting": not ready yet, "still": nothing moved, "gone": freed, "skipped": the drawn pose could not be read this
-- once; refused: that enemy is not streamed, and why).
-- A slot that gets another mesh is prepared again (setParents, encoder reset, keyframe).
function EnemyCapture:capture(slot, mesh, keyframe)
    if not validSlot(slot) then return nil, "no such slot" end
    local state = self._slots[slot]
    if not state or state.address ~= addressOf(mesh) then
        local ok, why, refused = self:prepare(slot, mesh)
        if ok then return nil, "prepared" end
        return nil, why, refused
    end
    -- the live check in the same tick, right before the native read (a freed body is never read)
    local live = self._d.objects:live(state.held)
    if not live then
        self._slots[slot] = nil
        return nil, "gone"
    end
    local found = self._d.finished:offsets()
    if not found then return nil, "waiting" end
    keyframe = keyframe == true or state.forceKey
    local cfg = self._d.config or {}
    self._beat("enemy pose encode")
    local text = self._d.pose:encodeFinished(slot, state.address, found.cs, found.index, state.numBones, keyframe,
        cfg.RotationDeadband or 2, cfg.TranslationDeadband or 2)
    if text == false then
        self.refusedEncodes = self.refusedEncodes + 1
        state.refusals = state.refusals + 1
        if state.refusals >= EnemyCapture.MAX_REFUSALS then
            local why = "its drawn pose could not be read " .. EnemyCapture.MAX_REFUSALS .. " times in a row"
            self._refusedPaths[state.path] = why
            self.refused = self.refused + 1
            self._slots[slot] = nil
            return nil, why, true
        end
        return nil, "skipped"
    end
    state.refusals = 0
    local ok, t = pcall(worldOf, live)
    if not ok or type(t) ~= "table" or not t.Translation or not t.Rotation then return nil, "skipped" end
    if not text and not keyframe and not moved(state.last, t) then return nil, "still" end
    if keyframe then state.forceKey = false end
    state.seq = state.seq + 1
    state.last = { location = t.Translation, rotation = t.Rotation }
    local blob = PoseMessage.encode({ seq = state.seq, location = t.Translation, rotation = t.Rotation,
        scale = t.Scale3D, tracks = text and { [0] = text } or {} })
    return blob, keyframe
end

-- For coop_dump.
function EnemyCapture:stats()
    local slots = 0
    for _ in pairs(self._slots) do slots = slots + 1 end
    return { slots = slots, prepared = self.prepared, refused = self.refused, refusedEncodes = self.refusedEncodes,
        waiting = self.waiting }
end

return EnemyCapture
