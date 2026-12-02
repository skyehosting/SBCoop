-- Captures the local player's skeleton poses for sending.
--
-- Finished (since 1.2.16): once FinishedPoseLocator has confirmed where the engine keeps the pose it has finished and
-- draws (the component-space read buffer), each source part's pose is sent from there, turned into each bone's parent
-- space natively with the part's skeleton (its parents, from the engine, once per mesh), and only after a check that
-- this gives the engine's own parent-space bones. That pose is complete at any moment of the frame; the local array
-- below holds an animation-only pose for physics-driven bones part of the frame (the 1.2.15 ponytail flip,
-- ChainFlipCheck measures it). A part whose finished pose cannot be read that way falls back to its local array.
--
-- Direct (since 1.2.14): SBCoopNet reads each source part's own local pose array (BoneSpaceTransforms, found once
-- by SourcePoseLocator) and encodes it. Before every read the array's header is checked to hold exactly the part's
-- bones; one that does not (taken down for a moment, mid-change) is simply not read that tick. No engine call
-- touches the pose: UPoseableMeshComponent::CopyPoseFromSkeletalComponent, used before, reads bone 0 of what it
-- copied, and a source whose array was empty made the game read address 0 (1.2.13, when the player jumped).
--
-- Fallback (no array found): for each pose track a hidden PoseableMeshComponent with the same mesh copies the
-- source with CopyPoseFromSkeletalComponent and SBCoopNet reads that poseable's array (the way up to 1.2.13).
-- Either way everything the animation blueprint produced is captured, physics-driven bones included.
--
-- The rig and the sources are kept between ticks as held objects (UObjects:hold): a level change frees
-- them with their world, and a freed object is never touched again (the 1.2.9 main-menu crash).
local ComponentFactory = require("ComponentFactory")
local UObjects = require("UObjects")

local PoseCapture = {}
PoseCapture.__index = PoseCapture

local function noBeat() end

---@param objects table  UObjects (hold/live)
---@param beat fun(step: string)|nil  the freeze recorder's breadcrumb before each engine call (Bootstrap)
---@param sourceLocator table|nil  SourcePoseLocator: once it finds the array, poses are read straight from the sources
---@param finished table|nil  FinishedPoseLocator: once it is confirmed, poses are sent as the game draws them
---@param chain table|nil  ChainFlipCheck: measures the ponytail flip of the local array (coop_dump)
function PoseCapture.new(native, locator, factory, objects, log, config, beat, sourceLocator, finished, chain)
    return setmetatable({
        _native = native, _locator = locator, _factory = factory, _objects = objects, _log = log, _config = config,
        _beat = beat or noBeat, _sourceLocator = sourceLocator, _finished = finished, _chain = chain,
        _rig = nil, _world = nil, _tracks = {}, _layout = "",
        _direct = false, -- the tracks are read straight from their sources (no rig)
        _stale = false, -- a source changed under the capture: the next look read rebuilds it (takeStale)
        skipped = 0, -- direct reads not done because a source's array did not hold its bones (coop_dump)
        skippedByTrack = {}, -- the same per track
        refused = 0, -- drawn-pose sends the DLL refused (that frame went out from the local array when there is one)
        finishedTracks = 0, -- tracks sent from the finished pose at the last sync (coop_dump)
        refusedWhy = {}, -- track -> why its drawn pose was not taken at the last check (coop_dump)
    }, PoseCapture)
end

local function layoutOf(tracks)
    local ids = {}
    for t, track in pairs(tracks) do ids[#ids + 1] = t .. "=" .. track.mesh end
    table.sort(ids)
    return table.concat(ids, ",")
end

-- (1.2.28) Module-level functions called as pcall(fn, object): the same calls inside the same pcall, without a new
-- closure each time (sameSource runs them for every track at every capture).
local function getAddressOf(object) return object:GetAddress() end
local function meshOf(component) return component.SkeletalMesh end
local function masterOf(component) return component.MasterPoseComponent end
local function copyPose(poseable, source) poseable:CopyPoseFromSkeletalComponent(source) end

local function addressOf(object)
    local ok, a = pcall(getAddressOf, object)
    return ok and a or 0
end

-- The capture actor while the engine still has it, else nil (its poseables are its own components: they live
-- and go with it).
function PoseCapture:_liveRig()
    return self._objects:live(self._rig)
end

-- Whether poses are read straight from the sources (coop_dump).
function PoseCapture:direct() return self._direct end

-- Makes sure every track can be captured. `sources[t]` is the component to read and `tracks[t].mesh` its mesh
-- path (from the Appearance document).
function PoseCapture:sync(world, sources, tracks)
    local localArray = self._sourceLocator and self._sourceLocator:locate(sources[0])
    local finished = self._finished and self._finished:offsets()
    local layout = layoutOf(tracks)
    if localArray or (finished and self._rigLayout ~= layout) then
        local ok = self:_syncDirect(sources, tracks)
        -- without the local array every track must be sent from its drawn pose, else the engine copies them
        if ok and (localArray or self:_allFinished()) then
            self._rigLayout = nil
            return true
        end
        if localArray then return ok end
        self._rigLayout = layout -- this look needs the rig: kept for it, not rebuilt at every read
    end
    return self:_syncRig(world, sources, tracks)
end

function PoseCapture:_allFinished()
    for _, e in pairs(self._tracks) do
        if not e.finished then return false end
    end
    return next(self._tracks) ~= nil
end

-- Whether track `t`'s entry is sent from the finished pose (FinishedPoseLocator:prepare: its skeleton's parents given
-- to the DLL, and checked to give the engine's own parent-space bones). With the local arrays found, the body only: its
-- ponytail chain is what physics blends in, and the other parts keep their local arrays, where a bone the engine hid (a
-- sword changing shape) still comes out attached (the drawn pose keeps a bone the engine stopped refreshing where it
-- last was). Without them every part, else the engine would copy them all (the path of the 1.2.6 and 1.2.13 crashes).
function PoseCapture:_useFinished(t, e, source)
    local finished = self._finished
    if not (finished and finished:offsets()) then return false end
    if t ~= 0 and self._sourceLocator and self._sourceLocator:offset() then return false end
    self._beat("finished pose check")
    local ok, parents, why = pcall(finished.prepare, finished, t, source, e.mesh, e.numBones)
    e.parents = ok and parents or nil
    if not e.parents then
        why = ok and why or ("the check failed: " .. tostring(parents))
        self.refusedWhy[t] = tostring(why or "?")
        -- said once per track and bone (the figures after the colon change from check to check)
        local key = self.refusedWhy[t]:match("^[^:]+") or self.refusedWhy[t]
        self._log:warnOnce("finished:" .. t .. ":" .. key, "track %d: the drawn pose does not read back as the game's "
            .. "(%s); its local pose is sent", t, self.refusedWhy[t])
        return false
    end
    self.refusedWhy[t] = nil
    return true
end

-- One entry per track, holding its source: nothing is spawned.
function PoseCapture:_syncDirect(sources, tracks)
    local layout = layoutOf(tracks)
    if not self._direct then self:destroy() end -- a rig from before the array was found is not needed
    local fresh = not self._direct or layout ~= self._layout
    self._direct = true
    local entries = {}
    for t in pairs(tracks) do
        local source = sources[t]
        local held = self._objects:hold(source)
        local mesh = held and select(2, pcall(function() return source.SkeletalMesh end)) or nil
        local numBones = held and select(2, pcall(function() return source:GetNumBones() end)) or nil
        if held and UObjects.valid(mesh) and type(numBones) == "number" and numBones > 0 then
            -- meshAddress: the kept mesh's address, read once here rather than at every capture (1.2.28, sameSource)
            entries[t] = { source = held, mesh = mesh, meshAddress = addressOf(mesh), address = held.address,
                numBones = numBones }
            if fresh then self._native:resetEncoder(t) end
        else
            self._log:warnOnce("capture:" .. t, "cannot read the pose of track %d", t)
        end
    end
    local finishedTracks = 0
    self.refusedWhy = {} -- only this sync's reasons (a part that left, or no longer checked, says nothing)
    for t, e in pairs(entries) do
        e.finished = self:_useFinished(t, e, sources[t])
        if e.finished then finishedTracks = finishedTracks + 1 end
    end
    self.finishedTracks = finishedTracks
    if self._chain and entries[0] then
        -- the ponytail chain is measured whenever the drawn pose is found, whichever way the body goes out (1.2.17: the
        -- 1.2.16 dump could not say whether the local array the body went out from flipped)
        local parents = entries[0].parents
        if not parents and self._finished and self._finished:offsets() then
            local okParents, found = pcall(self._finished.parentsFor, self._finished, sources[0], entries[0].mesh,
                entries[0].numBones)
            parents = okParents and found or nil
        end
        self._chain:sync(sources[0], entries[0].numBones, parents)
    end
    self._tracks, self._layout = entries, layout
    return next(entries) ~= nil
end

-- One capture skeleton per track (the fallback).
function PoseCapture:_syncRig(world, sources, tracks)
    local layout = layoutOf(tracks)
    local worldAddress = addressOf(world)
    if not self._direct and self:_liveRig() and self._world == worldAddress and layout == self._layout then
        for t, e in pairs(self._tracks) do e.source = self._objects:hold(sources[t]) end
        return true
    end
    self:destroy()
    self._direct = false
    local rig = self._factory:spawnActor(world, { X = 0, Y = 0, Z = 0 }, {})
    self._rig = self._objects:hold(rig)
    if not self._rig then
        if rig then self._log:warnOnce("rig-unheld", "cannot keep track of the capture skeleton; your pose is not sent") end
        ComponentFactory.destroy(rig)
        return false
    end
    self._world = worldAddress
    pcall(function() rig:SetActorHiddenInGame(true) end)
    local ids = {}
    for t in pairs(tracks) do ids[#ids + 1] = t end
    table.sort(ids)
    for n, t in ipairs(ids) do
        local source = sources[t]
        local poseable = self._factory:add(rig, "PoseableMesh", n == 1)
        local mesh = source and select(2, pcall(function() return source.SkeletalMesh end))
        local usable = poseable and UObjects.valid(mesh)
        if usable then self._beat("capture rig SetSkeletalMesh") end
        if usable and pcall(function() poseable:SetSkeletalMesh(mesh, true) end) then
            ComponentFactory.hideButKeepUpdating(poseable)
            local numBones = select(2, pcall(function() return poseable:GetNumBones() end))
            self._tracks[t] = {
                source = self._objects:hold(source), -- held: the outfit or a level change can take it away
                poseable = poseable,
                mesh = mesh, -- what the poseable was made with: the source must still have it to be copied
                meshAddress = addressOf(mesh), -- read once (1.2.28, sameSource)
                address = poseable:GetAddress(),
                numBones = type(numBones) == "number" and numBones or 0,
            }
            self._native:resetEncoder(t)
        else
            self._log:warnOnce("capture:" .. t, "cannot build the capture skeleton for track %d", t)
        end
    end
    self._layout = layout
    return next(self._tracks) ~= nil
end

-- Whether `source` is still what the track of `e` was made from: the same mesh object, and animating on its own
-- (no master pose; a follower has no pose of its own). In the fallback CopyPoseFromSkeletalComponent is dangerous
-- otherwise: with another mesh it takes the slow path, which reads the source's bone array by the source mesh's
-- bone count, and a follower's array is empty: the 1.2.6 game crashed reading address 0 in there.
-- (1.2.28) The same answer for every source, cheaper: the kept mesh's address comes from the entry (it cannot change:
-- GetAddress gives the pointer its wrapper holds), the fresh mesh's address is compared first (GetAddress is safe on
-- any object; a nil or failed read gives 0, which matches nothing) and IsValid is still asked after a match; the
-- master is read at every call as before and asked the way the weak pointer it is answers (UObjects.weakPtr: no
-- error raised and caught for every track at every capture).
local function sameSource(e, source)
    local ok, mesh = pcall(meshOf, source)
    if not ok or addressOf(mesh) ~= (e.meshAddress or addressOf(e.mesh)) or not UObjects.valid(mesh) then
        return false
    end
    local _, master = pcall(masterOf, source)
    return UObjects.weakPtr(master) == nil
end

-- True once (then false again) when a source changed since the last call: the caller reads the look again, which
-- rebuilds the tracks from the components as they are now.
function PoseCapture:takeStale()
    local stale = self._stale
    self._stale = false
    return stale
end

-- The live source of track entry `e`, or nil (marking the capture stale when it went).
function PoseCapture:_liveSource(e)
    local source = self._objects:live(e.source)
    if not source then
        if e.source then
            -- the part went (an outfit change): skipped until a fresh read of the look gives it again
            e.source = nil
            self._stale = true
        end
        return nil
    end
    if not sameSource(e, source) then
        self._stale = true -- skipped until the tracks are rebuilt from a fresh read
        return nil
    end
    return source
end

-- Returns { [track] = text } for the tracks that changed (all of them when keyframe), or nil.
function PoseCapture:capture(keyframe)
    if self._direct then return self:_captureDirect(keyframe) end
    return self:_captureRig(keyframe)
end

-- Once per frame while your pose is shared (LocalBroadcast): until FinishedPoseLocator is confirmed it probes the body
-- now and then; once it is, the next look read syncs the tracks onto the finished pose (from the rig, or from the local
-- arrays).
function PoseCapture:pollFinished()
    local finished = self._finished
    if not finished or finished:offsets() then return end
    local body = self._tracks[0] and self._objects:live(self._tracks[0].source)
    if body and finished:poll(body) then self._stale = true end
end

PoseCapture.MAX_REFUSALS = 5 -- refused drawn-pose sends in a row before a track goes back to its local array

-- The drawn pose of track `t` could not be sent this time (a bone the DLL refuses, one buffer for a moment): counted;
-- after MAX_REFUSALS in a row the track goes back to its local array until its skeleton is checked again (a fresh read
-- of the look).
function PoseCapture:_refused(t, e)
    self.refused = (self.refused or 0) + 1
    e.refusals = (e.refusals or 0) + 1
    if e.refusals < PoseCapture.MAX_REFUSALS then return end
    e.finished, e.refusals = false, 0
    self.finishedTracks = math.max(0, self.finishedTracks - 1)
    if self._finished then self._finished:forget(e.mesh) end
    self._stale = true
    self._log:warnOnce("finished-refused:" .. t, "track %d: its drawn pose cannot be sent; its local pose is sent", t)
end

function PoseCapture:_skip(t)
    self.skipped = self.skipped + 1
    self.skippedByTrack[t] = (self.skippedByTrack[t] or 0) + 1
end

function PoseCapture:_captureDirect(keyframe)
    local offset = self._sourceLocator and self._sourceLocator:offset()
    local finished = self._finished and self._finished:offsets()
    local cfg = self._config
    local out = {}
    for t, e in pairs(self._tracks) do
        if self:_liveSource(e) then
            local text = nil
            local drawn = false -- sent from the drawn pose this time
            if t == 0 and self._chain and finished then self._chain:sample(e.address, e.numBones, offset, finished) end
            if e.finished and finished then
                self._beat("pose encode")
                text = self._native:encodeFinished(t, e.address, finished.cs, finished.index, e.numBones, keyframe,
                    cfg.RotationDeadband, cfg.TranslationDeadband)
                if text == false then
                    text = nil
                    self:_refused(t, e) -- not readable this time: this frame goes out from the local array below
                else
                    drawn = true
                    e.refusals = 0
                end
            end
            if drawn then
                -- sent (or nothing moved)
            elseif offset then
                if self._native:readBoneLocation(e.address, offset, e.numBones, 0) == nil then
                    -- its array does not hold its bones right now: nothing to read this tick (the engine's copy would
                    -- have read address 0 here)
                    self:_skip(t)
                else
                    self._beat("pose encode")
                    text = self._native:encode(t, e.address, offset, e.numBones, keyframe, cfg.RotationDeadband,
                        cfg.TranslationDeadband)
                end
            else
                self:_skip(t)
            end
            if text then out[t] = text end
        end
    end
    return out
end

function PoseCapture:_captureRig(keyframe)
    if not self:_liveRig() then
        -- gone with its world (a level change frees it all): let go of it untouched, and read the look again
        if self._rig then
            self:_forget()
            self._stale = true
        end
        return nil
    end
    local first = self._tracks[0]
    if not first or not UObjects.valid(first.poseable) then return nil end
    local offset = self._locator:locate(first.poseable)
    if not offset then return nil end
    local out = {}
    for t, e in pairs(self._tracks) do
        local source = self:_liveSource(e)
        if source and UObjects.valid(e.poseable) and e.numBones > 0 then
            self._beat("CopyPoseFromSkeletalComponent")
            if pcall(copyPose, e.poseable, source) then
                if self._native:readBoneLocation(e.address, offset, e.numBones, 0) == nil then
                    -- the copy left the poseable without its bones (a source caught mid-change): the
                    -- engine would crash refreshing it, so the rig goes now and is rebuilt
                    self._log:warnOnce("capture-empty", "a part changed while your pose was copied; rebuilding")
                    self._stale = true
                    self:destroy()
                    return out
                end
                self._beat("pose encode")
                local text = self._native:encode(t, e.address, offset, e.numBones, keyframe,
                    self._config.RotationDeadband, self._config.TranslationDeadband)
                if text then out[t] = text end
            end
        end
    end
    return out
end

-- Lets go of the rig and the tracks without touching them.
function PoseCapture:_forget()
    self._rig, self._world, self._tracks, self._layout = nil, nil, {}, ""
end

function PoseCapture:destroy()
    local rig = self:_liveRig()
    if rig then
        self._beat("destroy capture rig")
        ComponentFactory.destroy(rig)
    end
    self:_forget()
end

return PoseCapture
