-- Friends' enemies (1.3.0), the receiving side of enemy streaming. A friend's game streams the enemies fighting them
-- (EnemyWatch there: O its look, N its pose, Z it is gone); here each one becomes a copy, a Puppet of the enemy's body
-- with no logic, AI or collision, moved by the friend's bones like a player's copy. A copy shows only while:
--   streaming is on here (EnemySettings), the friend is within your friend range of you, the enemy within your enemy
--   range of the friend, you are not in a cutscene, it has had a pose lately, and no enemy of your own world of the same
--   class stands within 4 m of it (the same placed enemy is already there: the operator's overlap rule).
-- Hitch-free: at most one copy built or its look updated per tick, none in a tick RemotePlayers built one and none in
-- a cutscene (both load assets on the game thread); one look decoded per tick; one copy's opacity changed per tick;
-- your own enemies are looked for every 2 s while a copy could be built, and once before each copy's first build
-- (the world scan itself paced by EnemyFinder). Copies are keyed for the DLL's decoder by -(sender * 256 + eid), which
-- never meets a relay id (0 and up).
local Appearance = require("Appearance")
local ComponentFactory = require("ComponentFactory")
local PoseMessage = require("PoseMessage")
local Protocol = require("Protocol")
local UObjects = require("UObjects")

local EnemyStream = {}
EnemyStream.__index = EnemyStream

EnemyStream.MAX_PER_SENDER = 4
EnemyStream.MAX_TOTAL = 8
EnemyStream.OVERLAP_SCAN_MS = 2000  -- your own enemies are looked for this often (EnemyFinder, world scan)
EnemyStream.OVERLAP_CM = 400        -- one of yours of the same class this close: the copy is that enemy
EnemyStream.POSE_STALE_MS = 2000    -- no pose for this long: hidden (it would stand frozen) until poses come again
-- nothing at all heard of it for this long: dropped (its sender resends O every 5 s while it streams it, so only a
-- sender that stopped without Z gets here)
EnemyStream.SILENT_DROP_MS = 30000
EnemyStream.REBUILD_GAP_MS = 3000   -- a failed or reshaped copy is built again at most this often
EnemyStream.MAX_BUILD_FAILURES = 3
-- (1.3.0 review) range hysteresis: a shown copy just past a range edge is hidden only once it is past it by this much,
-- or has been past it this long (each hide and show recreates render state, as RemotePlayers' OFFSCREEN_HIDE_MS found)
EnemyStream.OUT_MARGIN_CM = 200
EnemyStream.OUT_HIDE_MS = 1000

local function noBeat() end

local function distance2(a, b)
    local dx, dy, dz = a.X - b.X, a.Y - b.Y, a.Z - b.Z
    return dx * dx + dy * dy + dz * dz
end

-- deps.puppetFactory(key, name) -> Puppet: Puppet.new bound to the copies' deps (objects, native, locator, factory,
-- config, log, beat). deps.locationOf(sender) -> the sender's feet {X, Y, Z} or nil (RemotePlayers, by relay id).
-- deps.builtThisTick() -> whether RemotePlayers built a player copy in this tick. deps.here() -> your feet or nil.
-- deps.finder (EnemyFinder) is optional: without it nothing is hidden for overlap. deps.send(text, droppable) is
-- RelayConnection:send's convention (false = reliable).
---@param deps { objects: table, native: table, puppetFactory: fun(key: integer, name: string): table, locationOf: fun(sender: integer): table|nil, builtThisTick: (fun(): boolean)|nil, here: fun(): table|nil, finder: table|nil, settings: table, send: fun(text: string, droppable: boolean): boolean, config: table, clock: fun(): number, log: table, beat: fun(step: string)|nil }
function EnemyStream.new(deps)
    return setmetatable({
        _d = deps,
        _beat = deps.beat or noBeat,
        _senders = {},     -- sender relay id -> { [eid] = entry }
        _total = 0,        -- entries kept, every sender
        _enabled = nil,    -- EnemySettings:enabled() as of the last tick
        _scannedAt = nil,  -- the last look for your own enemies (overlap)
        _sent = nil,       -- { on, friend, enemy }: the last B sent
        _stats = { looks = 0, poses = 0, gone = 0, refused = 0, builds = 0, failed = 0, badLooks = 0 },
    }, EnemyStream)
end

-- ---- what the relay brings ----------------------------------------------------------------------

function EnemyStream:_wanted()
    if self._enabled == nil then self._enabled = self._d.settings:enabled() == true end
    return self._enabled
end

-- The entry of (sender, eid), made when there is room (MAX_PER_SENDER, MAX_TOTAL); nil when refused.
function EnemyStream:_entry(sender, eid, now)
    local list = self._senders[sender]
    local e = list and list[eid]
    if e then return e end
    local mine = 0
    for _ in pairs(list or {}) do mine = mine + 1 end
    if mine >= EnemyStream.MAX_PER_SENDER or self._total >= EnemyStream.MAX_TOTAL then
        self._stats.refused = self._stats.refused + 1
        return nil
    end
    if not list then
        list = {}
        self._senders[sender] = list
    end
    e = { sender = sender, eid = eid, key = -(sender * 256 + eid), heardAt = now, poseAt = -1e9, failures = 0 }
    list[eid] = e
    self._total = self._total + 1
    return e
end

-- O: the enemy's look (an Appearance blob of one track). Kept as text: decoded in the tick, and only when it changed
-- (the sender resends the same text every 5 s).
function EnemyStream:onLook(sender, eid, class, name, blob, now)
    if not self:_wanted() or type(blob) ~= "string" then return end
    now = now or self._d.clock()
    local e = self:_entry(sender, eid, now)
    if not e then return end
    self._stats.looks = self._stats.looks + 1
    e.class, e.name, e.heardAt = class, name, now
    e.text = blob ~= e.lookText and blob or nil
end

-- N: one pose of the enemy (a PoseMessage with one track, 0). The track goes to the DLL's decoder under the copy's key;
-- the root (the enemy mesh's world transform) to the copy. (1.3.0 review) Only O makes an entry: an N for an enemy not
-- known here (before its O, or one that overtook its Z: N is droppable, Z reliable, and they travel apart) is ignored,
-- never decoded, so it holds no slot and no decoder track. Nothing is lost: no copy is built without its look.
function EnemyStream:onPose(sender, eid, blob, now)
    if not self:_wanted() then return end
    local list = self._senders[sender]
    local e = list and list[eid]
    if not e then return end
    local msg = PoseMessage.decode(blob, nil, true)
    local track = msg and msg.tracks[0]
    if not track then return end
    now = now or self._d.clock()
    self._stats.poses = self._stats.poses + 1
    self._d.native:decode(e.key, 0, track)
    e.lastPose, e.poseAt, e.heardAt = msg, now, now
    if e.puppet then e.puppet:onPose(msg, now) end
end

-- Z: that enemy is gone on the sender's side (died, despawned, out of range, streaming stopped).
function EnemyStream:onGone(sender, eid)
    local list = self._senders[sender]
    local e = list and list[eid]
    if not e then return end
    self._stats.gone = self._stats.gone + 1
    self:_drop(e)
end

-- X (or a leave): every enemy of that sender goes.
function EnemyStream:onSenderLeft(sender)
    for _, e in pairs(self._senders[sender] or {}) do self:_drop(e) end
    self._senders[sender] = nil
end

-- The connection changed: every copy goes, and so does the last B sent (1.3.0 review: it was sent on the old link, so
-- the next syncInterest sends one even unforced).
function EnemyStream:clear()
    self:_dropAll()
    self._sent = nil
end

-- Every copy goes (streaming switched off, or the connection changed).
function EnemyStream:_dropAll()
    for sender in pairs(self._senders) do self:onSenderLeft(sender) end
end

function EnemyStream:_drop(e)
    if e.puppet then
        self._beat("enemy copy destroy")
        e.puppet:destroy()
        e.puppet = nil
    end
    self._d.native:forget(e.key)
    local list = self._senders[e.sender]
    if list and list[e.eid] == e then
        list[e.eid] = nil
        self._total = self._total - 1
        if next(list) == nil then self._senders[e.sender] = nil end
    end
end

-- ---- B: what we want ----------------------------------------------------------------------------

-- Sends B (reliable) when forced (a welcome) or when the switch or a range changed since the last one sent. -> sent
function EnemyStream:syncInterest(force)
    local s = self._d.settings
    local on, friend, enemy = s:enabled() == true, s:range("friend"), s:range("enemy")
    local last = self._sent
    if not force and last and last.on == on and last.friend == friend and last.enemy == enemy then return false end
    if self._d.send(Protocol.interest(on, friend, enemy), false) == false then return false end -- tried again later
    self._sent = { on = on, friend = friend, enemy = enemy }
    return true
end

-- ---- per tick ------------------------------------------------------------------------------------

-- `world`: where copies are built (nil: nothing is built); `cutscene`: you are in one (every copy hidden, nothing
-- built); `framesDrive`: frame() moves the copies (else this tick does).
function EnemyStream:tick(now, world, cutscene, framesDrive)
    local d = self._d
    local on = d.settings:enabled() == true
    self._enabled = on
    if not on then
        if self._total > 0 then self:_dropAll() end -- (1.3.0 review) the last B stays: it is still this link's
        return
    end
    if self._total == 0 then return end
    -- one look decoded per tick, before the overlap scan (1.3.0 review), so a new copy is checked for overlap and can
    -- be built in the same tick
    self:_decodeOne()
    self:_scanOverlap(now)
    local here = d.here and d.here() or nil
    local friendCm = d.settings:range("friend") * 100
    local enemyCm = d.settings:range("enemy") * 100
    local opacity = self:_opacity()
    -- (1.3.0 review) `built`: a heavy step (a player copy built by RemotePlayers, an enemy copy built or its look
    -- updated) already ran this tick; none runs in a cutscene or without a world
    local step = { built = d.builtThisTick ~= nil and d.builtThisTick() == true, cutscene = cutscene == true,
        faded = false }
    for sender, list in pairs(self._senders) do
        local at = d.locationOf(sender)
        local friendD2 = (here ~= nil and at ~= nil) and distance2(here, at) or nil
        for _, e in pairs(list) do
            if now - e.heardAt > EnemyStream.SILENT_DROP_MS then
                self:_drop(e)
            else
                local why = (cutscene and "you are in a cutscene")
                    or self:_outOfRange(e, now, friendD2, at, friendCm, enemyCm)
                    or (not e.lastPose and "no pose yet") or (now - e.poseAt > EnemyStream.POSE_STALE_MS and "no pose lately")
                    or (e.overlapped and "one of yours is there") or nil
                self:_tickEntry(e, now, why, world, opacity, step, framesDrive)
            end
        end
    end
end

-- (1.3.0 review) Why a copy is out of range (the friend too far from you, or the enemy too far from the friend), or
-- nil, with hysteresis: shown only inside the range; a shown copy past the edge is hidden at once when past it by
-- OUT_MARGIN_CM, else once it has been out OUT_HIDE_MS (e.outSince). An unknown place of either is out at once.
function EnemyStream:_outOfRange(e, now, friendD2, at, friendCm, enemyCm)
    local margin = EnemyStream.OUT_MARGIN_CM
    local why, far
    if friendD2 == nil then
        why, far = "your friend is not near", true
    elseif friendD2 > friendCm * friendCm then
        why, far = "your friend is not near", friendD2 > (friendCm + margin) ^ 2
    elseif e.lastPose then
        local d2 = distance2(e.lastPose.location, at)
        if d2 > enemyCm * enemyCm then why, far = "too far from your friend", d2 > (enemyCm + margin) ^ 2 end
    end
    if not why then
        e.outSince = nil
        return nil
    end
    e.outSince = e.outSince or now
    local shown = e.puppet ~= nil and e.why == nil
    if far or not shown or now - e.outSince >= EnemyStream.OUT_HIDE_MS then return why end
    return nil -- just past the edge: kept shown a moment
end

-- Decodes the newest look of one entry that has one waiting (at most one per tick).
function EnemyStream:_decodeOne()
    for _, list in pairs(self._senders) do
        for _, e in pairs(list) do
            if e.text then
                self:_takeLook(e)
                return
            end
        end
    end
end

-- One enemy's tick: its copy (built, rebuilt, updated), its opacity and whether it shows (`why` it does not).
function EnemyStream:_tickEntry(e, now, why, world, opacity, step, framesDrive)
    e.why = why
    local puppet = e.puppet
    if puppet and not puppet:alive() then
        -- the world it lived in is gone (map change, reload): built again in the current one
        puppet, e.puppet, e.docDirty = nil, nil, e.doc ~= nil
    end
    -- (1.3.0 review) a look update loads assets like a build (Puppet:update, LOADS_PER_BUILD), so it is gated the same
    -- way, as RemotePlayers does: a world, not in a cutscene, and no other heavy step this tick; docDirty stays set
    -- until then
    if puppet and e.docDirty and e.doc and world and not step.cutscene and not step.built then
        step.built = true
        self._beat("enemy copy update")
        e.docDirty = false
        if puppet:update(e.doc) then
            e.opacity = nil -- its materials may be new: the opacity is put on again
        else
            puppet:destroy() -- another body: built again in a later tick, once the gap allows
            puppet, e.puppet = nil, nil
        end
    end
    -- (1.3.0 review) with a finder, never built before an overlap check has seen it (the overlap rule)
    if not puppet and not why and e.doc and world and not step.built and e.failures < EnemyStream.MAX_BUILD_FAILURES
        and (e.overlapChecked or not self._d.finder)
        and now - (e.builtAt or -1e9) >= EnemyStream.REBUILD_GAP_MS then
        step.built = true
        puppet = self:_build(e, world, now, opacity)
    end
    if not puppet then return end
    if e.opacity ~= opacity and not step.faded then
        step.faded = true
        self:_applyOpacity(e, opacity)
    end
    puppet:setHidden(why ~= nil, now)
    if not why and not framesDrive then puppet:tick(now) end
end

-- Decodes the newest look text. A bad one is said once per class and ignored (the copy keeps its last look).
function EnemyStream:_takeLook(e)
    local text = e.text
    e.text = nil
    local doc, err = Appearance.decode(text)
    if not doc then
        self._stats.badLooks = self._stats.badLooks + 1
        self._d.log:warnOnce("enemy-look:" .. tostring(e.class), "ignoring a bad enemy look (%s): %s", tostring(e.class),
            tostring(err))
        return
    end
    if not (e.doc and Appearance.sameStructure(e.doc, doc)) then e.failures = 0 end
    e.lookText, e.doc, e.docDirty = text, doc, true
end

-- Builds the copy where its last pose puts it, posed in the same tick (never one frame in its reference pose), with
-- the opacity on before it is ever drawn. -> the puppet, or nil.
function EnemyStream:_build(e, world, now, opacity)
    local d = self._d
    local pose = e.lastPose
    local puppet = d.puppetFactory(e.key, "enemy " .. tostring(e.class))
    self._beat("enemy copy build")
    local started = os.clock()
    local ok = puppet:build(world, e.doc, { location = pose.location, rotation = pose.rotation, scale = pose.scale }, nil)
    e.builtAt, e.docDirty = now, false
    self._stats.builds = self._stats.builds + 1
    local slowest = puppet.slowestSteps and puppet:slowestSteps(3)
    d.log:info("enemy copy (%s) %s in %.0f ms%s", tostring(e.class), ok and "built" or "not built",
        (os.clock() - started) * 1000, slowest and ("; " .. slowest) or "")
    if not ok then
        e.failures = e.failures + 1
        self._stats.failed = self._stats.failed + 1
        return nil
    end
    e.puppet, e.faded = puppet, false
    puppet:onPose(pose, now)
    if opacity == 100 then e.opacity = 100 else self:_applyOpacity(e, opacity) end -- built drawn: 100 needs nothing
    puppet:tick(now)
    return puppet
end

-- ---- opacity (EnemySettings enemy_opacity, 0-100) ---------------------------------------------------

function EnemyStream:_opacity()
    local s = self._d.settings
    local v = tonumber(s.opacity and s:opacity() or self._d.config.EnemyOpacity) or 100
    return math.max(0, math.min(100, math.floor(v + 0.5)))
end

-- 100: drawn as built. 0: not drawn and no shadow, but kept updated (ComponentFactory.hideButKeepUpdating), so turning
-- it back up shows the copy at once. 1-99: with Config.EnemyFadeParameter (a scalar of the enemy's materials), every
-- slot's MID gets opacity/100 and the shadow goes below 50; without it (not known yet) drawn fully.
function EnemyStream:_applyOpacity(e, opacity)
    local d, puppet = self._d, e.puppet
    local doc = puppet:document()
    e.opacity = opacity
    if not doc then return end
    local param = d.config.EnemyFadeParameter
    if type(param) ~= "string" or param == "" then param = nil end
    local partial = param ~= nil and opacity > 0 and opacity < 100
    -- partFor answers the body skeleton (the hidden driver) for a part that does not exist: never drawn here
    local body = puppet:partFor(0)
    self._beat("enemy opacity")
    for i, c in ipairs(doc.components) do
        local part = puppet:partFor(i)
        if part and not rawequal(part, body) then
            if opacity <= 0 then
                ComponentFactory.hideButKeepUpdating(part)
            else
                pcall(function() part:SetRenderInMainPass(true) end)
                pcall(function() part.bRenderInDepthPass = true end)
                pcall(function() part:SetCastShadow(c.shadow ~= false and not (partial and opacity < 50)) end)
                if param and (partial or e.faded) then self:_setFade(part, param, partial and opacity / 100 or 1) end
            end
        end
    end
    if partial then e.faded = true elseif opacity >= 100 then e.faded = false end
end

-- Sets the fade scalar on every material slot of `part`, each made a MID first (CreateDynamicMaterialInstance gives
-- back the slot's MID when it already is one, so changing the opacity again makes no new ones).
function EnemyStream:_setFade(part, param, value)
    local objects = self._d.objects
    local ok, count = pcall(function() return part:GetNumMaterials() end)
    if not ok or type(count) ~= "number" then return end
    local name, none = objects:name(param), objects:name("None")
    for slot = 0, math.min(count, Appearance.MAX_SLOTS) - 1 do
        local made, mid = pcall(function() return part:CreateDynamicMaterialInstance(slot, part:GetMaterial(slot), none) end)
        if made and UObjects.valid(mid) then
            pcall(function() mid:SetScalarParameterValue(name, value) end)
        end
    end
end

-- ---- overlap with your own enemies ------------------------------------------------------------------

-- Every OVERLAP_SCAN_MS while a copy could be built (an entry has its decoded look): your characters near you
-- (EnemyFinder, world scan allowed); a copy with one of the same class within OVERLAP_CM is that enemy, already in your
-- world, and is hidden until the next look. (1.3.0 review) A posed entry not yet checked (e.overlapChecked) forces a
-- look at once, so the rule runs before its first build; the world scan itself stays paced by EnemyFinder.
function EnemyStream:_scanOverlap(now)
    local d = self._d
    if not d.finder then return end
    local classes, due = {}, not self._scannedAt or now - self._scannedAt >= EnemyStream.OVERLAP_SCAN_MS
    for _, list in pairs(self._senders) do
        for _, e in pairs(list) do
            if e.doc and e.class then
                classes[e.class] = true
                if e.lastPose and not e.overlapChecked then due = true end
            end
        end
    end
    if not due or next(classes) == nil then return end
    self._scannedAt = now
    self._beat("enemy overlap scan")
    local places = {}
    for _, c in ipairs(d.finder:candidates(now, { scan = true }) or {}) do
        local actor = classes[c.class] and d.objects:live(c.held) or nil
        if actor then
            local ok, at = pcall(function() return actor:K2_GetActorLocation() end)
            if ok and type(at) == "table" and type(at.X) == "number" then
                places[#places + 1] = { class = c.class, at = at }
            end
        end
    end
    local near2 = EnemyStream.OVERLAP_CM ^ 2
    for _, list in pairs(self._senders) do
        for _, e in pairs(list) do
            -- (1.3.0 review 2) only an entry whose look is decoded had its class looked for: one decoded later is
            -- still unchecked, so it forces its own scan before it can be built
            if e.doc and e.class then
                e.overlapped = false
                if e.lastPose then e.overlapChecked = true end -- checked where it stands: may be built
                for _, p in ipairs(places) do
                    if p.class == e.class and e.lastPose and distance2(p.at, e.lastPose.location) <= near2 then
                        e.overlapped = true
                    end
                end
            end
        end
    end
end

-- ---- per frame -------------------------------------------------------------------------------------

-- Once per frame (FrameHook): each shown copy moves along its buffered path and gets its streamed pose.
function EnemyStream:frame(now)
    if self._total == 0 then return end
    for _, list in pairs(self._senders) do
        for _, e in pairs(list) do
            if e.puppet and not e.puppet:hidden() then e.puppet:tick(now) end
        end
    end
end

-- ---- what it shows ---------------------------------------------------------------------------------

-- The copies built now (shown or hidden).
function EnemyStream:count()
    local n = 0
    for _, list in pairs(self._senders) do
        for _, e in pairs(list) do
            if e.puppet then n = n + 1 end
        end
    end
    return n
end

-- coop_dump's lines: counts, then each enemy by sender, eid and class (never an object name).
function EnemyStream:stats()
    local shown, hidden, waiting, rows = 0, 0, 0, {}
    for sender, list in pairs(self._senders) do
        for eid, e in pairs(list) do
            local state
            if e.puppet and not e.why then
                shown, state = shown + 1, "shown"
            elseif e.puppet then
                hidden, state = hidden + 1, "hidden: " .. e.why
            else
                waiting = waiting + 1
                state = (e.failures >= EnemyStream.MAX_BUILD_FAILURES and "failed to build")
                    or (not e.doc and "waiting for its look") or ("not built: " .. (e.why or "waiting"))
            end
            rows[#rows + 1] = string.format("  #%d/%d %s: %s", sender, eid, tostring(e.class or "?"), state)
        end
    end
    table.sort(rows)
    local st, sent = self._stats, self._sent
    local lines = {
        string.format("enemy copies: %d shown, %d hidden, %d waiting (streaming %s, opacity %d)", shown, hidden, waiting,
            self:_wanted() and "on" or "off", self:_opacity()),
        string.format("  heard %d looks, %d poses, %d gone; %d refused over the cap (%d per friend, %d in all); "
            .. "%d builds (%d failed), %d bad looks", st.looks, st.poses, st.gone, st.refused, EnemyStream.MAX_PER_SENDER,
            EnemyStream.MAX_TOTAL, st.builds, st.failed, st.badLooks),
        sent and string.format("  interest sent: %s, friend %g m, enemy %g m", sent.on and "on" or "off", sent.friend,
            sent.enemy) or "  interest: not sent yet",
    }
    for _, row in ipairs(rows) do lines[#lines + 1] = row end
    return lines
end

return EnemyStream
