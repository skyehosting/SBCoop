-- The players who joined this host (spec 1.2.0 section 6), kept in settings.txt as
--   friend_<n>=f1|<playerIdHex>|<name>|<public ip:port>|<lan ip:port>|<seenUnix>
-- keyed by player id (the name is only shown), at most 16: a 17th evicts the one seen longest ago.
-- A change of the seen time alone is written at most once a minute per friend. Junk is ignored with
-- one warning that never echoes the value.
local Protocol = require("Protocol")
local InviteCodec = require("InviteCodec")

local FriendBook = {}
FriendBook.__index = FriendBook

local PREFIX = "friend_"
local MAX_FRIENDS = 16
local SEEN_WRITE_SECONDS = 60

---@param settings table       Settings
---@param log table            Log
---@param clock fun(): number  wall clock in Unix seconds (os.time)
function FriendBook.new(settings, log, clock)
    return setmetatable({ _settings = settings, _log = log, _clock = clock, _list = nil, _seenWritten = {} }, FriendBook)
end

-- 16 hex digits, not all zero (zero = no player id). -> the id in lower case, or nil.
function FriendBook.validId(id)
    if type(id) ~= "string" or #id ~= 16 or not id:match("^%x+$") or id:match("^0+$") then return nil end
    return id:lower()
end

local function endpoint(text)
    if text == nil or text == "" or text == "0.0.0.0:0" then return "" end
    return InviteCodec.splitEndpoint(text) and text or nil
end

local function parse(text)
    local id, name, pub, lan, seen = tostring(text):match("^f1|(%x+)|([^|]*)|([^|]*)|([^|]*)|(%d+)$")
    id = FriendBook.validId(id)
    pub, lan = endpoint(pub), endpoint(lan)
    if not id or not pub or not lan or #seen > 12 then return nil end
    return { id = id, name = Protocol.cleanName(name), pub = pub, lan = lan, seen = tonumber(seen) }
end

function FriendBook:_friends()
    if self._list then return self._list end
    local byId, junk = {}, false
    for _, key in ipairs(self._settings:keys(PREFIX)) do
        local f = parse(self._settings:get(key))
        if not f then
            junk = true
        elseif not byId[f.id] or byId[f.id].seen < f.seen then
            byId[f.id] = f
        end
    end
    if junk then self._log:warnOnce("friendbook", "settings.txt: a friend_ line is not a record this version can read; ignored") end
    local list = {}
    for _, f in pairs(byId) do list[#list + 1] = f end
    table.sort(list, function(a, b) return a.seen > b.seen or (a.seen == b.seen and a.id < b.id) end)
    while #list > MAX_FRIENDS do table.remove(list) end
    self._list = list
    return list
end

-- Rewrites friend_1..friend_n (newest first) and removes every other friend_ key. -> saved
function FriendBook:_store(save)
    for _, key in ipairs(self._settings:keys(PREFIX)) do self._settings:set(key, nil) end
    for i, f in ipairs(self:_friends()) do
        self._settings:set(PREFIX .. i, string.format("f1|%s|%s|%s|%s|%d", f.id, f.name, f.pub, f.lan, f.seen))
    end
    return save == false or self._settings:save()
end

-- Every friend, newest first (copies).
function FriendBook:all()
    local out = {}
    for i, f in ipairs(self:_friends()) do out[i] = { id = f.id, name = f.name, pub = f.pub, lan = f.lan, seen = f.seen } end
    return out
end

function FriendBook:count() return #self:_friends() end

-- The friends seen within maxAgeSeconds of `now`.
function FriendBook:recent(now, maxAgeSeconds)
    local out = {}
    for _, f in ipairs(self:all()) do
        if now - f.seen <= maxAgeSeconds then out[#out + 1] = f end
    end
    return out
end

-- A greeted joiner (event F). -> { added = bool, evicted = name|nil }, or nil for a bad record.
function FriendBook:remember(id, name, pub, lan, now)
    id, pub, lan = FriendBook.validId(id), endpoint(pub), endpoint(lan)
    if not id or not pub or not lan then return nil end
    now = math.floor(now or self._clock())
    name = Protocol.cleanName(name)
    local list = self:_friends()
    for _, f in ipairs(list) do
        if f.id == id then
            local changed = f.name ~= name or f.pub ~= pub or (lan ~= "" and f.lan ~= lan)
            f.name, f.pub, f.seen = name, pub, now
            if lan ~= "" then f.lan = lan end
            table.sort(list, function(a, b) return a.seen > b.seen or (a.seen == b.seen and a.id < b.id) end)
            local quiet = not changed and now - (self._seenWritten[id] or -math.huge) < SEEN_WRITE_SECONDS
            if not quiet then self._seenWritten[id] = now end
            self:_store(not quiet)
            return { added = false }
        end
    end
    local evicted = nil
    if #list >= MAX_FRIENDS then evicted = table.remove(list).name end -- sorted newest first
    table.insert(list, 1, { id = id, name = name, pub = pub, lan = lan, seen = now })
    self._seenWritten[id] = now
    self:_store()
    return { added = true, evicted = evicted }
end

-- Forgets the friends called `name` (any case), or everyone for "all". -> the forgotten records
function FriendBook:forget(name)
    local all = tostring(name or ""):lower() == "all"
    local wanted = Protocol.cleanName(name):lower()
    local kept, gone = {}, {}
    for _, f in ipairs(self:_friends()) do
        if all or f.name:lower() == wanted then gone[#gone + 1] = f else kept[#kept + 1] = f end
    end
    if #gone > 0 then
        self._list = kept
        self:_store()
    end
    return gone
end

return FriendBook
