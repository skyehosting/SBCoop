-- One co-op session: the console commands' entry points and the per-tick wiring between the relay
-- connection, what we broadcast about ourselves and the remote players we show; since 1.2.0 also the
-- invite side of hosting (HostInvites, AutoAccept) and of joining by code (JoinProgress).
-- tick() runs on the game thread every Config.TickMs.
local AddressTarget = require("AddressTarget")
local CodeTarget = require("CodeTarget")
local CodeText = require("CodeText")
local Protocol = require("Protocol")

local CoopSession = {}
CoopSession.__index = CoopSession

local CLOSE_REASON = "host closed the session" -- sent to every player in Q|<reason>

local function addressOf(object)
    local ok, a = pcall(function() return object:GetAddress() end)
    return ok and type(a) == "number" and a or 0
end

-- (1.3.0) enemyStream (EnemyStream: friends' enemies shown here) and enemyWatch (EnemyWatch: your enemies streamed to
-- them) are optional: without them N/O/Z/D are ignored and the session runs as in 1.2.28.
---@param deps { native, connection, broadcast, avatar, remotes, roster: table|nil, view: (fun(): table|nil)|nil, sounds: table|nil, settings, peers, friends, autoConnect, config, log, console, net, invites, autoAccept, join, netCheck, clipboard, fallbackBody: fun(): any, frames: table|nil, watch: table|nil, cutscene: table|nil, enemyStream: table|nil, enemyWatch: table|nil }
function CoopSession.new(deps)
    return setmetatable({ _d = deps, _lastKeepalive = -1e9, _hostClients = nil, _closingHost = false, _now = 0,
        _handlers = nil }, CoopSession)
end

function CoopSession:name()
    return Protocol.cleanName(self._d.settings:get("name") or "Player")
end

-- ---- commands ------------------------------------------------------------------------------
function CoopSession:host(port)
    local d = self._d
    port = port or d.config.DefaultPort
    local running, hostPort, _, closing = d.native:hostInfo()
    if closing then return false, "the last session is still closing (up to 3 s); try again" end
    local started = false
    if not running then
        d.net:apply(true)
        local ok, err = d.native:hostStart(port, d.config.MaxHostClients, self:name())
        if not ok then return false, "could not host: " .. tostring(err) end
        self._closingHost, started = false, true -- a close that ended before the tick noticed: a new session
        running, hostPort = d.native:hostInfo()
    end
    hostPort = hostPort or port
    local ok, err = self:connect("127.0.0.1", hostPort)
    if not ok then return false, err end
    local lines = { string.format("hosting on port %d", hostPort) }
    if not d.native:hasInvites() then
        lines[1] = lines[1] .. string.format("; friends type: connect <your-ip>%s",
            hostPort == d.config.DefaultPort and "" or (":" .. hostPort))
    end
    for _, line in ipairs(started and d.invites:onHostStarted(d.native:now()) or d.invites:statusLines()) do
        lines[#lines + 1] = line
    end
    if started then
        for _, line in ipairs(d.autoAccept:onHostStarted()) do lines[#lines + 1] = line end
    end
    return true, lines
end

-- Ends the hosted session the way the host's disconnect does.
function CoopSession:stopHost()
    local running, _, clients, closing = self._d.native:hostInfo()
    if closing then return false, "your session is already closing" end
    if not running then return false, "not hosting" end
    return self:_closeHost(clients)
end

---@param auto boolean|nil  dialed by auto-connect (RelayConnection keeps it quiet)
function CoopSession:connect(host, port, auto)
    self._d.net:apply(false)
    self:_clearRemotes()
    return self._d.connection:connect(AddressTarget.new(host, port, auto))
end

-- coop_hub (1.2.26): the mod's public hub, a dedicated relay (Config.HubAddress), in its public room. -> ok, the reply
function CoopSession:hub()
    local d = self._d
    local address = tostring(d.config.HubAddress or "")
    if address == "" then
        return false, "the hub's address is not set in this build (Config.lua HubAddress): connect <ip>[:port] instead"
    end
    local host, port = Protocol.parseAddress(address, d.config.DefaultPort)
    if not host then return false, "the hub's address in Config.lua is not valid: " .. tostring(port) end
    d.connection:setRoom("", d.native:now())
    local ok, message = self:connect(host, port)
    return ok, ok and "joining the hub (its public room)..." or message
end

-- coop_room [new | join <code> | leave] (1.2.26): private rooms on a dedicated relay or the hub. -> the reply
function CoopSession:room(params, copy)
    local d = self._d
    local word = params[1] and params[1]:lower()
    local now = d.native:now()
    local connected = d.connection:id() ~= nil
    if not word then
        local room = d.connection:room()
        if not d.connection:target() then return "not connected: coop_hub joins the hub, then coop_room new makes a room" end
        return string.format("you are in %s (coop_room new: a private room; coop_room join <code>; coop_room leave)",
            room == "" and "the public room" or ("room " .. room))
    end
    if word == "leave" then
        d.connection:setRoom("", now)
        return connected and "back to the public room..." or "you will be in the public room when you connect"
    end
    local code
    if word == "new" then
        local hex = d.native.randomHex and d.native:randomHex(6) or nil
        if type(hex) ~= "string" or #hex < 12 then return "cannot make a room code with this SBCoopNet.dll" end
        code = "sbr-" .. hex:lower()
    elseif word == "join" and params[2] then
        code = Protocol.cleanRoom(params[2])
        if not code or code == "" then return "a room code is letters, digits, - and _ (at most 64)" end
    else
        return "usage: coop_room [new | join <code> | leave]"
    end
    d.connection:setRoom(code, now)
    local line = "coop_room join " .. code
    local copied = copy and copy(line)
    local reply = { string.format("your room: %s%s", code, copied and " (copied: " .. line .. ")" or "") }
    reply[#reply + 1] = word == "new" and "send it to your friends on the same relay or hub: only they can see you there"
        or "joining it..."
    if not connected then reply[#reply + 1] = "(you will be in it when you connect)" end
    return reply
end

-- coop_join / connect <invite code> (typed), or auto-connect to a p1 host. -> ok, the reply
function CoopSession:joinCode(code, auto, hostName, typed)
    local d = self._d
    if not d.native:hasInvites() then return false, d.native.MISSING end
    local kind = CodeText.kind(code)
    if kind == "reply" then return false, CodeText.explain("wrong_kind", "join") end
    if kind ~= "invite" or not CodeText.usable(code) then
        return false, "that is not an invite code (invite codes start with SBJ1-)"
    end
    -- read by the DLL first, so a typo leaves the session you are in alone
    local read, _, err = d.native:readCode(code)
    if read ~= "invite" then
        return false, "could not join by invite code: " .. (CodeText.explain(err or "wrong_kind", "join") or tostring(err))
    end
    d.net:apply(false)
    self:_clearRemotes()
    local target = CodeTarget.new(code, auto, hostName)
    local now = d.native:now()
    if typed then d.clipboard:typed("reply", now) end
    local ok, message = d.connection:connect(target)
    if ok then d.join:begin(target, now, typed) end
    return ok, message
end

-- The host ends the session for everyone; a player leaves (the last host stays saved). While our
-- session closes, a host joined meanwhile can still be left. Returns ok and the reply (a line, or lines).
function CoopSession:disconnect()
    local d = self._d
    local running, _, clients, closing = d.native:hostInfo()
    local left = "disconnected"
    if closing then
        if not d.connection:target() or d.connection:isLoopback() then
            return false, "your session is already closing"
        end
        left = "disconnected (your session is still closing)"
    elseif running then
        return self:_closeHost(clients)
    end
    local had = d.connection:forget()
    self:_clearRemotes()
    if not had then return false, "not connected" end
    local hint = d.autoConnect:leaveHint()
    return true, hint and { left, hint } or left
end

-- Our own connection goes first, so it neither hears the Q nor retries; then the host thread tells
-- every player (Q), flushes and closes. _watchHost says when it is done. An older DLL tells nobody:
-- its note says so instead of the player count.
function CoopSession:_closeHost(clients)
    local d = self._d
    local own = (d.connection:isLoopback() and d.connection:id()) and 1 or 0
    d.connection:forget()
    self:_clearRemotes()
    local ok, err, note = d.native:hostClose(CLOSE_REASON)
    if not ok then return false, "could not close your session: " .. tostring(err) end
    self._closingHost = true
    if note then return true, { "closing your session...", note } end
    return true, string.format("closing your session: telling %d player(s) to leave...", math.max((clients or 0) - own, 0))
end

function CoopSession:setName(name)
    local d = self._d
    local clean = Protocol.cleanName(name)
    d.settings:set("name", clean)
    d.settings:save()
    if d.connection:target() then
        self:_clearRemotes()
        d.connection:redial()
    end
    return clean
end

function CoopSession:toggleMirror()
    local b = self._d.broadcast
    b:setMirror(not b:mirrorOn(), self:name())
    return b:mirrorOn()
end

-- Removes the other players (the mirror stays).
function CoopSession:_clearRemotes()
    self._d.remotes:clear()
    -- (1.3.0) their enemies go with them, and with the link goes anyone's demand for ours (the relay says it again
    -- after the next welcome when someone still wants them)
    if self._d.enemyStream then self._d.enemyStream:clear() end
    if self._d.enemyWatch then self._d.enemyWatch:setDemand(false, 0) end
    if self._d.roster then self._d.roster:clear() end -- a connection change: the next welcome brings the roster again
    self._d.broadcast:restoreMirror(self:name())
end

function CoopSession:status()
    local d = self._d
    local state, lastError = d.connection:describe()
    local lines = { "SBCoop " .. tostring(d.native:version()) .. " - " .. state ..
        (d.connection:id() and (" '" .. self:name() .. "'") or "") }
    if lastError then lines[#lines + 1] = "  last error: " .. lastError end
    local running, port, clients, closing = d.native:hostInfo()
    if closing then
        lines[#lines + 1] = "  closing your session: the players are being told to leave"
    elseif running then
        lines[#lines + 1] = string.format("  hosting on port %d, %d client(s)", port, clients)
        for _, line in ipairs(d.invites:statusLines()) do lines[#lines + 1] = "  " .. line end
    end
    local joining = d.join:describe()
    if joining then lines[#lines + 1] = "  " .. joining end
    local friends = d.friends:all()
    if #friends > 0 then
        local names = {}
        for i, f in ipairs(friends) do names[i] = f.name end
        lines[#lines + 1] = string.format("  friends: %s (coop_forget <name>|all)", table.concat(names, ", "))
    end
    lines[#lines + 1] = "  " .. d.autoConnect:describe()
    local level = d.broadcast:level()
    lines[#lines + 1] = "  your level: " .. ((level and level ~= "") and level or "(none)")
    lines[#lines + 1] = "  traffic: " .. tostring(d.native:stats())
    lines[#lines + 1] = string.format("  players here: %d%s", d.remotes:count(), d.broadcast:mirrorOn() and " (mirror on)" or "")
    for _, line in ipairs(d.remotes:describe()) do lines[#lines + 1] = line end
    return lines
end

-- ---- per tick ------------------------------------------------------------------------------
function CoopSession:_on()
    if self._handlers then return self._handlers end
    local d = self._d
    self._handlers = {
        message = function(kind, f) self:_onMessage(kind, f, self._now) end,
        welcome = function()
            d.broadcast:resetSent()
            self._interestDue = true -- (1.3.0) B goes after H and L, in this tick (see tick)
            if d.roster then d.roster:clear() end -- the relay sends the whole roster again after its welcome
        end,
        dropped = function() self:_clearRemotes() end,
        connected = function(target) self:_remember(target) end,
        refused = function(target) d.peers:forgetDirect(target.host, target.port) end,
    }
    return self._handlers
end

-- Welcomed by a host on another PC: the last host for auto-connect (an invite host by its code,
-- moved to the endpoint that answered).
function CoopSession:_remember(target)
    local d = self._d
    if target.kind == "code" then
        local code = d.join:welcomed(target)
        target:moved(code)
        d.peers:setLastInviteHost(code, target.hostName or "Player")
    else
        d.peers:setLastHost(target.host, target.port)
    end
end

-- Each step beats first (the freeze recorder's breadcrumbs: constant texts, see Bootstrap).
function CoopSession:tick()
    local d = self._d
    local native = d.native
    local now = native:now()
    self._now = now
    native:beat("game console")
    d.console:flush(now)
    native:beat("auto-connect")
    d.autoConnect:tick() -- the first tick after load joins the last host
    native:beat("relay pump")
    d.connection:pump(now, self:_on())
    native:beat("join progress")
    d.join:tick(now, d.connection:target(), d.connection:id() ~= nil)
    native:beat("local player")
    local character = d.avatar:refresh()
    local online = d.connection:id() ~= nil
    -- what the game itself puts on you (its NotifyBP_SetMesh): registered once you exist, again for a new character
    if character and d.watch then
        native:beat("mesh watch")
        d.watch:ensure(character, now)
        -- the game dressed you again (the equipment menu, a respawn): what others see is read again now, not at the
        -- next full read (an outfit mod putting its own mesh back on leaves your parts looking unchanged)
        if d.watch.seen ~= self._seenMeshes then
            self._seenMeshes = d.watch.seen
            d.broadcast:refreshLook()
        end
    end
    -- your character's address, read once for the cutscene watch and sound sharing (1.2.28: each read it before)
    local address = (character and (d.cutscene or d.sounds)) and addressOf(character) or 0
    -- in one of the game's cutscenes: the others are hidden here, and we are hidden on their screens
    native:beat("cutscene")
    local cutscene = d.cutscene ~= nil and d.cutscene:update(character, now, address)
    native:beat("local broadcast")
    d.broadcast:tick(now, character, online, function(text, droppable) return d.connection:send(text, droppable) end,
        cutscene, d.cutscene ~= nil and d.cutscene:seated())
    if d.sounds then
        native:beat("sound sharing")
        d.sounds:tick(now, character, cutscene, address)
    end
    -- (1.3.0) whether we want friends' enemies, and our ranges (B): after a welcome at once (after the broadcast's L
    -- above), else only when one of the three values changed (the stream compares them; nothing is sent otherwise)
    if d.enemyStream and online then
        native:beat("enemy interest")
        -- (1.3.0 review) a forced B the link refused is forced again next tick, until it is sent
        if self._interestDue then
            self._interestDue = d.enemyStream:syncInterest(true) ~= true
        else
            d.enemyStream:syncInterest(false)
        end
    end
    if online and now - self._lastKeepalive >= d.config.KeepaliveSeconds * 1000 then
        self._lastKeepalive = now
        native:beat("keepalive")
        d.connection:send(Protocol.keepalive(), false)
    end
    native:beat("host info")
    local running, _, clients, closing = native:hostInfo()
    self:_watchHost(running, clients, closing)
    native:beat("host invites")
    d.invites:tick(now, running)
    native:beat("auto-accept")
    d.autoAccept:tick(now, running, closing)
    native:beat("net check")
    d.netCheck:tick(now)
    native:beat("remote players")
    -- nothing is built on a menu level (the broadcast's level is "" there): nobody is shown there, the mirror included.
    -- 1.2.28 (hitch audit, item 11): the world and your body mesh are read only when RemotePlayers can use them: a copy
    -- exists, and not in your cutscene (it builds and changes nothing then); the body only with a world (a build needs both)
    local world = character and not cutscene and d.remotes:count() > 0 and d.broadcast:level() ~= ""
        and d.avatar:world() or nil
    local body = world and d.fallbackBody and d.fallbackBody() or nil
    local framesDrive = d.frames ~= nil and d.frames:active(now)
    d.remotes:tick(now, world, body, framesDrive, cutscene, self:_scene(character))
    -- (1.3.0) friends' enemies: built in the same world (their senders are players here, so it is read already),
    -- after the players (a tick in which RemotePlayers built a copy builds no enemy)
    if d.enemyStream then
        native:beat("enemy copies")
        d.enemyStream:tick(now, world, cutscene == true, framesDrive)
    end
end

-- (1.3.0) Once per frame (FrameHook), after RemotePlayers:frame: moves friends' enemy copies like the players.
function CoopSession:frame(now)
    local stream = self._d.enemyStream
    if stream then stream:frame(now) end
end

-- What the copies are placed against this tick (1.2.24): your camera (off-screen copies are hidden) and, while you sit
-- in a chair, your seat (a copy sharing it is hidden).
function CoopSession:_scene(character)
    local d = self._d
    if not character then return nil end
    local scene = { margin = (tonumber(d.config.OffscreenMarginPercent) or 10) / 100,
        seatCooldownMs = (tonumber(d.config.SeatShareCooldownSeconds) or 2) * 1000 }
    -- the camera is read only when there is a copy to place (1.2.25: no call more per frame otherwise)
    if d.config.HideOffscreen ~= false and d.view and d.remotes:count() > 0 then
        if not self._toldCamera then
            self._toldCamera = true
            d.log:info("first camera read (GetCameraLocation, GetCameraRotation, GetFOVAngle)")
        end
        scene.view = d.view()
    end
    if d.cutscene and d.cutscene:seated() then
        local body = d.avatar:bodyTransform()
        scene.seat = body and body.location or nil
    end
    return scene
end

-- The host hears about every connection, even before that player reaches its level, and when a
-- graceful close is done.
function CoopSession:_watchHost(running, clients, closing)
    if self._closingHost then
        if running or closing then return end
        self._closingHost, self._hostClients = false, nil
        -- offline only when it is true: the player may have joined (or be dialing) a host meanwhile
        self._d.console:say(self._d.connection:target() and "session closed." or "session closed; you are offline.")
        return
    end
    clients = running and clients or nil
    if clients ~= self._hostClients then
        if clients and self._hostClients then
            self._d.console:say("host: %d player(s) connected, you included", clients)
        end
        self._hostClients = clients
    end
end

function CoopSession:_onMessage(kind, f, now)
    local remotes = self._d.remotes
    if kind == "P" then
        remotes:onPose(f.id, f.blob, now)
    elseif kind == "A" then
        remotes:onAppearance(f.id, f.blob)
    elseif kind == "J" then
        remotes:onJoin(f.id, f.name)
        self._d.broadcast:forceKeyframe() -- the newcomer needs a full pose
        self._d.console:say("%s joined your level", remotes:nameOf(f.id) or ("player #" .. f.id))
    elseif kind == "X" then
        local name = remotes:nameOf(f.id)
        remotes:onLeave(f.id)
        if self._d.enemyStream then self._d.enemyStream:onSenderLeft(f.id) end -- 1.3.0: and their enemies
        if name then self._d.console:say("%s left your level", name) end
    elseif kind == "S" and self._d.sounds then -- 1.2.24: their sounds, on their copy
        self._d.sounds:onSound(f.id, f.blob, now)
    elseif kind == "V" and self._d.roster then
        self._d.roster:set(f.id, f.level, f.name)
    elseif kind == "G" and self._d.roster then
        self._d.roster:remove(f.id)
    -- 1.3.0: friends' enemies (N pose, O look, Z gone) and whether anyone wants ours (D)
    elseif kind == "N" and self._d.enemyStream then
        self._d.enemyStream:onPose(f.id, f.eid, f.blob, now)
    elseif kind == "O" and self._d.enemyStream then
        self._d.enemyStream:onLook(f.id, f.eid, f.class, f.name, f.blob, now)
    elseif kind == "Z" and self._d.enemyStream then
        self._d.enemyStream:onGone(f.id, f.eid)
    elseif kind == "D" and self._d.enemyWatch then
        self._d.enemyWatch:setDemand(f.on, f.enemyM)
    end
end

return CoopSession
