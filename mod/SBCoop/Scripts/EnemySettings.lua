-- Enemy streaming's switch, key and ranges (1.2.27), kept in settings.txt so they come back after a restart:
--   enemy_stream=on|off        off by default (Config.EnemyStreaming)
--   enemy_key=<key name>       the key that toggles it (none: no key)
--   enemy_range_friend=<m>     a friend's enemies show only while the friend is this close to you (default 20)
--   enemy_range_enemy=<m>      and only the enemies this close to that friend (default 20)
--   enemy_opacity=<0-100>      (1.3.0) how friends' enemy copies are drawn: 100 as they are, 0 not at all (default 100)
local EnemySettings = {}
EnemySettings.__index = EnemySettings

EnemySettings.ON = "enemy_stream"
EnemySettings.KEY = "enemy_key"
EnemySettings.RANGES = { friend = "enemy_range_friend", enemy = "enemy_range_enemy" }
EnemySettings.OPACITY = "enemy_opacity"
EnemySettings.MIN_M, EnemySettings.MAX_M = 1, 200

---@param deps { settings: table, config: table }
function EnemySettings.new(deps)
    return setmetatable({ _d = deps }, EnemySettings)
end

function EnemySettings:enabled()
    local v = self._d.settings:get(EnemySettings.ON)
    if v == "on" then return true end
    if v == "off" then return false end
    return self._d.config.EnemyStreaming == true
end

function EnemySettings:setEnabled(on)
    self._d.settings:set(EnemySettings.ON, on and "on" or "off")
    self._d.settings:save()
end

-- The bound key's name, or nil.
function EnemySettings:key()
    local v = self._d.settings:get(EnemySettings.KEY)
    if type(v) ~= "string" or v == "" then return nil end
    return v
end

function EnemySettings:setKey(name)
    self._d.settings:set(EnemySettings.KEY, name or "")
    self._d.settings:save()
end

local function clamp(m)
    return math.max(EnemySettings.MIN_M, math.min(EnemySettings.MAX_M, m))
end

-- "friend" or "enemy" -> metres.
function EnemySettings:range(which)
    local v = tonumber(self._d.settings:get(EnemySettings.RANGES[which]))
    if not v then
        v = tonumber(which == "friend" and self._d.config.EnemyFriendRangeMeters or self._d.config.EnemyRangeMeters) or 20
    end
    return clamp(v)
end

-- -> the metres kept, or nil and why.
function EnemySettings:setRange(which, metres)
    if not EnemySettings.RANGES[which] then return nil, "usage: coop_enemyrange friend|enemy <metres>" end
    local m = tonumber(metres)
    if not m or m ~= m or m < EnemySettings.MIN_M or m > EnemySettings.MAX_M then
        return nil, string.format("a range is %d to %d metres", EnemySettings.MIN_M, EnemySettings.MAX_M)
    end
    m = math.floor(m * 10 + 0.5) / 10
    self._d.settings:set(EnemySettings.RANGES[which], string.format("%g", m))
    self._d.settings:save()
    return m
end

-- (1.3.0) How friends' enemy copies are drawn, 0-100 (a whole number): the saved one, else Config.EnemyOpacity.
function EnemySettings:opacity()
    local v = tonumber(self._d.settings:get(EnemySettings.OPACITY))
    if not v or v ~= v then v = tonumber(self._d.config.EnemyOpacity) or 100 end
    return math.max(0, math.min(100, math.floor(v + 0.5)))
end

-- -> the opacity kept, or nil and why.
function EnemySettings:setOpacity(value)
    local v = tonumber(value)
    if not v or v ~= v or v < 0 or v > 100 then return nil, "an opacity is 0 to 100" end
    v = math.floor(v + 0.5)
    self._d.settings:set(EnemySettings.OPACITY, tostring(v))
    self._d.settings:save()
    return v
end

function EnemySettings:describe()
    local opacity = self:opacity()
    return {
        string.format("enemy streaming: %s (saved)", self:enabled() and "on" or "off"),
        string.format("  toggle key: %s (coop_enemykey <key> | none)", self:key() or "none"),
        string.format("  shown while a friend is within %g m of you, for their enemies within %g m of them "
            .. "(coop_enemyrange friend|enemy <metres>)", self:range("friend"), self:range("enemy")),
        string.format("  friends' enemies drawn at %d%% opacity%s (coop_enemyopacity <0-100>)", opacity,
            opacity == 0 and ": hidden" or ""),
    }
end

return EnemySettings
