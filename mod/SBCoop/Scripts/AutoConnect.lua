-- Auto-connect: when the game starts it joins the last host it was in (PeerBook), quietly, as an
-- auto target of RelayConnection: by address for a d1 record, by invite code for a p1 record (1.2.0).
-- On by default; the toggle is saved in settings.txt as auto_connect=on|off (coop_autoconnect).
-- coop_reconnect dials the last host whatever the toggle says.
local AutoConnect = {}
AutoConnect.__index = AutoConnect

local KEY = "auto_connect"
local OFF = { off = true, ["false"] = true, ["0"] = true, no = true }

---@param deps { settings, peers, connection, native, console, date: fun(format: string, time: integer): string, dial: fun(host: string, port: integer, auto: boolean): boolean, string, dialCode: fun(code: string, auto: boolean, hostName: string): boolean, string }
function AutoConnect.new(deps)
    return setmetatable({ _d = deps, _launched = false, _hinted = false }, AutoConnect)
end

local function where(last)
    if last.kind == "invite" then return last.hostName end
    return string.format("%s:%d", last.host, last.port)
end

local function how(last) return last.kind == "invite" and ", by invite code" or "" end

function AutoConnect:_dial(last, auto)
    if last.kind == "invite" then return self._d.dialCode(last.code, auto, last.hostName) end
    return self._d.dial(last.host, last.port, auto)
end

function AutoConnect:isOn()
    local value = self._d.settings:get(KEY)
    return value == nil or not OFF[tostring(value):lower()]
end

-- Runs every tick; the first one after load dials the last host when we are on, idle and not hosting.
function AutoConnect:tick()
    if self._launched then return end
    self._launched = true
    local d = self._d
    if not self:isOn() or d.connection:target() or d.native:hostInfo() then return end
    local last = d.peers:lastHost()
    if not last then return end
    d.console:say("auto-connecting to %s (your last host%s)... coop_autoconnect off stops this.", where(last), how(last))
    local ok, message = self:_dial(last, true)
    if not ok then d.console:say("%s", tostring(message)) end
end

-- coop_autoconnect on|off: saved for the next launch; off also stops an auto-connect still dialing.
function AutoConnect:set(on)
    local d = self._d
    d.settings:set(KEY, on and "on" or "off")
    d.settings:save()
    local last = d.peers:lastHost()
    if on then
        return "auto-connect on (saved): at launch you join your last host, "
            .. (last and where(last) or "once you have one (join someone first)")
    end
    local target = d.connection:target()
    if target and target.auto and not d.connection:id() then
        d.connection:forget()
        return string.format("auto-connect off (saved): stopped dialing %s; coop_reconnect joins it later", target:where())
    end
    return "auto-connect off (saved): you join nobody at launch; coop_reconnect joins your last host"
end

-- coop_reconnect: dials the last host now. -> ok, message
function AutoConnect:reconnect()
    local last = self._d.peers:lastHost()
    if not last then return false, "no last host yet: join someone first" end
    return self:_dial(last, false)
end

-- The coop_status line.
function AutoConnect:describe()
    if not self:isOn() then return "auto-connect: off" end
    local last = self._d.peers:lastHost()
    if not last then return "auto-connect: on (no last host yet)" end
    local ok, seen = pcall(self._d.date, "%Y-%m-%d %H:%M", last.seen)
    return string.format("auto-connect: on (last host: %s%s, seen %s)", where(last), how(last), ok and tostring(seen) or "?")
end

-- Said once per launch when a player leaves a host: the next launch brings them back.
function AutoConnect:leaveHint()
    if self._hinted or not self:isOn() or not self._d.peers:lastHost() then return nil end
    self._hinted = true
    return "auto-connect stays on for your next launch (coop_autoconnect off to stop it)."
end

return AutoConnect
