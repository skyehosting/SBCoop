-- The hosts this game has been in, kept in settings.txt. One record, the last host:
--   last_host=d1|<host>|<port>|<seenUnix>             reached directly by its address (connect <ip>)
--   last_host=p1|<inviteCode>|<hostName>|<seenUnix>   reached by invite code (coop_join), the code
--                                                     moved to the host endpoint that answered
-- The record kind comes first; a kind this version does not know is ignored. A change of the seen
-- time alone is written at most once a minute.
local CodeText = require("CodeText")
local Protocol = require("Protocol")

local PeerBook = {}
PeerBook.__index = PeerBook

local KEY = "last_host"
local MAX_HOST = 253
local SEEN_WRITE_SECONDS = 60

local function validHost(host)
    return type(host) == "string" and #host <= MAX_HOST and host:match("^[%w%.%-:]+$") ~= nil
end

local function validPort(port)
    return math.type(port) == "integer" and port >= 1 and port <= 65535
end

local function validCode(code)
    return CodeText.usable(code) and CodeText.kind(code) == "invite"
end

-- Readers by record kind: the fields after "<kind>|" -> the record, or nil for junk.
local READERS = {
    d1 = function(fields)
        local host, port, seen = fields:match("^([^|]+)|(%d%d?%d?%d?%d?)|(%d%d?%d?%d?%d?%d?%d?%d?%d?%d?)$")
        port, seen = tonumber(port), tonumber(seen)
        if not validHost(host) or not validPort(port) then return nil end
        return { kind = "direct", host = host, port = port, seen = seen }
    end,
    p1 = function(fields)
        local code, name, seen = fields:match("^([^|]+)|([^|]*)|(%d%d?%d?%d?%d?%d?%d?%d?%d?%d?)$")
        if not validCode(code) then return nil end
        return { kind = "invite", code = code, hostName = Protocol.cleanName(name), seen = tonumber(seen) }
    end,
}

---@param settings table       Settings
---@param log table            Log
---@param clock fun(): number  wall clock in Unix seconds (os.time)
function PeerBook.new(settings, log, clock)
    return setmetatable({ _settings = settings, _log = log, _clock = clock, _seenWritten = nil }, PeerBook)
end

-- The last host that welcomed us: { kind = "direct", host, port, seen } or
-- { kind = "invite", code, hostName, seen }, or nil.
function PeerBook:lastHost()
    local text = self._settings:get(KEY)
    if text == nil or text == "" then return nil end
    local kind, fields = tostring(text):match("^(%w+)|(.*)$")
    local read = kind and READERS[kind]
    local record = read and read(fields) or nil
    if not record then
        self._log:warnOnce("peerbook:" .. KEY, "settings.txt: %s is not a record this version can read; ignored", KEY)
    end
    return record
end

-- Stores `body` (the record without its seen time), seen `now`. -> saved (true when only kept in
-- memory because the seen time alone changed within a minute)
function PeerBook:_write(body, now)
    now = math.floor(now or self._clock())
    local current = self._settings:get(KEY)
    local same = current ~= nil and tostring(current):match("^(.*)|%d+$") == body
    self._settings:set(KEY, string.format("%s|%d", body, now))
    if same and self._seenWritten and now - self._seenWritten < SEEN_WRITE_SECONDS then return true end
    self._seenWritten = now
    return self._settings:save()
end

-- Saves host:port as the last host, seen `now` (Unix seconds; default the clock). -> saved
function PeerBook:setLastHost(host, port, now)
    if not validHost(host) or not validPort(port) then return false end
    return self:_write(string.format("d1|%s|%d", host, port), now)
end

-- Saves an invite host: its code and its name (shown, and matched by coop_forget). -> saved
function PeerBook:setLastInviteHost(code, hostName, now)
    if not validCode(code) then return false end
    return self:_write(string.format("p1|%s|%s", code, Protocol.cleanName(hostName)), now)
end

function PeerBook:clearLastHost()
    self._settings:set(KEY, nil)
    self._seenWritten = nil
    return self._settings:save()
end

-- coop_forget <name>: forgets the last host when its name (invite host) or address (direct host)
-- is `name`, any case. -> the forgotten record or nil
function PeerBook:forgetNamed(name)
    local last = self:lastHost()
    local wanted = tostring(name or ""):lower()
    if not last then return nil end
    local match = (last.kind == "invite" and last.hostName:lower() == Protocol.cleanName(name):lower())
        or (last.kind == "direct" and last.host:lower() == wanted)
    if not match then return nil end
    self:clearLastHost()
    return last
end

-- Forgets the direct last host host:port (it refused us for good: it uses invite codes). -> forgot
function PeerBook:forgetDirect(host, port)
    local last = self:lastHost()
    if not last or last.kind ~= "direct" or last.host ~= host or last.port ~= port then return false end
    self:clearLastHost()
    return true
end

return PeerBook
