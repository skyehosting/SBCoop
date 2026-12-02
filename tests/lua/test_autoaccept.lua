-- Auto-accept end to end (spec 1.2.0 section 7, operator 2026-11-28: "add a layer to automatically
-- approve"): while hosting with invite admission, the host copies a friend's reply code in another
-- program (a chat) and the friend is let in as if coop_accept paste had been typed. fake_net's
-- api.hostCopies stands in for that copy and for the DLL's clipboard watch.
local Builder = require("client_builder")
local FakeNet = require("fake_net")
local InviteCodec = require("InviteCodec")

local HOST_NET = { lan = "192.168.1.10", public = "203.0.113.20", flags = 0x35 }
local FRIEND_NET = { lan = "192.168.0.5", public = "73.15.9.30", flags = 0x25 }
local JOIN_TICKS = 40
local ANNOUNCE = "auto-accept is on: copy a friend's reply code and they are let in (coop_autoaccept off turns it off)"
local LET_IN = "auto-accept: letting in the friend whose reply code you copied (letting 73.15.x.x through for 60 s)"
local NO_WATCH = "auto-accept could not watch the clipboard: copy a friend's reply code and type coop_accept paste"

local function copy(t)
    local out = {}
    for k, v in pairs(t) do out[k] = v end
    return out
end

local function files(name, extra) return { [Builder.SETTINGS] = "name=" .. name .. "\n" .. (extra or "") } end

local function lastCode(client, prefix)
    for i = #client.consoleLines, 1, -1 do
        local code = client.consoleLines[i]:match(".*(" .. prefix .. "%-[%w%-]+)")
        if code then return code end
    end
    return nil
end

-- Whether the mod ever asked the DLL to watch the clipboard.
local function everWatched(client)
    for _, on in ipairs(client.api.watchCalls) do if on then return true end end
    return false
end

-- How many reply lines of `client` (its typed commands' answers) contain `text`.
local function answered(client, text)
    local n = 0
    for _, line in ipairs(client.replies) do if line:find(text, 1, true) then n = n + 1 end end
    return n
end

local function world(o)
    o = o or {}
    FakeNet.reset()
    Builder.defineAssets()
    local relays = {}
    local host = Builder.client("Host", relays, "F02", { net = copy(HOST_NET), files = o.hostFiles or files("Host") })
    local friend = Builder.client("Friend", {}, "F02", { net = copy(FRIEND_NET), files = files("Friend") })
    return host, friend, relays
end

-- The host hosts and the friend types coop_join with the invite. -> host, friend, the friend's reply code, relays
local function invited(o)
    local host, friend, relays = world(o)
    if o and o.beforeHost then o.beforeHost(host) end
    host:command("host")
    Builder.step({ host }, 25)
    friend:command("coop_join " .. assert(lastCode(host, "SBJ1"), host:consoleText()))
    Builder.step({ host, friend }, JOIN_TICKS)
    return host, friend, assert(lastCode(friend, "SBA1"), friend:consoleText()), relays
end

test("auto-accept: the host copies the friend's reply code and the friend is let in, once", function()
    local host, friend, reply = invited()
    eq(answered(host, ANNOUNCE), 1, "told at host start: " .. table.concat(host.replies, "\n"))
    truthy(host.api.watching, "the DLL watches the clipboard while hosting")
    falsy(friend.app.connection:id(), "nobody is in before the copy")
    host.api.hostCopies("  " .. reply:lower() .. "\r\n") -- as copied from a chat
    Builder.step({ host, friend }, 2)
    eq(host:said(LET_IN), 1, host:consoleText())
    eq(#host.api.accepts, 1, "the normal accept path")
    Builder.step({ host, friend }, 40)
    truthy(friend.app.connection:id(), "the friend is in: " .. friend:consoleText())
    eq(host:said("remembered Friend"), 1, host:consoleText())
    host.api.hostCopies(reply) -- the same code again within seconds: the same copy (a program that writes it twice)
    Builder.step({ host, friend }, 5)
    eq(#host.api.accepts, 1, "the same copy is not accepted twice")
    eq(host:said("auto-accept:"), 1, "and nothing more is said")
    eq(host.api.pastes, 0, "the mod never read the clipboard itself")
    falsy(host:logText():find(reply, 1, true), "UE4SS.log never holds the code")
end)

test("auto-accept: a reply code for another invite is refused in words, other errors keep the coop_accept text", function()
    local host, friend, reply = invited()
    local f = assert(InviteCodec.decode(reply, "reply"))
    local foreign = InviteCodec.encode("reply", { public = f.public, lan = f.lan, flags = f.flags, tag = "\1\2\3\4" })
    host.api.hostCopies(foreign)
    Builder.step({ host, friend }, 2)
    eq(host:said("auto-accept: the reply code you copied is for another invite (an older one, or another host's): ask for "
        .. "a new one"), 1, host:consoleText())
    Builder.step({ host, friend }, 40)
    falsy(friend.app.connection:id(), "nobody got in")
    local accept = host.api.SBNet_HostAccept
    host.api.SBNet_HostAccept = function() return false, "busy" end
    host.api.hostCopies(reply)
    Builder.step({ host, friend }, 2)
    eq(host:said("auto-accept: 8 friends are being let in at once already: try again in a minute"), 1, host:consoleText())
    host.api.SBNet_HostAccept = accept
    host.api.hostCopies(reply) -- a code that was refused is tried again when copied again
    Builder.step({ host, friend }, 2)
    eq(host:said(LET_IN), 1, host:consoleText())
    for _, line in ipairs(host.consoleLines) do truthy(#line <= 200, line) end
end)

test("auto-accept is told once per host start, and only when it watches", function()
    local host = world()
    local first = host:command("host")
    truthy(first:find(ANNOUNCE, 1, true), first)
    Builder.step({ host }, 2)
    host:command("host") -- typed again while hosting: not a new start
    eq(answered(host, ANNOUNCE), 1, "once")
    host:command("coop_stophost")
    Builder.step({ host }, 3)
    truthy(host:command("host"):find(ANNOUNCE, 1, true), "a new host start is told again")
    eq(answered(host, "auto-accept"), 2)
end)

test("auto-accept: no watch while not hosting or with open admission", function()
    local host = world()
    Builder.step({ host }, 5)
    falsy(everWatched(host), "not hosting: the clipboard is never watched")
    host:command("coop_admission open")
    local reply = host:command("host")
    falsy(reply:find("auto-accept", 1, true), reply)
    Builder.step({ host }, 5)
    falsy(host.api.watching, "open admission: nobody needs accepting")
    falsy(everWatched(host))
    host:command("coop_admission invite")
    Builder.step({ host }, 1)
    truthy(host.api.watching, "invite admission again: watching")
    host:command("coop_admission open")
    Builder.step({ host }, 1)
    falsy(host.api.watching, "and off again")
end)

test("auto-accept: the same reply code copied again later is let in again (a friend's retry)", function()
    local host, friend, reply = invited()
    host.api.hostCopies(reply)
    Builder.step({ host, friend }, 2)
    eq(host:said(LET_IN), 1, host:consoleText())
    FakeNet.clock = FakeNet.clock + 10000 -- the friend's try ran out; they type coop_join again: the same code
    host.api.hostCopies(reply)
    Builder.step({ host, friend }, 2)
    eq(#host.api.accepts, 2, "a new copy of the same code is accepted again")
    eq(host:said(LET_IN), 2, host:consoleText())
end)

test("auto-accept: a code let in is let in again in the next host session", function()
    local host, friend, reply = invited()
    host.api.hostCopies(reply)
    Builder.step({ host, friend }, 2)
    eq(host:said(LET_IN), 1, host:consoleText())
    host:command("coop_stophost")
    Builder.step({ host, friend }, 3)
    host:command("host")
    Builder.step({ host, friend }, 2)
    host.api.hostCopies(reply) -- seconds later, but this host session has let nobody in yet
    Builder.step({ host, friend }, 2)
    eq(host:said(LET_IN), 2, host:consoleText())
end)

test("auto-accept: coop_stophost and a stopped host turn the watch off", function()
    local host, friend, reply = invited()
    truthy(host.api.watching)
    host.api.closeMs = 200 -- the DLL's graceful close takes a while: running, closing
    host:command("coop_stophost")
    Builder.step({ host }, 1)
    local running, _, _, closing = host.api.SBNet_HostInfo()
    truthy(running and closing, "still closing")
    falsy(host.api.watching, "closing: no watch")
    host.api.hostCopies(reply)
    Builder.step({ host, friend }, 5)
    eq(#host.api.accepts, 0, "nothing is accepted while closing")
    Builder.step({ host, friend }, 15)
    falsy((host.api.SBNet_HostInfo()), "closed")
    eq(#host.api.accepts, 0, "nor after the close")
    eq(host:said("auto-accept"), 0, host:consoleText())
    host:command("host")
    Builder.step({ host }, 1)
    truthy(host.api.watching, "hosting again: watching again")
    host.api.SBNet_HostStop() -- the host stopped without a close
    Builder.step({ host }, 1)
    falsy(host.api.watching, "stopped: no watch")
    falsy(host:logText():find("tick failed", 1, true), host:logText())
end)

test("coop_autoaccept off is saved, stops the watch at once and survives a relaunch", function()
    local host, _, _, relays = invited()
    eq(host:command("coop_autoaccept"), "auto-accept: on (while you host, a friend's reply code you copy lets them in)")
    eq(host:command("coop_autoaccept off"), "auto-accept off (saved): after you copy a friend's reply code, type coop_accept paste")
    truthy(host:settingsText():find("auto_accept=false", 1, true), host:settingsText())
    Builder.step({ host }, 1)
    falsy(host.api.watching, "off at once")
    host = Builder.relaunch(host, relays)
    eq(host:command("coop_autoaccept"), "auto-accept: off (coop_autoaccept on turns it on)")
    local reply = host:command("host")
    falsy(reply:find("auto-accept", 1, true), reply)
    Builder.step({ host }, 5)
    falsy(host.api.watching, "still off after the relaunch")
    eq(host:command("coop_autoaccept ON"), "auto-accept on (saved): while you host, a friend's reply code you copy lets them in")
    truthy(host:settingsText():find("auto_accept=true", 1, true), host:settingsText())
    Builder.step({ host }, 1)
    truthy(host.api.watching, "on again while hosting")
    eq(host:command("coop_autoaccept maybe"), "usage: coop_autoaccept [on|off]")
end)

test("an SBCoopNet.dll without the clipboard watch: told once, and coop_accept paste still works", function()
    local host, friend, reply = invited({ beforeHost = function(h) h.api.makeNoWatch() end })
    eq(answered(host, "auto-accept needs the SBCoopNet.dll of this SBCoop version (reinstall SBCoop): until then, copy "
        .. "a friend's reply code and type coop_accept paste"), 1, table.concat(host.replies, "\n"))
    eq(answered(host, ANNOUNCE), 0)
    host.api.clipboard = reply
    eq(host:command("coop_accept paste"), "letting 73.15.x.x through for 60 s")
    Builder.step({ host, friend }, 40)
    truthy(friend.app.connection:id(), friend:consoleText())
    host:command("coop_stophost")
    Builder.step({ host }, 3)
    host:command("host")
    Builder.step({ host }, 2)
    eq(answered(host, "auto-accept"), 1, "told once")
    eq(host:said("auto-accept"), 0, "and no line of its own: " .. host:consoleText())
    falsy(host:logText():find("tick failed", 1, true), host:logText())
end)

test("auto-accept: a clipboard watch the DLL cannot start is told once", function()
    local host = world()
    host.api.SBNet_ClipboardWatch = function() return false end
    host:command("host")
    Builder.step({ host }, 2)
    eq(host:said(NO_WATCH), 1, host:consoleText())
    host:command("coop_stophost")
    Builder.step({ host }, 3)
    host:command("host")
    Builder.step({ host }, 2)
    eq(host:said(NO_WATCH), 1, "told once")
end)

test("coop_autoaccept says why a host would not watch: open admission, an older SBCoopNet.dll", function()
    local host = world()
    local function says(command, want)
        local reply = host:command(command)
        eq(reply, want)
        truthy(#reply <= 200, reply)
    end
    host:command("coop_admission open")
    says("coop_autoaccept", "auto-accept: on, but admission is open, so nobody needs accepting (coop_admission invite "
        .. "turns invite codes back on)")
    says("coop_autoaccept on", "auto-accept on (saved), but admission is open, so nobody needs accepting "
        .. "(coop_admission invite turns invite codes back on)")
    host:command("coop_admission invite")
    says("coop_autoaccept", "auto-accept: on (while you host, a friend's reply code you copy lets them in)")
    host.api.makeNoWatch()
    says("coop_autoaccept", "auto-accept: on, but it needs the SBCoopNet.dll of this SBCoop version (reinstall SBCoop): "
        .. "until then, copy a friend's reply code and type coop_accept paste")
    host.api.makeOld()
    says("coop_autoaccept on", "auto-accept on (saved), but this SBCoopNet.dll is older than the mod: invite codes need "
        .. "the DLL of this SBCoop version (reinstall SBCoop)")
    says("coop_autoaccept off", "auto-accept off (saved): after you copy a friend's reply code, type coop_accept paste")
end)

test("auto-accept: after a reload of the mod the first tick sets the DLL's watch right", function()
    local host = world()
    host.api.watching = true -- left on by the mod before UE4SS reloaded it (the DLL outlives the Lua state)
    Builder.step({ host }, 1)
    falsy(host.api.watching, "not hosting: turned off at once")
end)

test("coop_help lists coop_autoaccept", function()
    local host = world()
    truthy(host:command("coop_help"):find("  coop_autoaccept [on|off]     as the host: ", 1, true), host:command("coop_help"))
end)
