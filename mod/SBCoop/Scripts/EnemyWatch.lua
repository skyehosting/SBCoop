-- Which of your enemies a nearby friend sees, for enemy streaming (1.3.0, the sender's half): while the relay says
-- someone near you wants them (D|1|<enemyM>), the enemies fighting you go out as O (their look), N (their pose, about
-- Config.EnemySendHz a second) and Z (gone). While nobody wants them nothing here runs at all.
--
-- ACTIVE: an enemy is streamed while it is live, IsBattle() is true, its GetLookAtTargetCharacter() is your character
-- (by address) and it is within the receiver's enemyM of you (what coop_enemyprobe saw in the operator's fight: an
-- enemy fighting Eve reads IsBattle true and looks at her; a drone nearby stayed out of battle). It stays streamed
-- Config.EnemyLingerSeconds after it last qualified (a look away mid-fight does not flicker it), then Z. At most
-- Config.EnemyMax (never more than 4: encoder slots 4..7), the ones that qualify now first, then the nearest.
--
-- Spread over ticks (hitch-free): which enemies is decided every EVAL_MS; per tick at most ONE heavy step: checking an
-- enemy's skeleton (EnemyCapture:prepare) or reading its look (a second AppearanceReader). An enemy goes out in that
-- order: its slot is prepared first, so a receiver never builds a copy (90-500 ms) for an enemy that cannot stream;
-- then O; then N. O is resent from the kept blob every Config.EnemyLookResendSeconds and when D rises from off to on,
-- never more than once a second per enemy (1.3.0 review: a D|1 that only changes the range resends nothing, so B
-- flips cannot make every sender re-upload its looks); the look's signature is checked one enemy per EVAL_MS, and a
-- change reads it again.
-- Every enemy is a held object (UObjects:hold via EnemyFinder) checked live before every use: one killed and
-- despawned is freed by the engine and never touched again.
local Appearance = require("Appearance")
local EnemyCapture = require("EnemyCapture")
local EnemyFinder = require("EnemyFinder")
local Protocol = require("Protocol")

local EnemyWatch = {}
EnemyWatch.__index = EnemyWatch

EnemyWatch.EVAL_MS = 250          -- which enemies are active is decided this often
EnemyWatch.FRAME_STALE_MS = 100   -- frames work from the last tick's decisions only while ticks come (LocalBroadcast)
EnemyWatch.MAX_EID = 255
EnemyWatch.RESEND_MIN_MS = 1000   -- (1.3.0 review) one enemy's O is resent at most this often
-- (1.3.0 review) after demand falls (D|0), no enemy is activated again (a new O) for this long: a hub peer flipping its
-- B on and off cannot make you re-upload every enemy's look at each flip
EnemyWatch.REARM_MS = 2000
EnemyWatch.MAX_INDEX = EnemyCapture.LAST_SLOT - EnemyCapture.FIRST_SLOT + 1 -- 4: slots 4..7
EnemyWatch.HYSTERESIS_M = 2       -- an active enemy keeps its place against a newcomer up to this much nearer
EnemyWatch.MAX_TEXT = 96          -- class and object names on the wire: [%w_]+, at most this long (Protocol)

local function noBeat() end

---@param deps { finder: table, avatar: table, capture: table, reader: table,
---              send: fun(text: string, droppable: boolean): boolean, config: table, clock: fun(): number, log: table,
---              beat: fun(step: string)|nil, animation: table|nil, frames: table|nil }
--- deps.send is RelayConnection:send's convention, as LocalBroadcast's and EnemyStream's (the second argument is
--- DROPPABLE: true for N, false for O and Z, which go reliable); false back means the message was dropped.
--- deps.reader: a second AppearanceReader (maxTracks 1). deps.animation (AnimationThreading) is held before
--- capturing, as LocalBroadcast does. deps.frames (FrameHook): while it is not firing, tick() captures too.
function EnemyWatch.new(deps)
    return setmetatable({ _d = deps, _beat = deps.beat or noBeat, _on = false, _enemyM = nil,
        _active = {},          -- index (1..EnemyMax) -> entry
        _byAddress = {},       -- enemy address -> entry
        _eids = {},            -- eid -> entry
        _refusedClasses = {},  -- class -> why its drawn pose was refused (this session)
        _lastEval = -math.huge, _tickedAt = nil, _meAddress = 0, _signatureTurn = 0,
        _nextEid = 1,          -- (1.3.0 review) eids go round robin from here
        sentN = 0, sentO = 0, sentZ = 0, refused = 0, droppedN = 0, _why = "nobody near you streams enemies",
    }, EnemyWatch)
end

-- Module-level functions called as pcall(fn, object): no new closure at each call.
local function getAddressOf(o) return o:GetAddress() end
local function isBattleOf(o) return o:IsBattle() end
local function lookAtOf(o) return o:GetLookAtTargetCharacter() end
local function locationOf(o) return o:K2_GetActorLocation() end
local function meshOf(o) return o.Mesh end

local function addressOf(object)
    local ok, address = pcall(getAddressOf, object)
    return ok and type(address) == "number" and address or 0
end

local function location(object)
    local ok, l = pcall(locationOf, object)
    if ok and type(l) == "table" and type(l.X) == "number" then return l end
    return nil
end

-- A class or object name as the wire allows it: [%w_]+, at most MAX_TEXT.
local function wireName(text)
    text = tostring(text or ""):gsub("[^%w_]", "_"):sub(1, EnemyWatch.MAX_TEXT)
    return text ~= "" and text or "Unknown"
end

function EnemyWatch:_config(key, default)
    local v = self._d.config and self._d.config[key]
    return type(v) == "number" and v or default
end

function EnemyWatch:_max()
    local n = math.tointeger(self:_config("EnemyMax", 3)) or 3
    return math.max(0, math.min(n, EnemyWatch.MAX_INDEX))
end

-- From the relay's D|<on>|<enemyM>: whether someone near you wants your enemies, and the largest range they want.
-- Off: Z for every streamed enemy, and nothing more runs. On, rising from off: every streamed enemy's O is sent again
-- (a receiver that just came near knows none of them). (1.3.0 review) A D|1 while on (only the range changed) resends
-- nothing: a peer flipping its B must not make every sender on its level re-upload its looks.
function EnemyWatch:setDemand(on, enemyM)
    local m = tonumber(enemyM)
    if not m or m ~= m then m = self:_config("EnemyRangeMeters", 20) end
    self._enemyM = math.max(1, math.min(200, m))
    if not on then
        if self._on then
            self:_dropAll("streaming stopped")
            local ok, now = pcall(self._d.clock)
            self._quietUntil = ok and type(now) == "number" and now + EnemyWatch.REARM_MS or nil
        end
        self._on = false
        self._why = "nobody near you streams enemies"
        return
    end
    local rising = not self._on
    self._on = true
    if rising then
        for _, e in pairs(self._active) do e.resendO = true end
    end
end

-- (1.3.0 review) Whether enemies are captured now, so the animation hold must stay (LocalBroadcast skips its release
-- while this is true). Cheap: two field reads, no engine call.
function EnemyWatch:wantsHold()
    return self._on and next(self._active) ~= nil
end

-- The game-thread session tick. `cutscene`: you are in one of the game's cutscenes (CutsceneWatch): no enemies then.
function EnemyWatch:tick(now, cutscene)
    if not self._on then return end
    local d = self._d
    if d.capture.newTick then d.capture:newTick() end
    if cutscene then
        self:_dropAll("in a cutscene")
        self._tickedAt = nil
        return
    end
    local me = d.avatar:character()
    local myAddress = me and addressOf(me) or 0
    if myAddress ~= self._meAddress then
        -- no character (a loading screen), or a new one (a level change): the enemies belong to the old world
        self:_dropAll(me and "a new level" or "no character")
        self._meAddress = myAddress
    end
    if not me then
        self._tickedAt = nil
        return
    end
    self._tickedAt = now
    if now - self._lastEval >= EnemyWatch.EVAL_MS then
        self._lastEval = now
        self:_evaluate(now, me, myAddress)
    end
    self:_work(now)
    if d.frames and not d.frames:active(now) then self:frame(now) end -- no frame hook firing: captured here
end

-- Whether `enemy` fights you within `range` m: true or false, and its distance (m) when it was read.
function EnemyWatch:_qualifies(enemy, myAddress, here, range)
    local ok, battle = pcall(isBattleOf, enemy)
    if not ok or battle ~= true then return false end
    local okLook, target = pcall(lookAtOf, enemy)
    if not okLook or target == nil or addressOf(target) ~= myAddress then return false end
    local m = EnemyFinder.metres(here, location(enemy))
    return m <= range, m
end

-- Every EVAL_MS: which enemies are active.
function EnemyWatch:_evaluate(now, me, myAddress)
    local d = self._d
    local here = location(me)
    local okBattle, battle = pcall(isBattleOf, me)
    local list = d.finder:candidates(now, { scan = okBattle and battle == true })
    local range, linger = self._enemyM, self:_config("EnemyLingerSeconds", 3) * 1000
    local pool = {}
    for _, e in pairs(self._active) do
        local enemy = d.finder:live(e.held)
        if not enemy then
            self:_drop(e) -- killed and despawned (freed): let go of untouched
        else
            local qualifies, m = self:_qualifies(enemy, myAddress, here, range)
            if m then e.distance = m end
            if qualifies then e.lastQualified = now end
            if now - e.lastQualified > linger then
                self:_drop(e)
            else
                pool[#pool + 1] = { e = e, now = qualifies, rank = e.distance - EnemyWatch.HYSTERESIS_M }
            end
        end
    end
    for _, c in ipairs(list) do
        if not self._byAddress[c.address] and not self._refusedClasses[wireName(c.class)] then
            local enemy = d.finder:live(c.held)
            local qualifies, m = false, nil
            if enemy then qualifies, m = self:_qualifies(enemy, myAddress, here, range) end
            if qualifies then pool[#pool + 1] = { c = c, enemy = enemy, now = true, rank = m, distance = m } end
        end
    end
    table.sort(pool, function(a, b)
        if a.now ~= b.now then return a.now end
        return a.rank < b.rank
    end)
    local max = self:_max()
    for i = max + 1, #pool do
        if pool[i].e then self:_drop(pool[i].e) end -- past the cap: the farthest go
    end
    local rearmed = not self._quietUntil or now >= self._quietUntil
    for i = 1, math.min(max, #pool) do
        if pool[i].c and rearmed then self:_activate(pool[i].c, pool[i].enemy, now, pool[i].distance) end
    end
    self:_checkLook()
    local n = 0
    for _ in pairs(self._active) do n = n + 1 end
    self._why = n > 0 and string.format("%d enemy(s) fighting you streamed", n) or "no enemy fights you"
end

function EnemyWatch:_freeIndex()
    for index = 1, self:_max() do
        if not self._active[index] then return index end
    end
    return nil
end

-- (1.3.0 review) Round robin from the last one handed out, wrapping 255 to 1: a just-freed eid comes back only after
-- the others, so an old enemy's N still in flight (unreliable, it can arrive after the next O) is never taken for a
-- new enemy's. Still reused after its Z, as the spec says.
function EnemyWatch:_freeEid()
    local eid = self._nextEid
    for _ = 1, EnemyWatch.MAX_EID do
        if not self._eids[eid] then
            self._nextEid = eid % EnemyWatch.MAX_EID + 1
            return eid
        end
        eid = eid % EnemyWatch.MAX_EID + 1
    end
    return nil
end

function EnemyWatch:_activate(c, enemy, now, distance)
    local index = self:_freeIndex()
    local eid = index and self:_freeEid() -- (1.3.0 review) the round robin moves only when a place is free
    if not (index and eid) then return end
    local okMesh, mesh = pcall(meshOf, enemy)
    local meshHeld = okMesh and mesh ~= nil and self._d.finder:hold(mesh) or nil
    if not meshHeld then return end
    local e = { held = c.held, meshHeld = meshHeld, address = c.address, class = wireName(c.class),
        name = wireName(c.name), eid = eid, index = index, slot = EnemyCapture.slotFor(index), distance = distance,
        lastQualified = now, prepared = false, needRead = true, text = nil, lookSent = false, lastO = -math.huge,
        resendO = false, forceKey = true, lastKey = -math.huge, lastSent = -math.huge }
    self._active[index], self._byAddress[c.address], self._eids[eid] = e, e, e
end

-- One enemy's look signature per EVAL_MS (round robin): a change reads the look again.
function EnemyWatch:_checkLook()
    local max = self:_max()
    for _ = 1, max do
        self._signatureTurn = self._signatureTurn % math.max(1, max) + 1
        local e = self._active[self._signatureTurn]
        if e and e.text and not e.needRead then
            local enemy = self._d.finder:live(e.held)
            if not enemy then return end
            self._beat("enemy look signature")
            local ok, signature = pcall(self._d.reader.signature, self._d.reader, enemy)
            if ok and signature ~= e.signature then e.needRead = true end
            return
        end
    end
end

-- Per tick: at most one heavy step (a skeleton check or a look read), then the O resends that are due.
function EnemyWatch:_work(now)
    local busy = false
    local resend = self:_config("EnemyLookResendSeconds", 5) * 1000
    for index = 1, EnemyWatch.MAX_INDEX do
        local e = self._active[index]
        if e and not busy and not e.prepared then
            busy = self:_prepare(e)
        elseif e and not busy and e.needRead then
            busy = true
            self:_readLook(e, now)
        end
        e = self._active[index]
        -- (1.3.0 review) an asked-for resend waits until a second after this enemy's last O
        if e and e.text and not e.needRead
            and ((e.resendO and now - e.lastO >= EnemyWatch.RESEND_MIN_MS) or now - e.lastO >= resend) then
            self:_sendO(e, now)
        end
    end
end

-- The enemy's encoder slot made ready (EnemyCapture:prepare). True when it took this tick's heavy step.
function EnemyWatch:_prepare(e)
    local d = self._d
    local mesh = d.finder:live(e.meshHeld)
    if not mesh or not d.finder:live(e.held) then
        self:_drop(e)
        return false
    end
    local ok, why, refused = d.capture:prepare(e.slot, mesh)
    if ok then
        e.prepared, e.forceKey = true, true
        return true
    end
    if refused then
        self:_refuse(e, why)
        return true
    end
    if why == "waiting" then self._why = "waiting for your own drawn pose to be found, or for the next tick" end
    return false
end

-- Reads the enemy's look (signature, then the document on the same tick) and sends O when it changed.
function EnemyWatch:_readLook(e, now)
    local d = self._d
    local enemy = d.finder:live(e.held)
    local mesh = enemy and d.finder:live(e.meshHeld)
    if not mesh then return self:_drop(e) end
    e.needRead = false
    self._beat("enemy look read")
    local okSig, signature, pass = pcall(d.reader.signature, d.reader, enemy)
    local ok, doc = pcall(d.reader.read, d.reader, enemy, mesh, okSig and pass or nil)
    if not ok or type(doc) ~= "table" then
        d.log:warnOnce("enemy-look:" .. e.class, "enemy %s: its look cannot be read (%s); it is not streamed", e.class,
            ok and "no body" or tostring(doc))
        self._refusedClasses[e.class] = "its look cannot be read"
        return self:_drop(e)
    end
    e.signature = okSig and signature or nil
    local blob = Appearance.encode(doc)
    local text = Protocol.enemyLook(e.eid, e.class, e.name, blob)
    if not text then
        d.log:warnOnce("enemy-look-size:" .. e.class, "enemy %s: its look is %d KB, over the relays' %d KB; it is not "
            .. "streamed", e.class, #blob // 1024, Protocol.MAX_ENEMY_LOOK // 1024)
        self._refusedClasses[e.class] = "its look is too large"
        return self:_drop(e)
    end
    if text == e.text then return end
    if e.text then e.forceKey = true end -- a new look: the receiver rebuilds the copy, a keyframe follows
    e.text = text
    self:_sendO(e, now)
end

function EnemyWatch:_sendO(e, now)
    self._d.send(e.text, false)
    e.lastO, e.resendO, e.lookSent = now, false, true
    self.sentO = self.sentO + 1
end

-- The enemy's drawn pose does not read back as the game's: not streamed, nor any other of its class this session.
function EnemyWatch:_refuse(e, why)
    self.refused = self.refused + 1
    self._refusedClasses[e.class] = tostring(why)
    self._d.log:warnOnce("enemy-refused:" .. e.class, "enemy %s is not streamed: %s", e.class, tostring(why))
    for _, other in pairs(self._active) do
        if other.class == e.class then self:_drop(other) end
    end
end

-- Lets go of one enemy: Z when a receiver may know it (its O went out), its slot and eid free again.
function EnemyWatch:_drop(e)
    if self._active[e.index] ~= e then return end
    if e.lookSent then
        self._d.send(Protocol.enemyGone(e.eid), false)
        self.sentZ = self.sentZ + 1
    end
    self._d.capture:release(e.slot)
    self._active[e.index], self._byAddress[e.address], self._eids[e.eid] = nil, nil, nil
end

function EnemyWatch:_dropAll(why)
    for _, e in pairs(self._active) do self:_drop(e) end
    self._why = why
end

-- Once per frame (FrameHook): each active enemy's pose when due (EnemySendHz), at most one keyframe a frame (the
-- others wait a frame, so keyframes stay staggered).
function EnemyWatch:frame(now)
    if not (self._on and self._tickedAt) or now - self._tickedAt > EnemyWatch.FRAME_STALE_MS then return end
    if next(self._active) == nil then return end
    local d = self._d
    local period = 900 / self:_config("EnemySendHz", 25) -- 10% slack, as LocalBroadcast
    local keyMs = self:_config("EnemyKeyframeSeconds", 1) * 1000
    local held, keyTaken = false, false
    for index = 1, EnemyWatch.MAX_INDEX do
        local e = self._active[index]
        if e and e.prepared and e.lookSent and now - e.lastSent >= period then
            local wantKey = e.forceKey or now - e.lastKey >= keyMs
            if not (wantKey and keyTaken) then
                if not held then
                    held = true
                    -- the capture waits for the enemies' animation tasks too: only once the engine animates on this
                    -- thread (AnimationThreading, as LocalBroadcast)
                    if d.animation and not d.animation:hold(now) then return end
                end
                local mesh = d.finder:live(e.held) and d.finder:live(e.meshHeld)
                if mesh then
                    local blob, key, refused = d.capture:capture(e.slot, mesh, wantKey)
                    if blob then
                        if key then e.lastKey, e.forceKey, keyTaken = now, false, true end
                        e.lastSent = now
                        local text = Protocol.enemyPose(e.eid, blob)
                        if not text then
                            self.droppedN = self.droppedN + 1 -- over the relays' cap: they would drop it
                        elseif d.send(text, true) == false then
                            e.forceKey = true -- a dropped delta: the receiver resyncs from a keyframe (LocalBroadcast)
                        else
                            self.sentN = self.sentN + 1
                        end
                    elseif key == "prepared" then
                        e.forceKey = true
                    elseif key == "still" then
                        e.lastSent = now
                    elseif refused then
                        self:_refuse(e, key)
                    end
                end
            end
        end
    end
end

-- For coop_dump.
function EnemyWatch:stats()
    local n = 0
    for _ in pairs(self._active) do n = n + 1 end
    return { active = n, sentN = self.sentN, sentO = self.sentO, sentZ = self.sentZ, refused = self.refused,
        droppedN = self.droppedN, demand = self._on, enemyM = self._enemyM, why = self._why }
end

return EnemyWatch
