-- SBCoop wire protocol v2 (docs/PROTOCOL.md): building and parsing relay messages. Pure Lua.
local Protocol = { VERSION = 2, MAX_NAME = 24, MAX_LEVEL = 128, MAX_REASON = 64, MAX_ROOM = 64 }

-- Printable ASCII without '|', trimmed and cut to `limit`.
local function clean(text, limit)
    text = tostring(text or ""):gsub("[^\32-\126]", ""):gsub("|", ""):gsub("^%s+", ""):gsub("%s+$", "")
    if #text > limit then text = text:sub(1, limit) end
    return text
end

function Protocol.cleanName(name)
    local n = clean(name, Protocol.MAX_NAME)
    return n ~= "" and n or "Player"
end

function Protocol.cleanLevel(level)
    return clean(level, Protocol.MAX_LEVEL)
end

function Protocol.hello(name) return "H|" .. Protocol.VERSION .. "|" .. Protocol.cleanName(name) end
function Protocol.level(level) return "L|" .. Protocol.cleanLevel(level) end
function Protocol.appearance(blob) return "A|" .. blob end
function Protocol.pose(blob) return "P|" .. blob end
function Protocol.sound(blob) return "S|" .. blob end -- 1.2.24: the sounds the game started on you this frame
-- 1.2.26: join a room on a dedicated relay ("" = its public room); a room name is letters, digits, - and _ only
function Protocol.cleanRoom(room)
    local r = tostring(room or ""):lower()
    if #r > Protocol.MAX_ROOM or not r:match("^[%w%-_]*$") then return nil end
    return r
end
function Protocol.room(room) return "R|" .. (Protocol.cleanRoom(room) or "") end
function Protocol.keepalive() return "K" end

-- ---- enemy streaming (1.3.0) ----------------------------------------------------------------------
-- B tells the relay whether you want friends' enemies and your two ranges; N/O/Z carry one of your enemies (its pose,
-- its look, its going) to the peers that want them; D tells you whether anyone does. Older relays and mods drop these
-- kinds (parse returns nil for a kind it does not know), so a newer peer is never refused for them.
Protocol.MAX_ENEMY_POSE = 24 * 1024  -- N, the whole message: the relays drop a longer one
Protocol.MAX_ENEMY_LOOK = 32 * 1024  -- O, the whole message
Protocol.MAX_ENEMY_TEXT = 96         -- an enemy's class or object name: letters, digits and _ only
Protocol.MIN_RANGE_M, Protocol.MAX_RANGE_M = 1, 200

-- An enemy id: 1..255, chosen by its sender (reused after Z).
local function isEid(eid) return math.type(eid) == "integer" and eid >= 1 and eid <= 255 end

-- A class short name or object name as the wire carries it (CH_M_NA_34_Blueprint_C_2147471384).
local function isEnemyText(text)
    return type(text) == "string" and #text >= 1 and #text <= Protocol.MAX_ENEMY_TEXT and text:match("^[%w_]+$") ~= nil
end
Protocol.isEnemyText = isEnemyText

local function metres(m)
    m = math.floor((tonumber(m) or Protocol.MIN_RANGE_M) + 0.5)
    return math.max(Protocol.MIN_RANGE_M, math.min(Protocol.MAX_RANGE_M, m))
end

-- B|<on 0|1>|<friendM>|<enemyM>: whole metres 1-200 (the relays compare them with distances; a tenth of a metre
-- changes nothing there).
function Protocol.interest(on, friendM, enemyM)
    return "B|" .. (on and "1" or "0") .. "|" .. metres(friendM) .. "|" .. metres(enemyM)
end

-- N|<eid>|<poseBlob>, or nil when the eid is bad or the message would be over MAX_ENEMY_POSE.
function Protocol.enemyPose(eid, blob)
    if not isEid(eid) or type(blob) ~= "string" then return nil end
    local text = "N|" .. eid .. "|" .. blob
    if #text > Protocol.MAX_ENEMY_POSE then return nil end
    return text
end

-- O|<eid>|<class>|<name>|<appearanceBlob>, or nil (a bad eid, class or name, or over MAX_ENEMY_LOOK).
function Protocol.enemyLook(eid, class, name, blob)
    if not isEid(eid) or not isEnemyText(class) or not isEnemyText(name) or type(blob) ~= "string" then return nil end
    local text = "O|" .. eid .. "|" .. class .. "|" .. name .. "|" .. blob
    if #text > Protocol.MAX_ENEMY_LOOK then return nil end
    return text
end

-- Z|<eid>, or nil for a bad eid.
function Protocol.enemyGone(eid)
    if not isEid(eid) then return nil end
    return "Z|" .. eid
end

-- "<digits>" -> an integer within lo..hi, else nil.
local function intIn(text, lo, hi)
    if type(text) ~= "string" or not text:match("^%d+$") or #text > 10 then return nil end
    local v = tonumber(text)
    if v < lo or v > hi then return nil end
    return math.tointeger(v)
end

-- N|<sender>|<eid>|<blob>, O|<sender>|<eid>|<class>|<name>|<blob>, Z|<sender>|<eid> -> kind, fields | nil.
-- N comes many times a second from each enemy: its blob is cut out once, like P's.
local function parseEnemy(kind, message)
    local bar1 = message:find("|", 3, true)
    if not bar1 then return nil end
    local id = intIn(message:sub(3, bar1 - 1), 0, 0x7fffffff)
    if not id then return nil end
    local bar2 = message:find("|", bar1 + 1, true)
    if kind == "Z" then
        if bar2 then return nil end
        local eid = intIn(message:sub(bar1 + 1), 1, 255)
        if not eid then return nil end -- one nil, as for every other junk message
        return "Z", { id = id, eid = eid }
    end
    if not bar2 then return nil end
    local eid = intIn(message:sub(bar1 + 1, bar2 - 1), 1, 255)
    if not eid then return nil end
    if kind == "N" then
        if bar2 == #message or #message - bar2 > Protocol.MAX_ENEMY_POSE then return nil end
        return "N", { id = id, eid = eid, blob = message:sub(bar2 + 1) }
    end
    local class, name, blob = message:sub(bar2 + 1):match("^([^|]*)|([^|]*)|(.*)$")
    if not class or not isEnemyText(class) or not isEnemyText(name) or #blob > Protocol.MAX_ENEMY_LOOK then return nil end
    return "O", { id = id, eid = eid, class = class, name = name, blob = blob }
end

-- Parses a relay -> client message. Returns kind and a table of fields, or nil for junk.
function Protocol.parse(message)
    if type(message) ~= "string" or message == "" then return nil end
    local kind = message:sub(1, 1)
    if kind == "K" then return "K", {} end
    if message:sub(2, 2) ~= "|" then return nil end
    if kind == "A" or kind == "P" or kind == "S" then
        -- (1.2.28) "^(%d+)|(.*)$" found in place: the blob is copied once, not twice (a P message is several KB and
        -- comes 60 times a second from every player)
        local bar = message:find("|", 3, true)
        if not bar then return nil end
        local id = message:sub(3, bar - 1)
        if not id:match("^%d+$") then return nil end
        return kind, { id = tonumber(id), blob = message:sub(bar + 1) }
    end
    if kind == "N" or kind == "O" or kind == "Z" then return parseEnemy(kind, message) end -- 1.3.0
    local rest = message:sub(3)
    if kind == "W" then
        local id, proto, motd = rest:match("^(%d+)|(%d+)|?(.*)$")
        if not id then return nil end
        return "W", { id = tonumber(id), proto = tonumber(proto), motd = motd }
    elseif kind == "E" then
        return "E", { reason = rest }
    elseif kind == "Q" then -- the session is over: do not reconnect
        return "Q", { reason = clean(rest, Protocol.MAX_REASON) }
    elseif kind == "J" then
        local id, name = rest:match("^(%d+)|(.*)$")
        if not id then return nil end
        return "J", { id = tonumber(id), name = name }
    elseif kind == "X" then
        local id = rest:match("^(%d+)$")
        if not id then return nil end
        return "X", { id = tonumber(id) }
    elseif kind == "M" then -- 1.2.26: the room you are in on a dedicated relay, and how many are in it
        local room, count = rest:match("^([^|]*)|(%d+)$")
        if not room then return nil end
        return "M", { room = clean(room, Protocol.MAX_ROOM), count = tonumber(count) }
    elseif kind == "V" then -- the session's roster (1.2.20): a player and its level, whatever level you are on
        local id, level, name = rest:match("^(%d+)|([^|]*)|(.*)$")
        if not id then return nil end
        return "V", { id = tonumber(id), level = level, name = name }
    elseif kind == "G" then -- the roster: a player left the session
        local id = rest:match("^(%d+)$")
        if not id then return nil end
        return "G", { id = tonumber(id) }
    elseif kind == "D" then -- 1.3.0: whether someone near you wants your enemies, and the largest enemy range wanted
        local on, m = rest:match("^([01])|(%d+)$")
        local enemyM = m and intIn(m, 0, Protocol.MAX_RANGE_M)
        if not enemyM then return nil end
        return "D", { on = on == "1", enemyM = enemyM }
    end
    return nil
end

-- "1.2.3.4", "1.2.3.4:25561", "host.name:25561", "[::1]:25561" -> host, port | nil, error
function Protocol.parseAddress(text, defaultPort)
    text = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if text == "" then return nil, "no address given" end
    local host, port = text:match("^%[([%x:]+)%]:?(%d*)$")
    if not host then
        local colons = select(2, text:gsub(":", ""))
        if colons > 1 then
            host, port = text, "" -- bare IPv6
        else
            host, port = text:match("^([^:]+):?(%d*)$")
        end
    end
    if not host or host == "" or not host:match("^[%w%.%-:]+$") then return nil, "bad address '" .. text .. "'" end
    local p = tonumber(port ~= "" and port or defaultPort)
    if not p or p < 1 or p > 65535 or p % 1 ~= 0 then return nil, "bad port '" .. tostring(port) .. "'" end
    return host, math.floor(p)
end

return Protocol
