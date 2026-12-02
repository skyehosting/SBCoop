-- Everyone in the session and the level each is on, whatever level you are on (1.2.20): the relay's V|<id>|<level>|<name>
-- and G|<id> messages. A relay older than 1.2.20 sends neither: `heard()` stays false and only the players on your own
-- level are known (RemotePlayers). Pure Lua.
local Protocol = require("Protocol")

local SessionRoster = {}
SessionRoster.__index = SessionRoster

local MAX_ENTRIES = 64 -- more than any relay serves; bounds what a bad relay can make us keep

function SessionRoster.new()
    return setmetatable({ _entries = {}, _count = 0, _heard = false }, SessionRoster)
end

-- V: a player and its level ("" = none: a menu or a loading screen).
function SessionRoster:set(id, level, name)
    if math.type(id) ~= "integer" then return end
    if not self._entries[id] then
        if self._count >= MAX_ENTRIES then return end
        self._count = self._count + 1
    end
    self._entries[id] = { id = id, level = Protocol.cleanLevel(level), name = Protocol.cleanName(name) }
    self._heard = true
end

-- G: the player left the session.
function SessionRoster:remove(id)
    if self._entries[id] then
        self._entries[id] = nil
        self._count = self._count - 1
    end
end

-- A new connection (welcome) or none: nobody is known until the relay says.
function SessionRoster:clear()
    self._entries, self._count, self._heard = {}, 0, false
end

-- Whether this relay sends the roster at all (one entry came since the welcome).
function SessionRoster:heard() return self._heard end

function SessionRoster:get(id) return self._entries[id] end

-- Every entry, by id.
function SessionRoster:entries()
    local list = {}
    for _, e in pairs(self._entries) do list[#list + 1] = e end
    table.sort(list, function(a, b) return a.id < b.id end)
    return list
end

return SessionRoster
