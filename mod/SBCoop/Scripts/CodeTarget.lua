-- A host reached by invite code: coop_join, connect <invite code>, or a p1 last host (auto). The DLL's
-- punch dialer (SBNet_ConnectCode) keeps sending CONNECTs by itself for up to 30 min, so RelayConnection
-- dials it once and never times it out; it is dialed again only after a drop from online.
local CodeTarget = {}
CodeTarget.__index = CodeTarget

---@param code string           the invite code (as typed or saved)
---@param auto boolean|nil      dialed by auto-connect (a remembered host)
---@param hostName string|nil   the host's name when known (saved with a p1 record, or from the welcome)
function CodeTarget.new(code, auto, hostName)
    return setmetatable({ kind = "code", code = code, auto = auto == true, hostName = hostName }, CodeTarget)
end

function CodeTarget:dial(native) return native:connectCode(self.code, self.auto) end
function CodeTarget:where() return self.hostName or "the host" end
function CodeTarget:isLoopback() return false end
function CodeTarget:dialsItself() return true end

-- The welcome names the host ("<hostName>'s game"); later texts use the name.
function CodeTarget:named(hostName)
    if hostName and hostName ~= "" then self.hostName = hostName end
end

-- The code moved to the host endpoint that answered (a changed host port): later dials use it.
function CodeTarget:moved(code) self.code = code end

return CodeTarget
