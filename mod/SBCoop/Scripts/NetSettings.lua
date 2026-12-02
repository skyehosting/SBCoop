-- This install's identity and network settings (spec 1.2.0 sections 6 and 8), handed to SBCoopNet.dll
-- through SBNet_Configure before hosting or dialing. settings.txt keys (they survive updates):
--   player_id (16 hex, made once with SBNet_RandomHex(8)), invite_token (16 hex, kept from
--   SBNet_HostInvite), admission (invite|open), trusted_ranges, stun_servers, stun_change_servers,
--   client_port, auto_print_code (true|false).
-- Config.lua holds the defaults; an unset STUN list leaves the DLL's own list. A bad value is skipped
-- with one warning that does not echo it.
local NetSettings = {}
NetSettings.__index = NetSettings

local LIST_LIMIT = 512
local OFF = { ["false"] = true, off = true, no = true, ["0"] = true }

---@param deps { settings, native, config, log }
function NetSettings.new(deps)
    return setmetatable({ _d = deps }, NetSettings)
end

local function hex16(value)
    if type(value) ~= "string" or #value ~= 16 or not value:match("^%x+$") or value:match("^0+$") then return nil end
    return value:lower()
end

function NetSettings:_warnBad(key)
    self._d.log:warnOnce("netsettings:" .. key, "settings.txt: %s is not a value this version can use; ignored", key)
end

-- This install's player id, made once (SBNet_RandomHex) and saved. nil when the DLL cannot make one.
function NetSettings:playerId()
    local d = self._d
    local saved = d.settings:get("player_id")
    local id = hex16(saved)
    if id then return id end
    if saved ~= nil then self:_warnBad("player_id") end
    id = hex16(d.native:randomHex(8))
    if not id then return nil end
    d.settings:set("player_id", id)
    d.settings:save()
    return id
end

function NetSettings:admission()
    local value = tostring(self._d.settings:get("admission") or self._d.config.Admission or "invite"):lower()
    if value ~= "invite" and value ~= "open" then
        self:_warnBad("admission")
        return "invite"
    end
    return value
end

-- coop_admission invite|open: saved, and handed to the DLL at once. -> ok, error
function NetSettings:setAdmission(mode)
    self._d.settings:set("admission", mode)
    self._d.settings:save()
    return self._d.native:configure("admission", mode)
end

function NetSettings:autoPrint()
    local value = self._d.settings:get("auto_print_code")
    if value == nil then return self._d.config.AutoPrintCode ~= false end
    return not OFF[tostring(value):lower()]
end

function NetSettings:token() return hex16(self._d.settings:get("invite_token")) end

-- Keeps the token the DLL made (SBNet_HostInvite) so the invite stays the same next session.
function NetSettings:keepToken(tokenHex)
    local token = hex16(tokenHex)
    if not token or token == self:token() then return end
    self._d.settings:set("invite_token", token)
    self._d.settings:save()
end

-- coop_invite new while not hosting: the next host start makes a new token.
function NetSettings:retireToken()
    local fresh = hex16(self._d.native:randomHex(8))
    self._d.settings:set("invite_token", fresh)
    self._d.settings:save()
    if fresh then self._d.native:configure("invite_token", fresh) end
    return fresh ~= nil
end

-- trusted_ranges as given (comma-separated a.b.c.d/n), or "" (none: the default).
function NetSettings:trustedRanges()
    local value = self._d.settings:get("trusted_ranges") or self._d.config.TrustedRanges or ""
    value = tostring(value):gsub("%s+", "")
    if value ~= "" and (#value > LIST_LIMIT or not value:match("^[%d%./,]+$")) then
        self:_warnBad("trusted_ranges")
        return ""
    end
    return value
end

function NetSettings:_list(key, default)
    local value = tostring(self._d.settings:get(key) or default or ""):gsub("%s+", "")
    if value ~= "" and (#value > LIST_LIMIT or not value:match("^[%w%.%-:,]+$")) then
        self:_warnBad(key)
        return ""
    end
    return value
end

function NetSettings:clientPort()
    local value = self._d.settings:get("client_port")
    local port = math.tointeger(tonumber(value or self._d.config.ClientPort))
    if not port or port < 1024 or port > 65535 then
        if value ~= nil then self:_warnBad("client_port") end
        return math.tointeger(self._d.config.ClientPort) or 25562
    end
    return port
end

-- Hands everything to the DLL. forHosting adds the invite token. -> ok, error (an older DLL: false)
function NetSettings:apply(forHosting)
    local native = self._d.native
    if not native:hasInvites() then return false, native.MISSING end
    local values = {
        { "admission", self:admission() }, { "trusted", self:trustedRanges() },
        { "stun", self:_list("stun_servers", self._d.config.StunServers) },
        { "stun_change", self:_list("stun_change_servers", self._d.config.StunChangeServers) },
        { "client_port", tostring(self:clientPort()) }, { "player_id", self:playerId() },
    }
    if forHosting then values[#values + 1] = { "invite_token", self:token() } end
    for _, kv in ipairs(values) do
        local key, value = kv[1], kv[2]
        if value ~= nil and (value ~= "" or key == "trusted") then
            local ok, err = native:configure(key, value)
            if not ok then
                self._d.log:warnOnce("configure:" .. key, "SBCoopNet.dll refused the %s setting: %s", key, tostring(err))
            end
        end
    end
    return true
end

return NetSettings
