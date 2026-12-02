-- The connection to a relay: dialing a target (AddressTarget or, since 1.2.0, CodeTarget), the hello,
-- the welcome, reconnecting after a drop, and handing every other relay message to the session.
-- A Q from the relay (the host ended the session), or the REFUSE "the session is closing", forgets
-- the target: nothing is retried. The REFUSE "this host uses invite codes" ends a dial by address
-- for good. Auto targets (dialed by AutoConnect) are quiet; RetryPlan says when to dial again.
local NetLink = require("NetLink")
local Protocol = require("Protocol")
local RetryPlan = require("RetryPlan")
local CodeText = require("CodeText")

local CONNECT_TIMEOUT_MS = 10000  -- an address target without a welcome by then: tell the player what to check
local MESSAGES_PER_TICK = 400     -- read per tick; a longer backlog (a stalled game thread) takes more ticks
-- The kinds that carry a player's own things back to them if a relay ever echoed them: never handed on (1.3.0: and
-- your own enemies, N/O/Z, so you never see a copy of an enemy you are fighting yourself)
local OWN_ECHO = { A = true, P = true, N = true, O = true, Z = true }

local RelayConnection = {}
RelayConnection.__index = RelayConnection

---@param native table          NetLink
---@param log table             Log
---@param nameOf fun(): string  the player name to say hello with
---@param notify fun(fmt: string, ...)  tells the player (in-game console)
---@param autoGiveUpMinutes number|nil  how long auto targets keep trying (Config.AutoConnectGiveUpMinutes)
function RelayConnection.new(native, log, nameOf, notify, autoGiveUpMinutes)
    return setmetatable({
        _native = native, _log = log, _nameOf = nameOf, _notify = notify,
        _giveUpMinutes = tonumber(autoGiveUpMinutes) or 30,
        _target = nil,    -- AddressTarget or CodeTarget we want to be connected to
        _plan = nil,      -- the target's RetryPlan
        _retryAt = nil,
        _dialAt = nil,
        _helloSent = false,
        _id = nil,        -- our relay id once welcomed
    }, RelayConnection)
end

function RelayConnection:id() return self._id end

-- The room on a dedicated relay (1.2.26; "" = its public room). Kept across reconnects; sent at each welcome.
function RelayConnection:room() return self._room or "" end

function RelayConnection:setRoom(room, now)
    self._room = room or ""
    self._roomAskedAt, self._roomToldMissing = nil, false
    if self._id then
        self:send(Protocol.room(self._room), false)
        self._roomAskedAt = now or self._lastNow
    end
end
function RelayConnection:target() return self._target end

-- Dials a target. -> ok, the reply for the player. A code the DLL refuses at once is not kept.
function RelayConnection:connect(target)
    self:close()
    self._target = target
    self._plan = RetryPlan.new(target.auto, self._giveUpMinutes * 60000)
    self._plan:begin(self._native:now())
    local ok, message = self:_dial()
    if not ok and target:dialsItself() then self._target, self._plan = nil, nil end
    return ok, message
end

function RelayConnection:_dial()
    local t = self._target
    self._retryAt = nil
    self._helloSent, self._id = false, nil
    local ok, err = t:dial(self._native)
    local now = self._native:now()
    self._dialAt = now
    if not ok then
        if t:dialsItself() then
            return false, "could not join by invite code: " .. (CodeText.explain(err, "join") or tostring(err))
        end
        self._retryAt = now + self._plan:delay(now, false) -- the state never reaches CLOSED: retry from here
        return false, "could not connect: " .. tostring(err)
    end
    if t:dialsItself() then
        local reply = "joining by invite code: your reply code follows in a few seconds..."
        -- a text with a started dial is a warning (e.g. the client port was busy and another one is used)
        if type(err) == "string" and err ~= "" then return true, { reply, err } end
        return true, reply
    end
    return true, string.format("connecting to %s ...", t:where())
end

function RelayConnection:_where() return self._target:where() end

-- What to check when an address cannot be reached.
function RelayConnection:_hint()
    return string.format("Check the address, that an SBCoop host runs there and its firewall; over the internet ask "
        .. "the host for an invite code (coop_join). Retrying every %d s (coop_disconnect to stop)",
        RetryPlan.RETRY_MS // 1000)
end

-- Closes the socket; the target is kept, so redial() can reopen it.
function RelayConnection:close()
    self._native:disconnect()
    self._helloSent, self._id, self._retryAt, self._dialAt = false, nil, nil, nil
    -- a room asked of this link has no answer to wait for any more (review wf_ebd957df-5d3)
    self._roomAskedAt, self._roomToldMissing = nil, false
end

-- Closes and forgets the target. Returns whether there was one.
function RelayConnection:forget()
    local had = self._target ~= nil
    self:close()
    self._target, self._plan = nil, nil
    return had
end

function RelayConnection:redial()
    if not self._target then return end
    self:close()
    self._plan:begin(self._native:now())
    self:_dial()
end

function RelayConnection:send(text, droppable)
    return self._native:send(text, droppable)
end

function RelayConnection:isLoopback()
    return self._target ~= nil and self._target:isLoopback()
end

-- Runs the state machine and delivers messages. `on` holds the session's handlers:
--   message(kind, fields)  J/X/A/P (and the rest) from other players; 1.3.0: N/O/Z their enemies, D your demand
--   welcome()              we are (re)connected and must resend our state
--   dropped()              the connection was lost or the session ended
--   connected(target)      welcomed by a host on another PC (worth remembering)
--   refused(target)        an address target that uses invite codes (its d1 record is useless)
function RelayConnection:pump(now, on)
    self._lastNow = now
    if not self._target then return end
    if self._roomAskedAt and not self._roomToldMissing and now - self._roomAskedAt > 3000 then
        self._roomToldMissing, self._roomAskedAt = true, nil
        self._notify("%s has no rooms (an in-game host): rooms are on a dedicated relay such as the hub", self:_where())
    end
    -- A closed link keeps what came before the close (a Q among it) until close(), and receives
    -- nothing more. So the state is read before the messages, and a closed link is acted on only
    -- once its inbox is empty: until then the rest is read on the next ticks.
    local state, err = self._native:state()
    local gone, drained = self:_deliver(on)
    if gone or (state == NetLink.STATE_CLOSED and not drained) then return end
    if not self._id and self:_milestone(now, on) then return end
    if self._retryAt then
        if now >= self._retryAt then self:_redial(on) end
    elseif state == NetLink.STATE_CONNECTED and not self._helloSent then
        self._native:send(Protocol.hello(self._nameOf()), false)
        self._helloSent = true
    elseif state == NetLink.STATE_CLOSED then
        self:_closed(now, err, on)
    elseif not self._id and self._dialAt and not self._target:dialsItself() and now - self._dialAt >= CONNECT_TIMEOUT_MS then
        self:_timedOut(now, state)
    end
end

function RelayConnection:_redial(on)
    local ok, message = self:_dial()
    if not ok and self._target:dialsItself() then -- the DLL refused the code itself: nothing to retry
        self._notify("%s", message)
        self:forget()
        on.dropped()
    end
end

-- Hands on up to MESSAGES_PER_TICK waiting messages. -> gone (the target is gone: Q, or a refusal
-- for good), drained (the inbox was emptied).
function RelayConnection:_deliver(on)
    for _ = 1, MESSAGES_PER_TICK do
        local message = self._native:poll()
        if not message then return false, true end
        local kind, f = Protocol.parse(message)
        if kind == "W" then
            self:_welcomed(f, on)
        elseif kind == "Q" then
            self._log:info("the relay ended the session: %s", f.reason)
            self:_ended(on)
            return true
        elseif kind == "E" then
            self._notify("the relay refused us: %s", f.reason:sub(1, 160))
            if f.reason:find("protocol", 1, true) then -- retrying cannot help
                self:forget()
                return true
            end
        elseif kind == "M" then
            self._roomAskedAt = nil
            self._notify("you are in %s on %s (%d player(s) there)", f.room == "" and "the public room"
                or ("room " .. f.room), self:_where(), f.count or 1)
        elseif kind and kind ~= "K" and not (OWN_ECHO[kind] and f.id == self._id) then
            on.message(kind, f)
        end
    end
    return false, false
end

-- The host ended the session (Q, or REFUSE "the session is closing"): forget it, never retry.
function RelayConnection:_ended(on)
    self._notify("%s closed the session. You are offline; coop_reconnect joins again once they host.", self:_where())
    self:forget()
    on.dropped()
end

-- REFUSE "this host uses invite codes": dialing it by address cannot work.
function RelayConnection:_inviteOnly(on)
    local target = self._target
    self._notify("%s uses invite codes: ask them for one, then coop_join <code>.%s", self:_where(),
        target.auto and " Auto-connect to it ended." or "")
    self:forget()
    on.dropped()
    if on.refused then on.refused(target) end
end

function RelayConnection:_welcomed(f, on)
    local t = self._target
    local motd = Protocol.cleanLevel(f.motd):sub(1, 64)
    self._id = f.id
    self._plan:welcomed()
    if t:dialsItself() then
        local host = motd:match("^(.+)'s game$")
        t:named(host and Protocol.cleanName(host) or nil)
        self._notify("connected to %s as #%d (by invite code)", motd ~= "" and motd or t:where(), f.id)
    else
        self._notify("connected to %s as #%d (%s)", t:where(), f.id, motd ~= "" and motd or "relay")
    end
    on.welcome()
    if (self._room or "") ~= "" then -- back in the room it was in (1.2.26)
        self:send(Protocol.room(self._room), false)
        self._roomAskedAt = self._lastNow
    end
    if on.connected and not t:isLoopback() then on.connected(t) end
end

-- Auto targets: the reminder a minute in (address targets: a code dial has its own texts), and
-- giving up. Returns true when it gave up.
function RelayConnection:_milestone(now, on)
    local step = self._plan:milestone(now)
    if step == "remind" and not self._target:dialsItself() then
        self._notify("%s is not answering (not hosting yet?). Still trying every %d s for %g min.", self:_where(),
            RetryPlan.AUTO_RETRY_MS // 1000, self._giveUpMinutes)
    elseif step == "give up" then
        self._notify("%s did not answer for %g min; auto-connect stopped. coop_reconnect tries again.", self:_where(),
            self._giveUpMinutes)
        self:forget()
        on.dropped()
        return true
    end
    return false
end

-- The link closed. A refusal for good ends the dial. From online: say so and reconnect soon. A typed
-- code dial that never got in ends (the DLL tried for 30 min). Else: said when it is news, retried.
function RelayConnection:_closed(now, err, on)
    local reason = tostring(err or "")
    if reason:find("the session is closing", 1, true) then return self:_ended(on) end
    if reason:find("uses invite codes", 1, true) then return self:_inviteOnly(on) end
    local plan, target = self._plan, self._target
    local wasOnline = self._id ~= nil
    if not wasOnline and target:dialsItself() and not target.auto then
        self._notify("could not join %s by invite code: %s. coop_join <code> tries again.", self:_where(), reason)
        self:forget()
        on.dropped()
        return
    end
    if wasOnline then
        plan:begin(now)
        plan:isNews(err)
        self._notify("lost the connection (%s); reconnecting...", reason)
    elseif plan:isNews(err) then
        if plan.auto then
            self._notify("%s did not answer yet (%s); still trying.", self:_where(), reason)
        else
            self._notify("could not connect: %s. %s", reason, self:_hint())
        end
    end
    self:close()
    on.dropped()
    self._retryAt = now + plan:delay(now, wasOnline)
end

-- No welcome within CONNECT_TIMEOUT_MS: say what to check (when it is news), then retry.
function RelayConnection:_timedOut(now, state)
    local plan = self._plan
    if plan:isNews("timeout:" .. tostring(state)) then
        local seconds = CONNECT_TIMEOUT_MS // 1000
        if plan.auto then
            self._notify("%s did not answer yet (nothing in %d s); still trying.", self:_where(), seconds)
        elseif state == NetLink.STATE_CONNECTED then
            self._notify("reached %s but nothing answered in %d s: is an SBCoop host running there?", self:_where(),
                seconds)
        else
            self._notify("could not reach %s within %d s. %s", self:_where(), seconds, self:_hint())
        end
    end
    self:close()
    self._retryAt = now + plan:delay(now, false)
end

-- "connected to 1.2.3.4:25560 as #3" style summary, plus the last error when closed.
function RelayConnection:describe()
    local state, err = self._native:state()
    local names = { [0] = "offline", "connecting", "connected", "connection closed" }
    local t = self._target
    local target = t and (" to " .. t:where() .. (t:dialsItself() and " (invite code)" or "")
        .. ((t.auto and not self._id) and " (auto-connect)" or "")) or ""
    local line = (names[state] or "?") .. target .. (self._id and (" as #" .. self._id) or "")
    local lastError = (state == NetLink.STATE_CLOSED and err and err ~= "") and err or nil
    return line, lastError
end

return RelayConnection
