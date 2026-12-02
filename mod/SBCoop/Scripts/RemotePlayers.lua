-- The other players on this level: relay events in, puppets out.
-- Builds are spread out (at most one per tick) so a crowd joining does not hitch the game.
local Appearance = require("Appearance")
local PerfLog = require("PerfLog")
local PoseMessage = require("PoseMessage")
local Protocol = require("Protocol")
local ViewCone = require("ViewCone")

local RemotePlayers = {}
RemotePlayers.__index = RemotePlayers

local MAX_PEERS = 64          -- more than any relay serves; bounds what a bad relay can make us keep
local APPLY_EVERY_MS = 250    -- new appearance text is decoded at most this often per player
local MAX_BUILD_FAILURES = 3
-- 1.2.23: a copy that exists is rebuilt for a new look only once that look has held REBUILD_SETTLE_MS, and at most once
-- every REBUILD_GAP_MS: a rebuild spawns an actor and loads its parts on the game thread (a hitch), and a sender whose
-- look flickers (parts hiding for a moment; an older SBCoop then reshuffled its tracks) made several a second.
RemotePlayers.REBUILD_SETTLE_MS = 1000
RemotePlayers.REBUILD_GAP_MS = 3000
RemotePlayers.OFFSCREEN_HIDE_MS = 1000 -- 1.2.26: off your screen this long before the copy is hidden
-- 1.2.24: off screen, a copy is hidden and its pose not written (a saving), shown again once it comes within the
-- screen's width plus `margin` (10%: before it enters the picture, so it never pops in), hidden again only past twice
-- the margin (no flicker at the edge). Sharing your seat (you sit in a chair, they are where you sit), a copy is hidden
-- until they have been elsewhere for the cooldown (2 s).
RemotePlayers.SEAT_RADIUS_CM = 80
RemotePlayers.SEAT_HEIGHT_CM = 150

-- Whether a player at `at` (their feet) shares the seat of someone whose feet are at `seat`.
function RemotePlayers.sharesSeat(seat, at)
    local dx, dy = at.X - seat.X, at.Y - seat.Y
    return dx * dx + dy * dy < RemotePlayers.SEAT_RADIUS_CM ^ 2 and math.abs(at.Z - seat.Z) < RemotePlayers.SEAT_HEIGHT_CM
end

local function noBeat() end

---@param makePuppet fun(id: integer, name: string): table   Puppet factory (Puppet.new bound to deps)
---@param beat fun(step: string)|nil  the freeze recorder's breadcrumb before a puppet build or update (Bootstrap)
---@param perf table|nil  (1.3.0) PerfLog: a build is timed as its BUILD section and noted ("copy built 120 ms")
function RemotePlayers.new(native, log, makePuppet, beat, perf)
    return setmetatable({ _native = native, _log = log, _make = makePuppet, _beat = beat or noBeat, _perf = perf,
        _peers = {}, _built = false }, RemotePlayers)
end

function RemotePlayers:onJoin(id, name)
    local p = self._peers[id]
    if not p then
        if self:count() >= MAX_PEERS then return end
        p = { id = id, doc = nil, blob = nil, docDirty = false, puppet = nil, lastPose = nil, failures = 0, appliedAt = -1e9 }
        self._peers[id] = p
    end
    p.name = Protocol.cleanName(name)
    self._log:info("%s is here", p.name)
end

-- Kept as text and decoded at most every APPLY_EVERY_MS, so a flood costs little.
function RemotePlayers:onAppearance(id, blob)
    local p = self._peers[id]
    if not p or type(blob) ~= "string" then return end -- a join always comes first
    p.blob = blob
    p.docDirty = true
end

-- Decodes the newest appearance text into p.doc; false when it is invalid.
function RemotePlayers:_takeAppearance(p, now)
    if not p.blob then return p.doc ~= nil end
    local doc, err = Appearance.decode(p.blob)
    p.blob = nil
    p.appliedAt = now
    if not doc then
        self._log:warnOnce("appearance:" .. p.id, "ignoring a bad appearance from %s: %s", p.name, tostring(err))
        p.docDirty = false
        return false
    end
    if not (p.doc and Appearance.sameStructure(p.doc, doc)) then
        p.failures = 0
        p.reshapedAt = now -- another shape: a rebuild for it waits until it has held
    end
    p.doc = doc
    return true
end

function RemotePlayers:onPose(id, blob, now)
    local p = self._peers[id]
    if not p then return end
    local msg = PoseMessage.decode(blob)
    if not msg then return end
    for track, text in pairs(msg.tracks) do self._native:decode(id, track, text) end
    p.lastPose = msg
    if p.puppet then p.puppet:onPose(msg, now) end
end

function RemotePlayers:onLeave(id)
    local p = self._peers[id]
    if not p then return end
    if p.puppet then p.puppet:destroy() end
    self._native:forget(id)
    self._peers[id] = nil
    self._log:info("%s left", p.name)
end

-- Once per frame (FrameHook) while frames drive the puppets: moves each one and writes its streamed pose.
function RemotePlayers:frame(now)
    for _, p in pairs(self._peers) do
        if p.puppet then p.puppet:tick(now) end
    end
end

---@param world any         the world to spawn puppets in (nil while loading: nothing is built)
---@param fallbackBody any  the local player's body mesh asset, used when a sender's is missing
---@param framesDrive boolean|nil  frame() moves the puppets: the tick only builds and updates them
---@param hidden boolean|nil  you are in one of the game's cutscenes: everyone is hidden, and nobody is built or
---                           changed until it ends (a build's asset loads would hitch it)
---@param scene table|nil  { view = ViewCone view|nil, margin = 0.1, seat = your feet when you sit in a chair|nil,
---                         seatCooldownMs = 2000 } (1.2.24)
function RemotePlayers:tick(now, world, fallbackBody, framesDrive, hidden, scene)
    local built = false
    self._built = false
    if hidden then world = nil end
    for _, p in pairs(self._peers) do
        local puppet = p.puppet
        if puppet and not puppet:alive() then
            -- the world it lived in is gone (map change, reload): rebuild in the current one
            puppet = nil
            p.puppet = nil
            p.docDirty = p.doc ~= nil
        end
        if p.blob and now - p.appliedAt >= APPLY_EVERY_MS then self:_takeAppearance(p, now) end
        if p.docDirty and p.doc and not p.blob and world and not built then
            if puppet then self._beat("puppet update") end
            local settled = not puppet or (now - (p.reshapedAt or -1e9) >= RemotePlayers.REBUILD_SETTLE_MS
                and now - (p.builtAt or -1e9) >= RemotePlayers.REBUILD_GAP_MS)
            if puppet and puppet:update(p.doc) then
                p.docDirty = false
            elseif settled and p.failures < MAX_BUILD_FAILURES and p.lastPose then
                built = true
                puppet = puppet or self._make(p.id, p.name)
                local transform = { location = p.lastPose.location, rotation = p.lastPose.rotation, scale = p.lastPose.scale }
                self._beat("puppet build")
                local why = Appearance.shapeDiff(puppet._doc, p.doc) or "rebuilt"
                local started = os.clock()
                self._built = true
                local perf = self._perf
                if perf then perf:begin(PerfLog.BUILD) end
                local ok = puppet:build(world, p.doc, transform, fallbackBody)
                if perf then
                    perf:finish(PerfLog.BUILD)
                    perf:note("copy built %.0f ms", (os.clock() - started) * 1000) -- the frame's hitch line names it
                end
                p.builds, p.builtAt = (p.builds or 0) + 1, now
                -- 1.2.28: and where that time went, its 3 slowest steps (Puppet:slowestSteps; measurement only)
                local slowest = puppet.slowestSteps and puppet:slowestSteps(3)
                self._log:info("%s: copy %s in %.0f ms (%d build(s) so far; %s%s)", p.name, ok and "built" or "not built",
                    (os.clock() - started) * 1000, p.builds, why, slowest and ("; " .. slowest) or "")
                if ok then
                    p.puppet = puppet
                    p.docDirty = false
                    puppet:onPose(p.lastPose, now)
                    puppet:tick(now) -- posed in the frame it is built: never one frame in its default pose (1.2.24)
                else
                    p.failures = p.failures + 1
                    p.puppet = nil
                    p.docDirty = p.failures < MAX_BUILD_FAILURES -- retry later, then give up
                end
            end
        end
        if p.puppet then
            self:_place(p, now, scene)
            -- hidden in your cutscene, in theirs (their pose says so), off your screen, or sharing your seat
            p.puppet:setHidden(hidden == true or p.puppet:away() or p.offscreen == true or p.seatShared == true, now)
            if not framesDrive then p.puppet:tick(now) end
        end
    end
end

-- Whether `p` is off your screen and whether it shares your seat now (see SEAT_RADIUS_CM), from where they are now
-- (their newest pose: a hidden copy is not moved, so its own place is old).
function RemotePlayers:_place(p, now, scene)
    local at = p.lastPose and p.lastPose.location
    if not scene or not at then
        p.offscreen, p.seatShared = false, false
        return
    end
    if scene.view then
        local margin = scene.margin or 0.1
        -- 1.2.26: hidden only once off screen for OFFSCREEN_HIDE_MS, shown at once: a camera swing in combat no longer
        -- hides and shows the copy over and over (each time a hitch: render state made again, cloth started over)
        if ViewCone.sees(scene.view, at, p.offscreen and margin or 2 * margin) then
            p.offscreen, p.outSince = false, nil
        else
            p.outSince = p.outSince or now
            p.offscreen = now - p.outSince >= RemotePlayers.OFFSCREEN_HIDE_MS
        end
    else
        p.offscreen, p.outSince = false, nil
    end
    -- both seated (their pose says so: 1.2.24) and in the same seat; standing next to your chair is not sharing it
    if scene.seat and p.lastPose.seated and RemotePlayers.sharesSeat(scene.seat, at) then
        p.seatShared, p.seatLeftAt = true, nil
    elseif p.seatShared then
        p.seatLeftAt = p.seatLeftAt or now
        if now - p.seatLeftAt >= (scene.seatCooldownMs or 2000) then p.seatShared, p.seatLeftAt = false, nil end
    end
end

-- Removes everyone (disconnect, our own level change).
function RemotePlayers:clear()
    for id in pairs(self._peers) do self:onLeave(id) end
end

function RemotePlayers:nameOf(id)
    local p = self._peers[id]
    return p and p.name or nil
end

-- The players on this level for tp (1.2.19): { id, name, location = their body mesh's world location (their feet) or
-- nil before their first pose }, in no order.
function RemotePlayers:known()
    local list = {}
    for id, p in pairs(self._peers) do
        list[#list + 1] = { id = id, name = p.name, location = p.lastPose and p.lastPose.location or nil }
    end
    return list
end

-- (1.3.0) Whether this tick built a copy (enemy streaming builds none in the same tick: a build loads assets).
function RemotePlayers:builtThisTick() return self._built end

-- (1.3.0) Where player `id` is (their body mesh's world location, their feet, from their newest pose), or nil.
function RemotePlayers:locationOf(id)
    local p = self._peers[id]
    return p and p.lastPose and p.lastPose.location or nil
end

-- The puppet of player `id`, or nil (1.2.24: their sounds play on it).
function RemotePlayers:puppetOf(id)
    local p = self._peers[id]
    return p and p.puppet or nil
end

function RemotePlayers:count()
    local n = 0
    for _ in pairs(self._peers) do n = n + 1 end
    return n
end

function RemotePlayers:describe()
    local lines = {}
    for id, p in pairs(self._peers) do
        local puppet = p.puppet and p.puppet:alive() and p.puppet
        local state = puppet and (not puppet:hidden() and "visible"
                or (puppet:away() and "hidden: in a cutscene" or "hidden: you are in a cutscene"))
            or (p.doc and (p.failures >= MAX_BUILD_FAILURES and "failed to build" or "building")) or "waiting for appearance"
        lines[#lines + 1] = string.format("  #%d %s: %s", id, p.name, state)
    end
    table.sort(lines)
    return lines
end

return RemotePlayers
