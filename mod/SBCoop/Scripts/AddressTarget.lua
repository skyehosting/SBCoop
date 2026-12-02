-- A host reached by its address: connect <ip>[:port], the host's own loopback connection, or a d1
-- last host. RelayConnection retries it every 5 s and times out a dial that gets no welcome in 10 s.
local AddressTarget = {}
AddressTarget.__index = AddressTarget

---@param auto boolean|nil  dialed by auto-connect
function AddressTarget.new(host, port, auto)
    return setmetatable({ kind = "address", host = host, port = port, auto = auto == true }, AddressTarget)
end

function AddressTarget:dial(native) return native:connect(self.host, self.port) end
function AddressTarget:where() return string.format("%s:%d", self.host, self.port) end
function AddressTarget:isLoopback()
    return self.host == "127.0.0.1" or self.host == "localhost" or self.host == "::1"
end
-- The DLL keeps dialing a code target by itself; an address target is redialed by RelayConnection.
function AddressTarget:dialsItself() return false end

return AddressTarget
