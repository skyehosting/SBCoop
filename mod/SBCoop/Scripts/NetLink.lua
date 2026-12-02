-- SBCoopNet.dll's networking half (the SBNet_* globals): the in-game relay host, the relay
-- connection, a wall clock, and since 1.2.0 invite joining and auto-accept's clipboard watch (spec 1.2.0
-- sections 7 and 9), then the freeze recorder (SBNet_FreezeWatch, SBNet_Beat). Every call since 1.2.0
-- degrades on an older DLL: a missing function gives false/nil and MISSING, never an error, and a
-- call that raises is caught. Text from the DLL is bounded and stripped of control characters.
-- Tests pass a fake api table.
local NetLink = {}
NetLink.__index = NetLink

NetLink.STATE_IDLE = 0
NetLink.STATE_CONNECTING = 1
NetLink.STATE_CONNECTED = 2
NetLink.STATE_CLOSED = 3

NetLink.MISSING = "this SBCoopNet.dll is older than the mod: invite codes need the DLL of this SBCoop version "
    .. "(reinstall SBCoop)"

-- What an install with invite joining has (section 9); hasInvites() needs all of them.
local INVITE_BINDINGS = { "SBNet_Configure", "SBNet_RandomHex", "SBNet_HostPoll", "SBNet_HostInvite",
    "SBNet_HostAccept", "SBNet_HostAllow", "SBNet_HostForget", "SBNet_HostNetwork", "SBNet_NetCheck",
    "SBNet_NetCheckResult", "SBNet_ConnectCode", "SBNet_ClientInfo", "SBNet_ReadCode", "SBNet_CopyText",
    "SBNet_PasteText" }
-- Auto-accept's clipboard watch (section 7): a 1.2.0 DLL from before it has invites without these.
local WATCH_BINDINGS = { "SBNet_ClipboardWatch", "SBNet_ClipboardReply" }
-- The freeze recorder: a DLL from before it (1.2.2 and older) has neither, and then both wrappers do nothing.
local FREEZE_BINDINGS = { "SBNet_FreezeWatch", "SBNet_Beat" }

---@param api table  table holding the SBNet_* functions (the DLL's globals, or a fake)
function NetLink.new(api)
    return setmetatable({ _api = api }, NetLink)
end

-- Text from the DLL: a string without control characters, at most `limit` bytes; "" otherwise.
local function text(value, limit)
    if type(value) ~= "string" then return "" end
    value = value:gsub("[%z\1-\31\127]", " ")
    if #value > (limit or 256) then value = value:sub(1, limit or 256) end
    return value
end

local function integer(value)
    local n = math.tointeger(tonumber(value))
    return n
end

-- Calls an optional binding. -> true, results... | false, reason (missing, or it raised)
local function call(api, name, ...)
    local fn = api[name]
    if type(fn) ~= "function" then return false, NetLink.MISSING end
    return pcall(fn, ...)
end

function NetLink:hasInvites()
    for _, name in ipairs(INVITE_BINDINGS) do
        if type(self._api[name]) ~= "function" then return false end
    end
    return true
end

function NetLink:version() return self._api.SBNet_Version() end
function NetLink:now() return self._api.SBNet_Now() end

-- hostName (1.2.0) names the host in its welcome; an older DLL ignores it.
function NetLink:hostStart(port, maxClients, hostName) return self._api.SBNet_HostStart(port, maxClients, hostName) end
function NetLink:hostStop() self._api.SBNet_HostStop() end

-- running, port, clients, closing. 'closing' is true from hostClose until the host thread is done
-- (running stays true meanwhile); a 1.1.0 DLL does not return it, which reads as false.
function NetLink:hostInfo()
    local running, port, clients, closing = self._api.SBNet_HostInfo()
    return running, port, clients, closing == true
end

local OLD_DLL_CLOSE_NOTE = "this SBCoopNet.dll is older than the mod: players were dropped without notice"

-- Ends the hosted session without blocking: every player is told (Q|reason), then the host
-- closes. -> ok, error, note. A DLL without SBNet_HostClose stops the host at once instead, and
-- the note, for the player, says nobody was told; otherwise the note is nil.
function NetLink:hostClose(reason)
    local close = self._api.SBNet_HostClose
    if close then
        local ok, err = close(reason)
        return ok, err
    end
    if not self._api.SBNet_HostInfo() then return false, "not hosting" end
    self._api.SBNet_HostStop()
    return true, "", OLD_DLL_CLOSE_NOTE
end

function NetLink:connect(host, port) return self._api.SBNet_Connect(host, port) end
function NetLink:disconnect() self._api.SBNet_Disconnect() end
function NetLink:state() return self._api.SBNet_State() end -- state, lastError
function NetLink:send(text_, droppable) return self._api.SBNet_Send(text_, droppable == true) end
function NetLink:poll() return self._api.SBNet_Poll() end
function NetLink:stats() return self._api.SBNet_Stats() end

-- ---- 1.2.0: invite joining -----------------------------------------------------------------------
-- SBNet_Configure(key, value) -> ok, error
function NetLink:configure(key, value)
    local called, ok, err = call(self._api, "SBNet_Configure", key, value)
    if not called then return false, text(ok) end
    return ok == true, text(err)
end

-- SBNet_RandomHex(bytes) -> 2*bytes hex digits, or nil
function NetLink:randomHex(bytes)
    local called, hex = call(self._api, "SBNet_RandomHex", bytes)
    if not called or type(hex) ~= "string" or #hex ~= 2 * bytes or not hex:match("^%x+$") then return nil end
    return hex:lower()
end

-- SBNet_HostPoll() -> the next host event ("M|..", "U|..", "F|..", "T|..", "C|..") or nil
function NetLink:hostPoll()
    local called, event = call(self._api, "SBNet_HostPoll")
    if not called or type(event) ~= "string" or event == "" then return nil end
    return text(event, 512)
end

-- SBNet_HostInvite(rotate) -> code, tokenHex | nil, error
function NetLink:hostInvite(rotate)
    local called, code, token, err = call(self._api, "SBNet_HostInvite", rotate == true)
    if not called then return nil, nil, text(code) end
    if type(code) ~= "string" or code == "" then return nil, nil, text(err) ~= "" and text(err) or "no invite code" end
    return text(code, 96), text(token, 64)
end

-- SBNet_HostAccept(code) -> ok, message (the masked target, or the typed error)
function NetLink:hostAccept(code)
    local called, ok, message = call(self._api, "SBNet_HostAccept", code)
    if not called then return false, text(ok) end
    return ok == true, text(message, 160)
end

-- SBNet_HostAllow("<playerIdHex>|<pub ip:port>|<lan ip:port>") -> ok
function NetLink:hostAllow(record)
    local called, ok = call(self._api, "SBNet_HostAllow", record)
    return called and ok == true
end

-- SBNet_HostForget(playerIdHex | "all") -> how many were dropped
function NetLink:hostForget(idOrAll)
    local called, n = call(self._api, "SBNet_HostForget", idOrAll)
    return called and (integer(n) or 0) or 0
end

-- SBNet_HostNetwork() -> flags, public, lan, ageSeconds (nil when unknown)
function NetLink:hostNetwork()
    local called, flags, public, lan, age = call(self._api, "SBNet_HostNetwork")
    if not called then return nil end
    return integer(flags), text(public, 64), text(lan, 64), tonumber(age)
end

-- SBNet_NetCheck() -> ok, error
function NetLink:netCheck()
    local called, ok, err = call(self._api, "SBNet_NetCheck")
    if not called then return false, text(ok) end
    return ok == true, text(err)
end

-- SBNet_NetCheckResult() -> state (idle|running|done|failed), summary, error
function NetLink:netCheckResult()
    local called, state, summary, err = call(self._api, "SBNet_NetCheckResult")
    if not called then return "failed", "", text(state) end
    return text(state, 16), text(summary, 240), text(err)
end

-- SBNet_ConnectCode(code) -> ok, error. `auto` (a remembered host) is passed on as a hint.
function NetLink:connectCode(code, auto)
    local called, ok, err = call(self._api, "SBNet_ConnectCode", code, auto == true)
    if not called then return false, text(ok) end
    return ok == true, text(err)
end

-- Reads the flags of SBNet_ClientInfo: a number (host << 8 | own) or text "own|host"/"own,host".
local function splitFlags(flags)
    if type(flags) == "number" then
        local n = math.tointeger(flags)
        if not n or n < 0 then return nil, nil end
        return n & 0xFF, (n > 0xFF) and ((n >> 8) & 0xFF) or nil
    end
    if type(flags) ~= "string" then return nil, nil end
    local own, host = flags:match("^%s*(%w+)%s*[|,/ ]%s*(%w+)%s*$")
    if not own then own = flags:match("^%s*(%w+)%s*$") end
    return integer(own), integer(host)
end

-- SBNet_ClientInfo() -> { phase, ownFlags, hostFlags, punches, path, replyCode, hostEndpoint } or nil
function NetLink:clientInfo()
    local called, phase, flags, punches, path, reply, endpoint = call(self._api, "SBNet_ClientInfo")
    if not called then return nil end
    local own, host = splitFlags(flags)
    return { phase = text(phase, 16), ownFlags = own, hostFlags = host, punches = integer(punches) or 0,
        path = text(path, 16), replyCode = text(reply, 96), hostEndpoint = text(endpoint, 64) }
end

-- SBNet_ReadCode(code) -> kind (invite|reply), summary | nil, error
function NetLink:readCode(code)
    local called, kind, summary, err = call(self._api, "SBNet_ReadCode", code)
    if not called then return nil, nil, text(kind) end
    if kind ~= "invite" and kind ~= "reply" then return nil, nil, text(err) ~= "" and text(err) or "mistyped" end
    if text(err) ~= "" then return nil, nil, text(err) end
    return kind, text(summary, 200)
end

-- SBNet_CopyText(text) -> ok (the DLL copies on its own helper thread)
function NetLink:copyText(value)
    local called, ok = call(self._api, "SBNet_CopyText", value)
    return called and ok == true
end

-- SBNet_PasteText() -> the clipboard's text, or nil
function NetLink:pasteText()
    local called, value = call(self._api, "SBNet_PasteText")
    if not called or type(value) ~= "string" or value == "" then return nil end
    return text(value, 512)
end

function NetLink:hasClipboardWatch()
    for _, name in ipairs(WATCH_BINDINGS) do
        if type(self._api[name]) ~= "function" then return false end
    end
    return true
end

-- SBNet_ClipboardWatch(on) -> ok (auto-accept: the DLL watches the clipboard for a reply code)
function NetLink:clipboardWatch(on)
    local called, ok = call(self._api, "SBNet_ClipboardWatch", on == true)
    return called and ok == true
end

-- SBNet_ClipboardReply() -> the reply code copied since the watch started (each one once), or nil
function NetLink:clipboardReply()
    local called, code = call(self._api, "SBNet_ClipboardReply")
    if not called or type(code) ~= "string" or code == "" then return nil end
    return text(code, 96)
end

-- ---- the freeze recorder -------------------------------------------------------------------------
function NetLink:hasFreezeWatch()
    for _, name in ipairs(FREEZE_BINDINGS) do
        if type(self._api[name]) ~= "function" then return false end
    end
    return true
end

-- SBNet_FreezeWatch(path, modVersion) -> ok: from the first beat on, the DLL writes `path` when the game thread
-- sends no beat for 5 s (where it is stuck), and a line when it comes back. Once it runs, later calls change nothing.
function NetLink:freezeWatch(path, modVersion)
    local called, ok = call(self._api, "SBNet_FreezeWatch", path, modVersion or "")
    return called and ok == true
end

-- SBNet_Beat(step): the game thread is at `step` (a short text, constant except while a puppet is built). Cheap;
-- nothing comes back.
function NetLink:beat(step)
    local fn = self._api.SBNet_Beat
    if fn then pcall(fn, step) end
end

-- SBNet_OnGameThread() -> whether this is the game thread. UE4SS 3.0.1 runs an ExecuteInGameThread callback inside
-- the next ProcessEvent call, on whichever thread makes it, and in this game animation workers make some; engine
-- work from there is unsafe (a guard: the freezes were UE4SS's lock, see AnimationThreading). True on a DLL
-- without the check (1.2.3 and older, whose ticks all ran) and when the call raises.
-- SBTravel_Probe() (1.2.21, reads only) -> { pin = "1", stamp = .., flow = .., ... } (its "k=v;..." fields), or nil on an
-- older DLL
function NetLink:travelProbe()
    local called, report = call(self._api, "SBTravel_Probe")
    if not called or type(report) ~= "string" or report == "" then return nil end
    local fields = {}
    for key, value in text(report, 1024):gmatch("([%w_]+)=([^;]*)") do fields[key] = value end
    return fields
end

-- Sound sharing's sending side (1.2.24, SBSound_*); an older DLL has none: nothing is installed or taken.
function NetLink:soundInstall(cdoAddress)
    local called, ok, refusal = call(self._api, "SBSound_Install", cdoAddress)
    if not called then return false, -1 end
    return ok == true, math.tointeger(refusal) or -1
end

function NetLink:soundSetMine(addresses)
    call(self._api, "SBSound_SetMine", text(addresses, 16384))
end

-- "sound:attenuation:class:owner:parent:socketIndex:socketNumber:volume:pitch;..." or ""
function NetLink:soundTake()
    local called, events = call(self._api, "SBSound_Take")
    return (called and type(events) == "string") and events or ""
end

function NetLink:soundStats()
    local called, stats = call(self._api, "SBSound_Stats")
    return (called and type(stats) == "string") and stats or "no sound tap in this SBCoopNet.dll"
end

function NetLink:onGameThread()
    local fn = self._api.SBNet_OnGameThread
    if type(fn) ~= "function" then return true end
    local ok, on = pcall(fn)
    return not ok or on ~= false
end

-- ---- the performance log (1.3.0, SBPerf_*; spec 1.3.0 section 5) -----------------------------------------
-- A DLL from before 1.3.0 has none: hasPerf() is false, perfStart refuses, and the rest do nothing. PerfLog calls the
-- per-frame ones only while its log runs, so they look the binding up each call (no cached state to go stale).
function NetLink:hasPerf()
    return type(self._api.SBPerf_Start) == "function"
end

-- SBPerf_Start(path, headerText[, seconds]) -> true | nil, why: the DLL's writer thread starts writing `path`.
-- (1.3.0 review) `seconds`: the writer stops by itself after them, even with no frame and no tick (a menu while
-- offline); a DLL without the deadline ignores the extra argument. Without seconds only two are passed, as before.
function NetLink:perfStart(path, header, seconds)
    local called, ok, why
    seconds = integer(seconds)
    if seconds then
        called, ok, why = call(self._api, "SBPerf_Start", path, text(header, 1024), seconds)
    else
        called, ok, why = call(self._api, "SBPerf_Start", path, text(header, 1024))
    end
    if called and ok == true then return true end
    if not called then return false, text(ok) end -- pcall's error, or MISSING
    return false, why ~= nil and text(why) or "the DLL refused"
end

function NetLink:perfStop() call(self._api, "SBPerf_Stop") end

-- false also when the DLL stopped by itself (its 4 MiB cap)
function NetLink:perfActive()
    local called, on = call(self._api, "SBPerf_Active")
    return called and on == true
end

-- The per-frame calls: cheap, nothing comes back (like beat).
function NetLink:perfFrame()
    local fn = self._api.SBPerf_Frame
    if fn then pcall(fn) end
end

function NetLink:perfBegin(section)
    local fn = self._api.SBPerf_Begin
    if fn then pcall(fn, section) end
end

function NetLink:perfEnd(section)
    local fn = self._api.SBPerf_End
    if fn then pcall(fn, section) end
end

-- tags the current frame (at most 80 chars, no control characters)
function NetLink:perfNote(note)
    local fn = self._api.SBPerf_Note
    if fn then pcall(fn, text(note, 80)) end
end

function NetLink:perfLuaKB(kb)
    local fn = self._api.SBPerf_LuaKB
    if fn then pcall(fn, kb) end
end

return NetLink
