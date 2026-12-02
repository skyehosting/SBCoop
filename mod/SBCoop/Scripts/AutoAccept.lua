-- Auto-accept (spec 1.2.0 section 7; operator 2026-11-28: "add a layer to automatically approve"). While
-- hosting (not closing) with invite admission, SBCoopNet.dll watches this PC's clipboard and hands over a
-- reply code copied there (SBNet_ClipboardReply; no other clipboard text ever reaches Lua). It is accepted
-- through the same path as coop_accept paste, so it lets in nobody that command would not: it removes the
-- typing, not the check. The code let in last is ignored when it comes again within SAME_COPY_MS (the same
-- copy, written to the clipboard twice by its program); copied again later, it is a new copy (a friend's
-- retry sends the same code) and accepted again, which restarts the 60 s of letting them through. A refused
-- code is tried again whenever it is copied again. On by default; coop_autoaccept on|off is saved in
-- settings.txt as auto_accept=true|false. CoopSession ticks it and adds its line to host's reply.
local AutoAccept = {}
AutoAccept.__index = AutoAccept

local KEY = "auto_accept"
local OFF = { ["false"] = true, off = true, no = true, ["0"] = true }
local SAME_COPY_MS = 10000

local ON_TEXT = "auto-accept is on: copy a friend's reply code and they are let in (coop_autoaccept off turns it off)"
local NEEDS_DLL = "the SBCoopNet.dll of this SBCoop version (reinstall SBCoop): until then, copy a friend's reply "
    .. "code and type coop_accept paste"
local OLD_DLL = "auto-accept needs " .. NEEDS_DLL
local OPEN = "admission is open, so nobody needs accepting (coop_admission invite turns invite codes back on)"
local NO_WATCH = "auto-accept could not watch the clipboard: copy a friend's reply code and type coop_accept paste"
local LET_IN = "auto-accept: letting in the friend whose reply code you copied (%s)"
local FOREIGN = "auto-accept: the reply code you copied is for another invite (an older one, or another host's): "
    .. "ask for a new one"

---@param deps { native, invites, net, settings, config, console }
function AutoAccept.new(deps)
    -- _watching nil: what the DLL does is not known yet (a reload of the mod may find it watching)
    return setmetatable({ _d = deps, _hosting = false, _watching = nil, _last = nil, _lastAt = nil, _oldSaid = false,
        _failSaid = false }, AutoAccept)
end

function AutoAccept:isOn()
    local value = self._d.settings:get(KEY)
    if value == nil then return self._d.config.AutoAccept ~= false end
    return not OFF[tostring(value):lower()]
end

-- Why a host would not watch although auto-accept is on (an older DLL, open admission), or nil.
function AutoAccept:_blocked()
    local d = self._d
    if not d.native:hasInvites() then return d.native.MISSING end
    if not d.native:hasClipboardWatch() then return "it needs " .. NEEDS_DLL end
    if d.net:admission() == "open" then return OPEN end
    return nil
end

-- Whether a host watches: auto-accept on, invite admission (open needs nobody accepted), a DLL that can.
function AutoAccept:_wanted()
    return self:isOn() and self:_blocked() == nil
end

-- The host started (typed host). -> the lines for its reply: auto-accept is told once per host start, and a
-- DLL without the watch once per launch.
function AutoAccept:onHostStarted()
    local d = self._d
    if not self:isOn() or not d.native:hasInvites() or d.net:admission() == "open" then return {} end
    if d.native:hasClipboardWatch() then return { ON_TEXT } end
    if self._oldSaid then return {} end
    self._oldSaid = true
    return { OLD_DLL }
end

-- Every tick (now: SBNet_Now, ms): the watch is on exactly while a host that wants it is hosting and not
-- closing, and a reply code the DLL kept is accepted.
function AutoAccept:tick(now, running, closing)
    local hosting = running == true and closing ~= true
    if hosting ~= self._hosting then
        self._hosting, self._last = hosting, nil -- a new host session has let nobody in yet
    end
    local want = hosting and self:_wanted()
    if want ~= self._watching then
        self._watching = want
        if not self._d.native:clipboardWatch(want) and want and not self._failSaid then
            self._failSaid = true
            self._d.console:say("%s", NO_WATCH)
        end
    end
    if not want then return end
    local code = self._d.native:clipboardReply()
    if code and not (code == self._last and now - self._lastAt < SAME_COPY_MS) then self:_accept(code, now) end
end

function AutoAccept:_accept(code, now)
    local console = self._d.console
    local text, ok, err = self._d.invites:accept(code, true)
    if ok then
        self._last, self._lastAt = code, now
        return console:say(LET_IN, text)
    end
    if err == "tag_mismatch" then return console:say("%s", FOREIGN) end
    console:say("auto-accept: %s", text)
end

-- coop_autoaccept on|off: saved; the watch follows at the next tick. -> the reply
function AutoAccept:set(on)
    self._d.settings:set(KEY, on and "true" or "false")
    self._d.settings:save()
    if not on then return "auto-accept off (saved): after you copy a friend's reply code, type coop_accept paste" end
    local blocked = self:_blocked()
    if blocked then return "auto-accept on (saved), but " .. blocked end
    return "auto-accept on (saved): while you host, a friend's reply code you copy lets them in"
end

-- coop_autoaccept with no word.
function AutoAccept:describe()
    if not self:isOn() then return "auto-accept: off (coop_autoaccept on turns it on)" end
    local blocked = self:_blocked()
    if blocked then return "auto-accept: on, but " .. blocked end
    return "auto-accept: on (while you host, a friend's reply code you copy lets them in)"
end

return AutoAccept
