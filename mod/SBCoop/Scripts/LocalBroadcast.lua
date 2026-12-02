-- What we tell others about ourselves: the level we are on, our appearance when it changes, and
-- our pose at Config.PoseSendHz. Also feeds the `coop_mirror` copy of ourselves.
local Appearance = require("Appearance")
local PoseMessage = require("PoseMessage")
local Protocol = require("Protocol")
local Quat = require("Quat")

local LocalBroadcast = {}
LocalBroadcast.__index = LocalBroadcast

LocalBroadcast.MIRROR_ID = 0 -- relay ids start at 1
local MAX_POSE_BYTES = 190 * 1024 -- the relays accept pose blobs up to 192 KiB
local FULL_READ_MS = 15000        -- a full appearance read even without a visible change (material edits); 1.2.26: was 5 s,
                                  -- each one a burst of engine calls and a save-file read (stutter audit wis235za0)

---@param deps { avatar, reader, capture, remotes, config, log, animation: table|nil, frames: table|nil, perf: table|nil }
--- deps.perf (1.3.0, PerfLog): a full look read is noted in the frame it happens (coop_perflog)
--- deps.animation (AnimationThreading): held while someone needs our pose, released otherwise
--- deps.enemyHold (1.3.0 review): true while the enemy watch captures (EnemyWatch:wantsHold): no release then
--- deps.frames (FrameHook): while it fires, the pose is copied and sent in frame(), once per frame, after the
--- game's animation, physics and cloth; otherwise in tick() as before
function LocalBroadcast.new(deps)
    return setmetatable({
        _d = deps,
        _level = nil,      -- level last sent (or seen, offline)
        _signature = nil,
        _blob = nil,       -- last appearance blob
        _doc = nil,
        _seq = 0,
        _lastPose = -1e9, _lastKey = -1e9, _lastSent = -1e9, _lastLevelCheck = -1e9, _lastLookCheck = -1e9, _lastFullRead = -1e9,
        _characterAddress = 0,
        _forceKey = true,
        _mirror = false,
    }, LocalBroadcast)
end

function LocalBroadcast:level() return self._level end
function LocalBroadcast:mirrorOn() return self._mirror end

-- Your parts' addresses in the appearance's order, from the last full read (1.2.24).
function LocalBroadcast:partAddresses() return self._partAddresses or {} end

-- The bone names of your streamed skeletons (1.2.24: the socket a sound plays on, by name).
function LocalBroadcast:boneNames()
    local names = {}
    for _, track in pairs(self._doc and self._doc.tracks or {}) do
        for _, n in ipairs(track.bones or {}) do names[#names + 1] = n end
    end
    return names
end
function LocalBroadcast:forceKeyframe() self._forceKey = true end

-- After a (re)connect the relay knows nothing about us: send level and look again.
function LocalBroadcast:resetSent()
    self._level, self._blob, self._signature = nil, nil, nil
    self._forceKey = true
end

function LocalBroadcast:setMirror(on, name)
    self._mirror = on
    if on then
        self:restoreMirror(name)
        self._forceKey = true
    else
        self._d.remotes:onLeave(LocalBroadcast.MIRROR_ID)
    end
end

-- Re-adds the mirror after the remote list was cleared.
function LocalBroadcast:restoreMirror(name)
    if not self._mirror then return end
    self._d.remotes:onJoin(LocalBroadcast.MIRROR_ID, "Mirror of " .. name)
    if self._blob then self._d.remotes:onAppearance(LocalBroadcast.MIRROR_ID, self._blob) end
end

---@param send fun(text: string, droppable: boolean): boolean  sends to the relay
---@param cutscene boolean|nil  you are in one of the game's cutscenes (CutsceneWatch): nothing is read from your
---                             character then; a heartbeat says so, and the others hide you until it ends
function LocalBroadcast:tick(now, character, online, send, cutscene, seated)
    local address = 0
    if character then
        local ok, a = pcall(function() return character:GetAddress() end)
        address = ok and a or 0
    end
    if address ~= self._characterAddress then
        -- a new character object: a map change or reload. Re-check level and look right away.
        self._characterAddress = address
        self._lastLevelCheck, self._lastLookCheck, self._signature = -1e9, -1e9, nil
        self._forceKey = true
        -- (1.2.28) what the reader kept by address (asset paths) belongs to the old world
        local reader = self._d.reader
        if reader and reader.forget then reader:forget() end
    end
    local wanted = false
    if character and (online or self._mirror) then
        self:_trackLevel(now, online, send)
        -- on a menu level (Config.ExcludedLevels) nobody sees us, the mirror included: nothing is captured there
        if self._level ~= "" and cutscene then
            self:_sendCutscene(now, online, send)
        elseif self._level ~= "" then
            self:_trackLook(now, character, online, send)
            wanted = self:_poseWanted()
            -- copied here only while no frame hook does it (a pose copied mid-frame can be a half-finished one)
            if wanted and not self:_framesDrive(now) then
                self:_pollDrawnPose()
                self:_sendPose(now, online, send)
            end
        end
    elseif online and self._level ~= "" and not character then
        self:_sendLevel("", send) -- loading screen / menu: hide us
    end
    if self._cutscene and not cutscene then self._forceKey = true end -- out of a cutscene: everyone gets a full pose
    self._cutscene = cutscene == true
    self._seated = seated == true -- 1.2.24: sent in each pose, for the others' seat sharing
    self._wanted, self._online, self._send = wanted, online, send
    self._tickedAt = now
    -- nobody needs our pose now: the engine gets its own animation threading back, unless (1.3.0 review) the enemy
    -- watch is capturing your enemies' poses (one owner of the release, so the hold does not flip every tick)
    if not wanted and self._d.animation and not (self._d.enemyHold and self._d.enemyHold()) then
        self._d.animation:release()
    end
end

-- A frame works from what the last tick decided, only while the tick runs: a tick that fails (or stops) for this
-- long stops the per-frame sending too, so nothing is captured on stale state and the engine gets its animation
-- threading back (AnimationThreading.IDLE_MS).
LocalBroadcast.FRAME_STALE_MS = 100 -- a healthy tick comes every 16-33 ms

-- Once per frame (FrameHook): copy and send our pose when due.
function LocalBroadcast:frame(now)
    if not (self._wanted and self._send and self._tickedAt) then return end
    if now - self._tickedAt > LocalBroadcast.FRAME_STALE_MS then return end
    self:_pollDrawnPose()
    self:_sendPose(now, self._online, self._send)
end

-- Once per frame (or per tick when no frames drive): where the game keeps the pose it draws is looked for until found
-- (PoseCapture:pollFinished, FinishedPoseLocator). Per frame, not per send: sends can come every 2nd frame.
function LocalBroadcast:_pollDrawnPose()
    local capture = self._d.capture
    if capture.pollFinished then capture:pollFinished() end
end

function LocalBroadcast:_framesDrive(now)
    return self._d.frames ~= nil and self._d.frames:active(now)
end

-- Whether someone needs our pose: another player here, or the mirror.
function LocalBroadcast:_poseWanted()
    if not self._doc then return false end
    local others = self._d.remotes:count() - (self._mirror and 1 or 0)
    return others > 0 or self._mirror
end

function LocalBroadcast:_sendLevel(level, send)
    if level == self._level then return end
    self._level = level
    send(Protocol.level(level), false)
    if level ~= "" then
        self._d.log:info("now on level %s", level)
        self._forceKey = true
    end
end

function LocalBroadcast:_trackLevel(now, online, send)
    local d = self._d
    if now - self._lastLevelCheck < d.config.LevelCheckSeconds * 1000 and self._level ~= nil then return end
    self._lastLevelCheck = now
    local level = Protocol.cleanLevel(d.avatar:levelName())
    if d.config.ExcludedLevels[level] then level = "" end
    if online then
        self:_sendLevel(level, send)
    else
        self._level = level
    end
end

-- Reads the look again at the next tick (coop_outfit changed what is sent).
function LocalBroadcast:refreshLook()
    self._lastLookCheck, self._lastFullRead, self._signature = -1e9, -1e9, nil
end

function LocalBroadcast:_trackLook(now, character, online, send)
    local d = self._d
    -- a part changed under the capture rig (another mesh, or it follows another mesh now): read again right away
    local stale = d.capture.takeStale ~= nil and d.capture:takeStale()
    if not stale and now - self._lastLookCheck < d.config.AppearanceCheckSeconds * 1000 then return end
    self._lastLookCheck = now
    -- (1.2.28) `pass`: what the signature read (parts, kinds, meshes, visibility, material slots), handed to the read
    -- below on this same tick so none of it is read twice. A local only: it holds engine objects, never kept past here.
    local signature, pass = d.reader:signature(character)
    if not stale and signature == self._signature and self._blob and now - self._lastFullRead < FULL_READ_MS then return end
    self._lastFullRead = now
    local doc, sources, parts = d.reader:read(character, d.avatar:body(), pass)
    if d.perf then d.perf:note("look read") end -- (1.3.0) coop_perflog tags this frame
    if not doc then return end
    self._signature = signature
    self._doc = doc
    -- your parts' addresses in the appearance's order (sound sharing, 1.2.24: which part a sound plays on)
    self._partAddresses = {}
    for i, p in ipairs(parts or {}) do self._partAddresses[i] = p.address end
    d.capture:sync(d.avatar:world(), sources, doc.tracks)
    -- others see the outfit the game has equipped, not an outfit mod's (GameOutfit; coop_outfit worn turns it off).
    -- After the rig is synced: the capture keeps copying the skeleton you wear.
    if d.outfit then d.outfit:apply(doc, parts, character, now) end
    local blob = Appearance.encode(doc)
    if blob == self._blob then return end
    self._blob = blob
    self._forceKey = true
    if online then send(Protocol.appearance(blob), false) end
    if self._mirror then d.remotes:onAppearance(LocalBroadcast.MIRROR_ID, blob) end
    d.log:debug("appearance: %d parts, %d bytes", #doc.components, #blob)
end

-- Sends our pose when it is due. True while someone needs it (another player here, or the mirror).
function LocalBroadcast:_sendPose(now, online, send)
    local d = self._d
    if not self._doc then return false end
    local others = d.remotes:count() - (self._mirror and 1 or 0)
    if others <= 0 and not self._mirror then return false end
    -- 10% slack: at 60 per second and 60 frames per second, every frame (16.7 ms apart) is due
    if now - self._lastPose < 900 / d.config.PoseSendHz then return true end
    -- The capture waits for our meshes' animation tasks: only once the engine animates on this thread
    -- can none of them be stuck behind UE4SS's lock (AnimationThreading). Until then only where we
    -- stand goes out (no bones), so our puppet still appears and moves.
    local capture = not d.animation or d.animation:hold(now)
    self._lastPose = now
    local keyframe = capture and (self._forceKey or now - self._lastKey >= d.config.KeyframeSeconds * 1000)
    local tracks = {}
    if capture then tracks = d.capture:capture(keyframe) end
    local transform = d.avatar:bodyTransform()
    if not tracks or not transform then return true end
    -- nothing moved at all (no bone past the dead bands, root still): only a slow heartbeat
    local still = next(tracks) == nil and self._lastTransform
        and Quat.distance(self._lastTransform.location, transform.location) < 0.1
        and Quat.distance(self._lastTransform.rotation, transform.rotation) < 1e-5
    if still and now - self._lastSent < 250 then return true end
    self._lastSent = now
    self._lastTransform = { location = transform.location, rotation = { X = transform.rotation.X,
        Y = transform.rotation.Y, Z = transform.rotation.Z, W = transform.rotation.W } }
    if keyframe then
        self._lastKey = now
        self._forceKey = false
    end
    self._seq = self._seq + 1
    local msg = { seq = self._seq, location = transform.location, rotation = transform.rotation,
        scale = transform.scale, tracks = tracks, seated = self._seated }
    if online and others > 0 then
        local blobs = { PoseMessage.encode(msg) }
        if #blobs[1] > MAX_POSE_BYTES then
            -- several big skeletons: one message per track keeps each under the relay's limit
            blobs = {}
            for track, text in pairs(tracks) do
                blobs[#blobs + 1] = PoseMessage.encode({ seq = msg.seq, location = msg.location,
                    rotation = msg.rotation, scale = msg.scale, tracks = { [track] = text }, seated = msg.seated })
            end
        end
        for _, blob in ipairs(blobs) do
            if not send(Protocol.pose(blob), true) then
                self._forceKey = true -- a dropped delta: resync everyone with a keyframe
            end
        end
    end
    if self._mirror then self:_toMirror(msg, now) end
    return true
end

-- The mirror gets `msg` moved Config.MirrorOffset to our right.
function LocalBroadcast:_toMirror(msg, now)
    local offset = Quat.rotate(msg.rotation, self._d.config.MirrorOffset)
    local l = msg.location
    msg.location = { X = l.X + offset.X, Y = l.Y + offset.Y, Z = l.Z + offset.Z }
    self._d.remotes:onPose(LocalBroadcast.MIRROR_ID, PoseMessage.encode(msg), now)
end

LocalBroadcast.CUTSCENE_BEAT_MS = 250

-- In a cutscene: no bones and nothing read from the character, only a heartbeat every CUTSCENE_BEAT_MS that says so,
-- where we stood before it (a receiver older than 1.2.15 shows us standing there).
function LocalBroadcast:_sendCutscene(now, online, send)
    local d = self._d
    local last = self._lastTransform
    if not self._doc or not last or now - self._lastSent < LocalBroadcast.CUTSCENE_BEAT_MS then return end
    local others = d.remotes:count() - (self._mirror and 1 or 0)
    if others <= 0 and not self._mirror then return end
    self._lastSent = now
    self._seq = self._seq + 1
    local msg = { seq = self._seq, location = last.location, rotation = last.rotation, tracks = {}, cutscene = true }
    if online and others > 0 then send(Protocol.pose(PoseMessage.encode(msg)), true) end
    if self._mirror then self:_toMirror(msg, now) end
end

return LocalBroadcast
