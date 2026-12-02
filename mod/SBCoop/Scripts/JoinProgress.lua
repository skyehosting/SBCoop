-- How a dial by invite code goes, told to the joiner (spec 1.2.0 sections 4 to 7), read from
-- SBNet_ClientInfo every 0.25 s while it dials:
--   * the reply code, in full on the console line and in codes.txt; copied only when the command
--     was typed less than 10 s before (else "coop_code copies it"); a changed one is said again;
--   * the router text, and the pair verdict once both sides' flags are known;
--   * "the host is answering", the one-way text (punches seen, no lock within 10 s), and the
--     3-minute no-answer text of a typed code;
--   * at the welcome: the auto-reconnect verdict, and the invite moved to the host endpoint that
--     actually answered (checked again by the DLL), for the p1 last host.
-- An auto target (a remembered host) stays quiet: its reply code is said only after a minute.
local CodeText = require("CodeText")
local InviteCodec = require("InviteCodec")
local NatVerdict = require("NatVerdict")

local JoinProgress = {}
JoinProgress.__index = JoinProgress

local POLL_MS = 250
local NO_ANSWER_MS = 180000
local ONE_WAY_MS = 10000
local AUTO_REPLY_MS = 60000
local ANSWERED = { answering = true, locked = true, connected = true }

---@param deps { native, console, clipboard, codes }
function JoinProgress.new(deps)
    return setmetatable({ _d = deps, _dial = nil }, JoinProgress)
end

-- A dial by code starts. typed: the player typed the command just now (the reply may be copied).
function JoinProgress:begin(target, now, typed)
    local invite = InviteCodec.decode(target.code, "invite")
    self._dial = { target = target, since = now, typed = typed == true, polledAt = nil, reply = nil, shown = nil,
        hostFlags = invite and invite.flags or nil, ownFlags = nil, punchedAt = nil, said = {} }
end

function JoinProgress:stop() self._dial = nil end

-- The reply code of the dial going on, or nil.
function JoinProgress:replyCode() return self._dial and self._dial.reply end

-- Runs every tick with the connection's target and whether it is welcomed.
function JoinProgress:tick(now, target, welcomed)
    if not target or not target:dialsItself() then
        self._dial = nil
        return
    end
    if welcomed then return end
    local dial = self._dial
    if not dial or dial.target ~= target then -- a redial after a drop, or auto-connect
        self:begin(target, now, false)
        dial = self._dial
    end
    if dial.polledAt and now - dial.polledAt < POLL_MS then return end
    dial.polledAt = now
    local info = self._d.native:clientInfo()
    if not info then return end
    dial.info = info
    dial.hostFlags = info.hostFlags or dial.hostFlags
    -- the DLL reports our flags as "LAN only" until STUN answers: they count once the mapping is measured
    if info.ownFlags and NatVerdict.read(info.ownFlags).mapping ~= 0 then dial.ownFlags = info.ownFlags end
    local answered = ANSWERED[info.phase] or info.punches > 0
    self:_reply(dial, info, now, answered)
    self:_verdicts(dial)
    self:_progress(dial, info, now, answered)
end

function JoinProgress:_say(fmt, ...) self._d.console:say(fmt, ...) end

function JoinProgress:_reply(dial, info, now, answered)
    local code = info.replyCode
    if CodeText.kind(code) == "reply" and CodeText.usable(code) and code ~= dial.reply then
        dial.reply = code
        self._d.codes:set("reply", code)
    end
    if not dial.reply or dial.reply == dial.shown then return end
    if dial.target.auto and (answered or now - dial.since < AUTO_REPLY_MS) then return end
    local first = dial.shown == nil
    dial.shown = dial.reply
    local copied = dial.typed and self._d.clipboard:offer("reply", dial.reply, now)
    local how = copied and "(copied)" or "(coop_code copies it)"
    local who = dial.target:where()
    if dial.target.auto then
        self:_say("%s has not let you in yet. If they are hosting, send them your reply code: %s %s", who, dial.reply, how)
    elseif first then
        self:_say("your reply code: %s %s", dial.reply, how)
        self:_say("send it to %s: they type coop_accept and paste it. Waiting for them...", who)
    else
        self:_say("your reply code changed: %s %s. Send the new one if %s has not let you in yet.", dial.reply, how, who)
    end
    local own = dial.ownFlags or info.ownFlags -- a LAN-only reply: STUN found nothing
    if own and not dial.said.router then
        dial.said.router = true
        self:_say("%s", NatVerdict.router(own))
    end
end

function JoinProgress:_verdicts(dial)
    if dial.said.pair or not dial.hostFlags or not dial.ownFlags then return end
    dial.said.pair = true
    if NatVerdict.pairFails(dial.hostFlags, dial.ownFlags) then self:_say("%s", NatVerdict.PAIR_FAILS) end
end

function JoinProgress:_progress(dial, info, now, answered)
    local who = dial.target:where()
    if answered and not dial.said.answering and not dial.target.auto then
        dial.said.answering = true
        self:_say("%s is answering: opening the way through both routers...", who)
    end
    if info.punches > 0 then dial.punchedAt = dial.punchedAt or now else dial.punchedAt = nil end
    local locked = info.phase == "locked" or info.phase == "connected"
    local oneWay = info.phase == "one_way" or info.path == "one_way"
        or (dial.punchedAt ~= nil and not locked and now - dial.punchedAt >= ONE_WAY_MS)
    if oneWay and not dial.said.oneWay then
        dial.said.oneWay = true
        self:_say("%s reaches you but your packets do not reach them (one way): their router or firewall drops them. "
            .. "Send your reply code again; if that fails, let the other one host or use a VPN.", who)
    end
    if dial.typed and not answered and not dial.said.noAnswer and now - dial.since >= NO_ANSWER_MS then
        dial.said.noAnswer = true
        self:_say("no answer from %s in 3 min: did they type coop_accept with your reply code, and is your invite their "
            .. "current one? Still trying every 15 s for 30 min (coop_disconnect stops).", who)
    end
end

-- The invite with its endpoint set to the one that answered (the public one, or the LAN one on a
-- LAN path), when the DLL reads the result as an invite; else the code unchanged.
function JoinProgress:_moved(code, info)
    local endpoint = info and info.hostEndpoint
    if not endpoint or endpoint == "" then return code end
    local moved = InviteCodec.withEndpoint(code, endpoint, info.path == "lan" and "lan" or "public")
    if not moved or moved == code then return code end
    local kind = self._d.native:readCode(moved)
    return kind == "invite" and moved or code
end

-- The welcome of a code target: says the auto-reconnect verdict once. -> the code to save
function JoinProgress:welcomed(target)
    local dial = self._dial
    local info = self._d.native:clientInfo() or (dial and dial.info)
    local code = self:_moved(target.code, info)
    if dial and dial.target == target then
        local own = dial.ownFlags or (info and info.ownFlags)
        local text = NatVerdict.reconnectText((info and info.hostFlags) or dial.hostFlags, own)
        if text then self:_say("%s", text) end
    end
    self._dial = nil
    return code
end

-- The coop_status line while dialing by code, or nil.
function JoinProgress:describe()
    local dial = self._dial
    if not dial then return nil end
    local phase = dial.info and dial.info.phase ~= "" and dial.info.phase or "starting"
    return string.format("joining by invite code: %s; reply code: %s", phase,
        dial.reply and "ready (coop_code copies it)" or "not yet")
end

return JoinProgress
