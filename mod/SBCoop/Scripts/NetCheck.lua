-- coop_netcheck (spec 1.2.0 section 5): asks the DLL to measure the router (SBNet_NetCheck, on its own
-- thread), then reads SBNet_NetCheckResult every 0.25 s and prints the router verdict once it is done.
-- A result that is a flags number ("53", or "53|...") is told with NatVerdict; text is shown as it is.
local NatVerdict = require("NatVerdict")

local NetCheck = {}
NetCheck.__index = NetCheck

local POLL_MS = 250
local LIMIT_MS = 30000

---@param deps { native, console }
function NetCheck.new(deps)
    return setmetatable({ _d = deps, _since = nil, _polledAt = nil }, NetCheck)
end

-- The typed command. -> the reply
function NetCheck:start(now)
    local native = self._d.native
    if not native:hasInvites() then return native.MISSING end
    if self._since then return "the network check is still running (about 10 s)" end
    local ok, err = native:netCheck()
    if not ok then return "could not start the network check: " .. tostring(err) end
    self._since, self._polledAt = now, nil
    return "checking your router with public STUN servers (about 10 s)..."
end

local function verdict(summary)
    local flags, rest = summary:match("^%s*(%d+)%s*|?%s*(.-)%s*$")
    if flags and tonumber(flags) <= 255 then
        local text = NatVerdict.router(tonumber(flags))
        return rest ~= "" and (text .. " (" .. rest .. ")") or text
    end
    return "your router: " .. summary
end

function NetCheck:tick(now)
    if not self._since or (self._polledAt and now - self._polledAt < POLL_MS) then return end
    self._polledAt = now
    local state, summary, err = self._d.native:netCheckResult()
    if state == "done" then
        self._since = nil
        self._d.console:say("network check: %s", verdict(summary ~= "" and summary or "no result"))
    elseif state == "failed" or (state == "idle" and now - self._since >= 2000) then
        self._since = nil
        self._d.console:say("the network check failed: %s", err ~= "" and err or (summary ~= "" and summary or "no answer"))
    elseif now - self._since >= LIMIT_MS then
        self._since = nil
        self._d.console:say("the network check got no result in 30 s; try coop_netcheck again")
    end
end

return NetCheck
