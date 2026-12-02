-- The host side of invite joining (spec 1.2.0 sections 2, 3, 6 and 7):
--   * at host start: a knock for every friend seen within 30 days (SBNet_HostAllow), the invite and
--     its token kept, and, once the public address is known, the network verdict (the host's own address shown
--     whole on the console, 1.2.18) and the invite code (always, 1.2.18: also with friends remembered; never with
--     auto_print_code=false);
--   * every tick: the DLL's host events (M mapping, U no STUN answer, F greeted friend, T someone
--     tried without a code, C close finished);
--   * coop_invite [new], coop_accept, the invite for coop_code, the knocks coop_forget drops.
-- Background texts never copy a code; one printed within 10 s of the typed host command is copied. What is copied
-- is the friend's whole command line (coop_join <code>, 1.2.18), ready to paste into their console.
local CodeText = require("CodeText")
local FriendBook = require("FriendBook")
local NatVerdict = require("NatVerdict")
local Protocol = require("Protocol")

local HostInvites = {}
HostInvites.__index = HostInvites

local EVENTS_PER_TICK = 32
local PRINT_WAIT_MS = 15000 -- neither M nor U by then: the invite is printed as it is
local KNOCK_SECONDS = 30 * 86400
local MAX_TRIED, MAX_LIVE = 64, 64

---@param deps { native, net, friends, console, clipboard, codes, log, clock: fun(): number }
function HostInvites.new(deps)
    local self = setmetatable({ _d = deps }, HostInvites)
    self:_reset()
    return self
end

function HostInvites:_reset()
    self._running, self._pending, self._invite, self._error, self._shown = false, nil, nil, nil, nil
    self._mapped, self._flags, self._public, self._noStunSaid = false, nil, nil, false
    self._tried, self._triedCount, self._live, self._liveCount, self._warned = {}, 0, {}, 0, {}
end

function HostInvites:_say(fmt, ...) self._d.console:say(fmt, ...) end

-- The DLL's current invite (the mapping it knows), kept in codes.txt with its token. -> code or nil
function HostInvites:_refresh(rotate)
    local d = self._d
    local code, token, err = d.native:hostInvite(rotate)
    if not code or not CodeText.usable(code) or CodeText.kind(code) ~= "invite" then
        self._error = err or "no invite code"
        return nil
    end
    d.net:keepToken(token)
    self._invite = code
    d.codes:set("invite", code)
    return code
end

-- The host started (typed host). -> the lines for its reply
function HostInvites:onHostStarted(now)
    local d = self._d
    self:_reset()
    self._running = true
    if not d.native:hasInvites() then
        return { "invite codes are off: " .. d.native.MISSING, "friends need your address and a port forward (connect <ip>)" }
    end
    local knocked = 0
    for _, f in ipairs(d.friends:recent(d.clock(), KNOCK_SECONDS)) do
        if d.native:hostAllow(string.format("%s|%s|%s", f.id, f.pub, f.lan)) then knocked = knocked + 1 end
    end
    self:_refresh(false)
    local lines = {}
    if d.net:admission() == "open" then
        lines[#lines + 1] = "admission: open, anyone who knows your address joins (coop_admission invite turns codes on)"
    end
    local trusted = d.net:trustedRanges()
    if trusted ~= "" then
        lines[#lines + 1] = "players in " .. trusted .. " join without a code (trusted_ranges): public VPN networks such "
            .. "as Hamachi or Radmin contain strangers"
    end
    local knocking = knocked > 0 and string.format("; knocking for %d remembered friend(s)", knocked) or ""
    if not d.net:autoPrint() then
        lines[#lines + 1] = "invite: ready (coop_invite shows it)" .. knocking
    else
        self._pending = now
        d.clipboard:typed("invite", now)
        lines[#lines + 1] = "finding your public address for your invite code..." .. knocking
    end
    return lines
end

-- Every tick: the host events, and the invite printed when no answer came in time.
function HostInvites:tick(now, running)
    if not running then
        if self._running then self:_reset() end
        return
    end
    self._running = true -- also a host the DLL kept through a reload of the mod (UE4SS restarts Lua mods)
    for _ = 1, EVENTS_PER_TICK do
        local event = self._d.native:hostPoll()
        if not event then break end
        self:_onEvent(event, now)
    end
    if self._pending and now - self._pending >= PRINT_WAIT_MS then
        self:_printInvite(now, "no public address yet: this invite works on your own network for now")
    end
end

function HostInvites:_onEvent(event, now)
    if #event > 1 and event:sub(2, 2) ~= "|" then return end
    local kind, fields = event:sub(1, 1), {}
    for field in (event:sub(3) .. "|"):gmatch("([^|]*)|") do
        if #fields >= 6 then break end
        fields[#fields + 1] = field
    end
    if kind == "M" then
        self:_onMapping(fields[1], fields[2] or "", now)
    elseif kind == "U" then
        self:_onNoStun((fields[1] or ""):sub(1, 80), now)
    elseif kind == "F" then
        self:_onFriend(fields[1], fields[2], fields[3], fields[4])
    elseif kind == "T" then
        self:_onTried((fields[1] or ""):sub(1, 64))
    elseif kind == "C" then
        self._d.log:info("the session close finished (%s)", tostring(math.tointeger(tonumber(fields[1])) or "?"))
    end
end

-- Event M: the mapping was found or changed. A code already shown that changed with it is said.
function HostInvites:_onMapping(flagsText, public, now)
    local first = not self._mapped
    self._mapped, self._flags, self._public = true, math.tointeger(tonumber(flagsText)), public
    local code = self:_refresh(false)
    if first then self._d.console:sayUnmasked("your public address: %s; %s", public, NatVerdict.router(self._flags)) end
    if self._pending then return self:_printInvite(now) end
    if code and self._shown and code ~= self._shown then
        self._shown = code
        self._d.console:sayUnmasked("your invite code changed (your public address is now %s): coop_invite shows it "
            .. "(coop_code copies it)", public)
    end
end

function HostInvites:_onNoStun(reason, now)
    if self._noStunSaid then return end
    self._noStunSaid = true
    self:_say("no STUN server answered (%s): only players on your own network can join with your invite", reason)
    if self._pending then self:_printInvite(now) end
end

function HostInvites:_printInvite(now, note)
    self._pending = nil
    local code = self._invite or self:_refresh(false)
    if not code then return self:_say("could not make an invite code: %s", tostring(self._error)) end
    if note then self:_say("%s", note) end
    local copied = self._d.clipboard:offer("invite", HostInvites.joinLine(code), now)
    self._shown = code
    self:_say("your invite code: %s %s", code, copied and "(copied)" or "(coop_code copies it)")
    self:_say("%s", HostInvites.howToJoin(copied))
end

-- What the host copies for a friend: the command they paste into their console (1.2.18).
function HostInvites.joinLine(code) return "coop_join " .. code end

-- The line under the invite code: how the friend uses it, whether the command line was copied or not.
function HostInvites.howToJoin(copied)
    if copied then
        return "copied as the friend's command (coop_join + the code): send it; they paste it into their console "
            .. "and press Enter, then send you their reply code"
    end
    return "friends type coop_join and paste it; then they send you a reply code for coop_accept"
end

-- Event F: a greeted joiner with a player id becomes (or stays) a friend.
function HostInvites:_onFriend(id, name, observed, lan)
    local d = self._d
    id, name = FriendBook.validId(id), Protocol.cleanName(name)
    if not id then return end
    if id == d.net:playerId() then return self:_warnShared(id, name, true) end
    local prior = self._live[id]
    if prior and prior ~= observed then -- a second endpoint for one id while both may be live
        local _, _, clients = d.native:hostInfo()
        if (clients or 0) >= 3 then self:_warnShared(id, name, false) end
    end
    if prior or self._liveCount < MAX_LIVE then
        if not prior then self._liveCount = self._liveCount + 1 end
        self._live[id] = observed
    end
    local result = d.friends:remember(id, name, observed, lan, d.clock())
    if not result then return end
    if result.added then self:_say("remembered %s (coop_forget %s undoes it)", name, name) end
    if result.evicted then self:_say("forgot %s to make room (16 friends at most)", result.evicted) end
end

-- Two live peers with one player id (or a joiner with ours): a copied Mods folder. Once per id and session.
function HostInvites:_warnShared(id, name, ours)
    if self._warned[id] then return end
    self._warned[id] = true
    self:_say("%s and %s share one player id: a copied Mods\\SBCoop folder? On one PC delete the player_id line in "
        .. "Mods\\SBCoop\\settings.txt and restart that game.", name, ours and "you" or "another player")
end

-- Event T: someone tried without a code. Said once per (masked) IP.
function HostInvites:_onTried(masked)
    masked = CodeText.maskIps(masked)
    if masked == "" or self._tried[masked] or self._triedCount >= MAX_TRIED then return end
    self._tried[masked], self._triedCount = true, self._triedCount + 1
    self:_say("someone at %s tried to join without an invite code (coop_invite shows yours)", masked)
end

-- coop_invite [new] (typed: the code is copied). -> the reply
function HostInvites:invite(rotate, hosting)
    local d = self._d
    if not d.native:hasInvites() then return d.native.MISSING end
    if not hosting then
        if not rotate then return "not hosting: type host first (your invite code comes with it)" end
        d.net:retireToken()
        return "your old invite code is retired: host makes a new one (remembered friends need it too)"
    end
    local code = self:_refresh(rotate)
    if not code then return "could not make an invite code: " .. tostring(self._error) end
    self._pending, self._shown = nil, code
    local copied = d.clipboard:copy(HostInvites.joinLine(code))
    local lines = { (rotate and "new invite code: " or "your invite code: ") .. code .. (copied and " (copied)" or "") }
    if rotate then lines[#lines + 1] = "the old code stops working; remembered friends need the new one too" end
    if not self._mapped then lines[#lines + 1] = "(it works on your own network only until your public address is found)" end
    lines[#lines + 1] = HostInvites.howToJoin(copied)
    return lines
end

-- coop_accept <reply>, and auto-accept's copied code. -> the reply, whether they are being let in, and
-- the DLL's error when not (tag_mismatch, ...)
function HostInvites:accept(code, hosting)
    local d = self._d
    if not d.native:hasInvites() then return d.native.MISSING, false end
    if not hosting then return "not hosting: type host first", false end
    local kind = CodeText.kind(code)
    if kind == "invite" then return CodeText.explain("wrong_kind", "accept"), false, "wrong_kind" end
    if kind ~= "reply" or not CodeText.usable(code) then
        return "that is not a reply code (reply codes start with SBA1-)", false
    end
    local ok, message = d.native:hostAccept(code)
    if ok then return CodeText.maskIps(message ~= "" and message or "letting them through for 60 s"), true end
    return CodeText.explain(message, "accept") or ("could not accept that code: " .. CodeText.maskIps(message)), false,
        message
end

-- The invite for coop_code while hosting, or nil.
function HostInvites:currentCode()
    if not self._running then return nil end
    return self._invite or self:_refresh(false)
end

-- coop_forget's host side: the friends and their knocks. -> the forgotten records
function HostInvites:forget(name)
    local gone = self._d.friends:forget(name)
    if tostring(name):lower() == "all" then
        self._d.native:hostForget("all")
    else
        for _, f in ipairs(gone) do self._d.native:hostForget(f.id) end
    end
    return gone
end

-- The coop_status lines while hosting.
function HostInvites:statusLines()
    local d = self._d
    if not d.native:hasInvites() then return { "invite: not available (" .. d.native.MISSING .. ")" } end
    local lines = { self._invite and "invite: ready (coop_invite shows it)" or "invite: being made (finding your public address)" }
    if d.net:admission() == "open" then lines[#lines + 1] = "admission: open (coop_admission invite turns codes on)" end
    return lines
end

return HostInvites
