-- End to end through the real SBCoop classes (spec 1.2.0 section 12, Lua): a host behind a strict
-- router, friends behind theirs, joined by invite and reply codes through fake_net's gate and dial.
local Builder = require("client_builder")
local FakeNet = require("fake_net")
local InviteCodec = require("InviteCodec")
local NatVerdict = require("NatVerdict")

local HOST_NET = { lan = "192.168.1.10", public = "203.0.113.20", flags = 0x35 }  -- xFi-like: EIM, port kept, APDF
local FRIEND_NET = { lan = "192.168.0.5", public = "73.15.9.30", flags = 0x25 } -- EIM, port kept, address filtering
local SETTINGS = Builder.SETTINGS
local CODES = "C:/fake/SBCoop/codes.txt"
-- Ticks (16 ms) after coop_join until the reply code is on the console: the fake STUN answers after
-- 300 ms and JoinProgress reads SBNet_ClientInfo every 250 ms.
local JOIN_TICKS = 40

local function copy(t)
    local out = {}
    for k, v in pairs(t) do out[k] = v end
    return out
end

local function files(name, extra) return { [SETTINGS] = "name=" .. name .. "\n" .. (extra or "") } end

local function hex(bytes) return (bytes:gsub(".", function(c) return string.format("%02x", c:byte()) end)) end

-- The last code starting with `prefix` (SBJ1, SBA1) in a text or on the client's console lines.
local function codeIn(text, prefix) return text:match(".*(" .. prefix .. "%-[%w%-]+)") end
local function lastCode(client, prefix)
    for i = #client.consoleLines, 1, -1 do
        local code = codeIn(client.consoleLines[i], prefix)
        if code then return code end
    end
    return nil
end

-- Moves the fake clock by n seconds, one tick per second (a tick adds 16 ms itself).
local function seconds(clients, n)
    for _ = 1, n do
        FakeNet.clock = FakeNet.clock + 984
        Builder.step(clients, 1)
    end
end

local function world(o)
    o = o or {}
    FakeNet.reset()
    Builder.defineAssets()
    local relays = {}
    local host = Builder.client("Host", relays, "F02", { net = copy(o.hostNet or HOST_NET), files = o.hostFiles or files("Host") })
    local friend = Builder.client("Friend", o.friendRelays or {}, "F02",
        { net = copy(o.friendNet or FRIEND_NET), files = o.friendFiles or files("Friend") })
    return host, friend, relays
end

-- The host hosts (its invite is printed), the friend types coop_join (its reply code is printed).
local function invited(o)
    local host, friend, relays = world(o)
    host:command("host")
    Builder.step({ host }, 25)
    local invite = assert(lastCode(host, "SBJ1"), "no invite: " .. host:consoleText())
    friend:command("coop_join " .. invite)
    Builder.step({ host, friend }, JOIN_TICKS)
    local reply = assert(lastCode(friend, "SBA1"), "no reply: " .. friend:consoleText())
    return host, friend, invite, reply, relays
end

local function joined(o)
    local host, friend, invite, reply, relays = invited(o)
    host:command("coop_accept " .. reply)
    Builder.step({ host, friend }, 40)
    assert(friend.app.connection:id(), "not joined: " .. friend:consoleText())
    return host, friend, invite, reply, relays
end

test("a friend joins by invite code: host, coop_join, the reply code, coop_accept, connected", function()
    local host, friend = world()
    local reply = host:command("host")
    truthy(reply:find("hosting on port 25560", 1, true), reply)
    truthy(reply:find("finding your public address for your invite code...", 1, true), reply)
    Builder.step({ host }, 25)
    eq(host:said("your public address: 203.0.113.20:25560; your router: one public port for every destination, keeps your "
        .. "port, lets in only the exact address and port you contacted"), 1, "shown whole on the console (1.2.18): "
        .. host:consoleText())
    truthy(host:logText():find("your public address: 203.0.x.x:25560", 1, true), "the log keeps it masked")
    falsy(host:logText():find("203.0.113.20", 1, true), "never whole in UE4SS.log")
    local invite = lastCode(host, "SBJ1")
    eq(host:said("your invite code: " .. invite .. " (copied)"), 1, host:consoleText())
    eq(host:said("copied as the friend's command (coop_join + the code)"), 1, host:consoleText())
    eq(host.api.copies[1], "coop_join " .. invite, "copied as the friend's command: host was typed less than 10 s before")
    local f = assert(InviteCodec.decode(invite, "invite"))
    eq(f.public.ip .. ":" .. f.public.port, "203.0.113.20:25560", "the public address STUN found")
    truthy(host.files[CODES]:find("invite=" .. invite, 1, true), "codes.txt")
    truthy(host:settingsText():find("invite_token=" .. hex(f.token), 1, true), "the token is kept: " .. host:settingsText())

    eq(friend:command("coop_join " .. invite), "joining by invite code: your reply code follows in a few seconds...")
    Builder.step({ host, friend }, JOIN_TICKS)
    local code = lastCode(friend, "SBA1")
    eq(friend:said("your reply code: " .. code .. " (copied)"), 1, friend:consoleText())
    eq(friend.api.copies[1], code)
    eq(friend:said("send it to the host: they type coop_accept and paste it. Waiting for them..."), 1)
    eq(friend:said("your router: one public port for every destination, keeps your port, lets in the addresses you "
        .. "contacted"), 1, friend:consoleText())
    eq(friend:said(NatVerdict.PAIR_FAILS), 0, "this pair works")
    truthy(friend.files[CODES]:find("reply=" .. code, 1, true), "codes.txt")
    Builder.step({ host, friend }, 60)
    falsy(friend.app.connection:id(), "not in before the host accepts")

    eq(host:command("coop_accept " .. code), "letting 73.15.x.x through for 60 s")
    Builder.step({ host, friend }, 40)
    eq(friend:said("the host is answering: opening the way through both routers..."), 1, friend:consoleText())
    eq(friend:said("connected to Host's game as #2 (by invite code)"), 1, friend:consoleText())
    eq(friend:said(NatVerdict.RECONNECT_WORKS), 1, "both routers keep their ports")
    truthy(Builder.puppetOf(friend, 1), "the friend sees the host")
    truthy(Builder.puppetOf(host, 2), "and the host the friend")
    eq(host:said("remembered Friend (coop_forget Friend undoes it)"), 1, host:consoleText())
    local id = friend:settingsText():match("player_id=(%x+)")
    truthy(id and #id == 16, "the friend's player id, made once")
    eq(friend.api.config.player_id, id, "handed to the DLL before dialing")
    truthy(host:settingsText():find("friend_1=f1|" .. id .. "|Friend|73.15.9.30:25562|192.168.0.5:25562|", 1, true),
        host:settingsText())
    truthy(friend:settingsText():find("last_host=p1|" .. invite .. "|Host|", 1, true), friend:settingsText())
    eq(friend.api.codeDials, 1, "one dial: the DLL kept trying by itself")
end)

test("without coop_accept nobody gets in; after 3 min the joiner hears it once and the dial goes on", function()
    local host, friend = invited()
    seconds({ host, friend }, 178)
    eq(friend:said("no answer from the host in 3 min"), 0, "not before 3 min")
    seconds({ host, friend }, 4)
    eq(friend:said("no answer from the host in 3 min: did they type coop_accept with your reply code, and is your invite "
        .. "their current one? Still trying every 15 s for 30 min (coop_disconnect stops)."), 1, friend:consoleText())
    seconds({ host, friend }, 120)
    eq(friend:said("no answer from the host"), 1, "said once")
    falsy(friend.app.connection:id())
    eq(friend.api.codeDials, 1, "never redialed by the mod")
    eq(friend:said("could not"), 0)
    eq(host:said("remembered"), 0)
end)

test("both relaunch: the friend reconnects by code by itself, the host knocks and still prints and copies the code", function()
    local host, friend, invite, _, relays = joined()
    local id = friend:settingsText():match("player_id=(%x+)")
    friend = Builder.relaunch(friend, {})
    host = Builder.relaunch(host, relays)
    Builder.step({ host, friend }, 5)
    eq(friend:said("auto-connecting to Host (your last host, by invite code)... coop_autoconnect off stops this."), 1,
        friend:consoleText())
    eq(friend.api.dialedCode, invite); eq(friend.api.dialedAuto, true, "dialed as a remembered host")
    seconds({ host, friend }, 20)
    falsy(friend.app.connection:id(), "the host is not hosting yet")
    eq(friend:said("SBA1-"), 0, "an auto target keeps its reply code to itself for a minute")
    local reply = host:command("host")
    truthy(reply:find("finding your public address for your invite code...; knocking for 1 remembered friend(s)", 1, true),
        reply)
    eq(host.api.allows[1], id .. "|73.15.9.30:25562|192.168.0.5:25562", "the knock record")
    Builder.step({ host, friend }, 40)
    truthy(friend.app.connection:id(), "back in without any code: " .. friend:consoleText())
    eq(#host.api.accepts, 0, "nobody typed coop_accept")
    eq(host:said("your invite code: " .. invite .. " (copied)"), 1, "printed with friends remembered too (1.2.18): "
        .. host:consoleText())
    eq(host.api.copies[1], "coop_join " .. invite, "and copied as the friend's command")
    truthy(host:command("coop_invite"):find("your invite code: " .. invite .. " (copied)", 1, true), "the same code: the token was kept")
    eq(host.api.copies[#host.api.copies], "coop_join " .. invite, "coop_invite copies the friend's command too")
    eq(friend:said("Friend"), 0, "no 'remembered' on the joiner's side")
end)

test("a host whose public port changed is found by the remembered friend, and the saved code follows it", function()
    local host, friend, invite, _, relays = joined()
    friend = Builder.relaunch(friend, {})
    local net = copy(HOST_NET)
    net.publicPort = 31000
    host = Builder.relaunch(host, relays, { net = net })
    host:command("host")
    Builder.step({ host, friend }, 80)
    truthy(friend.app.connection:id(), friend:consoleText())
    eq(friend.api.dial().path, "reflexive", "locked on the port the host's packets came from")
    eq(host:said("your public address: 203.0.113.20:31000"), 1, host:consoleText())
    local saved = friend:settingsText():match("last_host=p1|([^|]+)|")
    local f = assert(InviteCodec.decode(saved, "invite"))
    eq(f.public.port, 31000, "moved to the endpoint that answered")
    eq(f.public.ip, "203.0.113.20")
    eq(f.token, assert(InviteCodec.decode(invite, "invite")).token, "the same token")
end)

test("coop_forget drops the friend and its knock on the host, the last host on the joiner", function()
    local host, friend = joined()
    local id = friend:settingsText():match("player_id=(%x+)")
    eq(host:command("coop_forget friend"), "forgot 1 friend(s): Friend")
    falsy(host:settingsText():find("friend_", 1, true), host:settingsText())
    eq(host.api.forgets[1], id)
    eq(host.api.gate().allowed[id], nil, "no knock any more")
    eq(host:command("coop_forget friend"), "nobody called 'friend' is remembered (coop_status lists them)")
    eq(friend:command("coop_forget host"), "forgot your last host: auto-connect has nobody to join until you join someone")
    falsy(friend:settingsText():find("last_host", 1, true), friend:settingsText())
    eq(friend:command("coop_forget"), "usage: coop_forget <name>|all")
end)

test("at host start only friends seen within 30 days are knocked", function()
    local day = 86400
    local recent, old = "a1a2a3a4a5a6a7a8", "b1b2b3b4b5b6b7b8"
    local now = Builder.EPOCH + FakeNet.clock // 1000
    local host = world({ hostFiles = files("Host", string.format(
        "friend_1=f1|%s|Ann|24.1.1.1:25562|10.1.1.2:25562|%d\nfriend_2=f1|%s|Bob|24.2.2.2:25562||%d\n",
        recent, now - day, old, now - 31 * day)) })
    local reply = host:command("host")
    truthy(reply:find("knocking for 1 remembered friend(s)", 1, true), reply)
    eq(#host.api.allows, 1)
    eq(host.api.allows[1], recent .. "|24.1.1.1:25562|10.1.1.2:25562")
    truthy(host:command("coop_status"):find("  friends: Ann, Bob (coop_forget <name>|all)", 1, true), "both stay remembered")
end)

test("a forgotten friend needs a new reply code next session", function()
    local host, friend, _, _, relays = joined()
    host:command("coop_forget Friend")
    friend = Builder.relaunch(friend, {})
    host = Builder.relaunch(host, relays)
    host:command("host")
    Builder.step({ host, friend }, 25)
    truthy(lastCode(host, "SBJ1"), "nobody remembered: the invite is printed again")
    eq(#host.api.allows, 0, "nobody to knock")
    seconds({ host, friend }, 30)
    falsy(friend.app.connection:id(), "no knock lets it in")
    seconds({ host, friend }, 35)
    local reply = lastCode(friend, "SBA1")
    truthy(reply, friend:consoleText())
    eq(friend:said("Host has not let you in yet. If they are hosting, send them your reply code: " .. reply
        .. " (coop_code copies it)"), 1, friend:consoleText())
    eq(#friend.api.copies, 0, "an automatic text never copies")
    eq(host:command("coop_accept " .. reply), "letting 73.15.x.x through for 60 s")
    Builder.step({ host, friend }, 40)
    truthy(friend.app.connection:id())
    eq(host:said("remembered Friend"), 1, "remembered again")
end)

test("coop_forget all forgets every friend (and the knocks) and the last host", function()
    local host, friend, invite, _, relays = joined()
    local other = Builder.client("Other", {}, "F02", { net = { lan = "10.20.0.4", public = "24.5.6.7", flags = 0x25 },
        files = files("Ann") })
    other:command("coop_join " .. invite)
    Builder.step({ host, other }, JOIN_TICKS)
    host:command("coop_accept " .. lastCode(other, "SBA1"))
    Builder.step({ host, other }, 40)
    truthy(other.app.connection:id(), other:consoleText())
    local reply = host:command("coop_forget all")
    truthy(reply:find("forgot 2 friend(s): ", 1, true), reply)
    eq(host.api.forgets[#host.api.forgets], "all")
    falsy(host:settingsText():find("friend_", 1, true))
    eq(other:command("coop_forget all"), "forgot your last host: auto-connect has nobody to join until you join someone")
    falsy(other:settingsText():find("last_host", 1, true))
    eq(friend:command("coop_forget nobody"), "nobody called 'nobody' is remembered (coop_status lists them)")
end)

test("typed errors are told in words, and connect takes an invite code too", function()
    local host, friend, invite, reply = invited()
    local typo = invite:sub(1, 12) .. (invite:sub(13, 13) == "Z" and "Y" or "Z") .. invite:sub(14)
    eq(friend:command("coop_join " .. typo),
        "could not join by invite code: that code has a typo: check it letter by letter, or copy it and type paste instead")
    eq(friend:command("coop_join " .. reply), "that is a reply code: send it to the host, who types coop_accept with it")
    eq(friend:command("coop_join hello"), "that is not an invite code (invite codes start with SBJ1-)")
    eq(friend:command("coop_join SBJ2" .. invite:sub(5)), "could not join by invite code: that code comes from a newer SBCoop: update the mod")
    eq(friend:command("coop_join"), "usage: coop_join <invite code>  (or: coop_join paste)")
    eq(host:command("coop_accept " .. invite),
        "that is an invite code: your friend types coop_join with it and sends you their reply code")
    eq(host:command("coop_accept nonsense"), "that is not a reply code (reply codes start with SBA1-)")
    local wrong = reply:sub(1, 8) .. (reply:sub(9, 9) == "Z" and "Y" or "Z") .. reply:sub(10)
    eq(host:command("coop_accept " .. wrong), "that code has a typo: check it letter by letter, or copy it and type paste instead")
    eq(host:command("coop_accept"), "usage: coop_accept <reply code>  (or: coop_accept paste)")
    -- a reply made for another host's invite
    local otherHost = Builder.client("Other", {}, "F02", { net = { lan = "10.30.0.2", public = "24.9.9.9", flags = 0x25 },
        files = files("Other") })
    otherHost:command("host")
    Builder.step({ otherHost, friend }, 25)
    friend:command("coop_join " .. lastCode(otherHost, "SBJ1"))
    Builder.step({ otherHost, friend }, JOIN_TICKS)
    local foreign = lastCode(friend, "SBA1")
    truthy(foreign ~= reply)
    eq(host:command("coop_accept " .. foreign), "that reply code was made for another invite: they coop_join your current "
        .. "invite (coop_invite shows it) and send you the new reply code")
    -- connect with an invite code, split by spaces as UE4SS splits typed input
    local spaced = invite:sub(1, 12) .. " " .. invite:sub(13, 30) .. " " .. invite:sub(31)
    eq(friend:command("connect " .. spaced), "joining by invite code: your reply code follows in a few seconds...")
    eq(friend.api.dialedCode, invite, "every parameter joined with no separator")
    eq(friend:command("connect " .. reply:lower()), "that is a reply code: send it to the host, who types coop_accept with it")
    eq(otherHost:command("coop_stophost"):find("closing", 1, true), 1)
    Builder.step({ otherHost }, 3)
    eq(otherHost:command("coop_accept " .. reply), "not hosting: type host first")
    falsy(host:logText():find("tick failed", 1, true)); falsy(friend:logText():find("tick failed", 1, true))
end)

test("a mistyped code leaves the session you are in alone", function()
    local host, friend, invite = joined()
    local id = friend.app.connection:id()
    local typo = invite:sub(1, 12) .. (invite:sub(13, 13) == "Z" and "Y" or "Z") .. invite:sub(14)
    truthy(friend:command("coop_join " .. typo):find("typo", 1, true))
    eq(friend.app.connection:id(), id, "still connected")
    eq(friend.api.codeDials, 1, "the DLL never dialed the bad code")
    Builder.step({ host, friend }, 10)
    truthy(Builder.puppetOf(friend, 1), "still sees the host")
end)

test("paste reads the clipboard once, on the typed command", function()
    local host, friend = world()
    host:command("host")
    Builder.step({ host }, 25)
    local invite = lastCode(host, "SBJ1")
    friend.api.clipboard = nil
    eq(friend:command("coop_join paste"), "the clipboard holds no text: copy the code first")
    friend.api.clipboard = "  " .. invite:lower() .. "\n"
    eq(friend:command("coop_join PASTE"), "joining by invite code: your reply code follows in a few seconds...")
    eq(friend.api.pastes, 2, "read once per command")
    Builder.step({ host, friend }, JOIN_TICKS)
    local reply = lastCode(friend, "SBA1")
    host.api.clipboard = reply
    local pastes = host.api.pastes
    eq(host:command("coop_accept paste"), "letting 73.15.x.x through for 60 s")
    eq(host.api.pastes, pastes + 1)
    Builder.step({ host, friend }, 40)
    truthy(friend.app.connection:id(), friend:consoleText())
    local solo = Builder.client("Solo", {}, "F02", { net = { lan = "10.40.0.2", public = "24.1.1.1" } })
    eq(solo:command("coop_accept paste"), "not hosting: type host first")
    eq(solo.api.pastes, 0, "not read when it cannot be used")
end)

test("the command line the host copies works with coop_join paste and connect paste (1.2.18)", function()
    local host, friend = world()
    host:command("host")
    Builder.step({ host }, 25)
    local invite = lastCode(host, "SBJ1")
    local line = host.api.copies[1]
    eq(line, "coop_join " .. invite)
    friend.api.clipboard = line .. "\r\n"
    eq(friend:command("coop_join paste"), "joining by invite code: your reply code follows in a few seconds...")
    eq(friend.api.dialedCode, invite, "the code without the command word")
    friend:command("coop_disconnect")
    friend.api.clipboard = "  CONNECT  " .. invite
    eq(friend:command("connect paste"), "joining by invite code: your reply code follows in a few seconds...")
    eq(friend.api.dialedCode, invite)
end)

test("connect paste joins by the clipboard's invite code, as coop_join paste does", function()
    local host, friend = world()
    host:command("host")
    Builder.step({ host }, 25)
    local invite = lastCode(host, "SBJ1")
    friend.api.clipboard = nil
    eq(friend:command("connect paste"), "the clipboard holds no text: copy the code first")
    friend.api.clipboard = " " .. invite .. "\r\n"
    eq(friend:command("connect PASTE"), "joining by invite code: your reply code follows in a few seconds...")
    eq(friend.api.dialedCode, invite)
    eq(friend.api.pastes, 2, "read once per command")
    Builder.step({ host, friend }, JOIN_TICKS)
    truthy(lastCode(friend, "SBA1"), "the reply code is shown")
    truthy(friend:command("coop_help"):find("connect paste", 1, true), "coop_help names connect paste")
end)

test("UE4SS.log never holds a full code nor a full IP; the console lines and replies do have the codes", function()
    local host, friend, invite, reply = joined()
    host:command("coop_invite")
    host:command("coop_code")
    friend:command("coop_status")
    host:command("coop_status")
    local inviteTail, replyTail = (invite:gsub("%-", "")):sub(-4), (reply:gsub("%-", "")):sub(-4)
    for _, c in ipairs({ host, friend }) do
        local log = c:logText()
        for _, secret in ipairs({ invite, reply, (invite:gsub("%-", "")):sub(5, 24), (reply:gsub("%-", "")):sub(5, 24),
            "203.0.113.20", "73.15.9.30", "192.168.1.10", "192.168.0.5" }) do
            falsy(log:find(secret, 1, true), c.name .. "'s log holds " .. secret)
        end
    end
    truthy(host:logText():find("your invite code: SBJ1-...-" .. inviteTail .. " (copied)", 1, true), host:logText())
    truthy(friend:logText():find("your reply code: SBA1-...-" .. replyTail .. " (copied)", 1, true), friend:logText())
    truthy(host:consoleText():find(invite, 1, true), "the in-game console has the full invite")
    truthy(friend:consoleText():find(reply, 1, true), "and the reply")
    truthy(table.concat(host.replies, "\n"):find(invite, 1, true), "the coop_invite reply has it in full")
    truthy(host:logText():find("203.0.x.x", 1, true), "addresses are masked, not dropped")
end)

test("every console line and reply fits 200 characters, with 24-character names", function()
    local long = "ABCDEFGHIJKLMNOPQRSTUVWX"
    local ranges = "25.0.0.0/8,26.0.0.0/8,100.64.0.0/10,5.0.0.0/8,7.0.0.0/8,9.0.0.0/8,11.0.0.0/8,12.0.0.0/8,13.0.0.0/8"
    local host, friend, invite, reply = joined({ hostFiles = files(long, "trusted_ranges=" .. ranges .. "\n"),
        friendFiles = files("abcdefghijklmnopqrstuvwx") })
    for _, c in ipairs({ host, friend }) do
        for _, command in ipairs({ "coop_help", "coop_status", "coop_invite", "coop_code", "coop_netcheck", "coop_admission",
            "coop_autoconnect", "coop_autoaccept", "coop_join " .. reply, "coop_accept " .. invite, "coop_forget " .. long }) do
            c:command(command)
        end
    end
    Builder.step({ host, friend }, 200)
    host:command("coop_stophost") -- the friend hears "<24-character name> closed the session..."
    Builder.step({ host, friend }, 5)
    local strict = Builder.client("Strict", {}, "F02", { net = { lan = "10.50.0.2", public = "24.2.2.2", flags = 0x22 },
        files = files(long) })
    host:command("host")
    Builder.step({ host }, 25)
    strict:command("coop_join " .. lastCode(host, "SBJ1"))
    Builder.step({ host, strict }, JOIN_TICKS)
    host:command("coop_accept " .. lastCode(strict, "SBA1"))
    seconds({ host, strict }, 200) -- the pair verdict, the one-way text, the 3-minute text
    local slow = Builder.client("Slow", { ["198.51.100.7"] = "blackhole" }, "F02", { files = files(long) })
    slow:command("connect 198.51.100.7")
    seconds({ slow }, 12) -- "could not reach ... within 10 s." and what to check: over 200 characters in one text
    truthy(slow:consoleText():find("within 10 s.", 1, true), slow:consoleText())
    local split = 0
    for _, c in ipairs({ host, friend, strict, slow }) do
        for _, line in ipairs(c.consoleLines) do
            truthy(#line <= 200, #line .. " characters: " .. line)
            if line:find("^%[SBCoop%]   ") then split = split + 1 end
        end
        for _, line in ipairs(c.replies) do
            truthy(#line <= 200, #line .. " characters: " .. line)
            if line:find("^  %S") and not line:find("^  coop_") and not line:find("^  [a-z]+:") then split = split + 1 end
        end
    end
    truthy(split > 0, "long texts were split, not cut")
    local hostReplies = table.concat(host.replies, "\n")
    truthy(hostReplies:find(ranges, 1, true) and hostReplies:find("contain strangers", 1, true), "nothing of the long reply is lost")
    truthy(friend:said(long .. " closed the session."), "the host's name in full")
    eq(strict:said("(one way)"), 1, strict:consoleText())
end)

test("a d1 last host that uses invite codes ends auto-connect with a clear message; the host hears once per IP", function()
    FakeNet.reset()
    Builder.defineAssets()
    local relays = {}
    local host = Builder.client("Host", relays, "F02", { net = copy(HOST_NET), files = files("Host") })
    host:command("host")
    Builder.step({ host }, 25)
    local old = Builder.client("Old", { ["203.0.113.20"] = relays["127.0.0.1"] }, "F02", { net = copy(FRIEND_NET),
        files = files("Old", "last_host=d1|203.0.113.20|25560|" .. Builder.EPOCH .. "\n") })
    Builder.step({ host, old }, 5)
    eq(old:said("203.0.x.x:25560 uses invite codes: ask them for one, then coop_join <code>. Auto-connect to it ended."), 1,
        old:consoleText())
    falsy(old:settingsText():find("last_host", 1, true), "a d1 record that cannot work is dropped")
    local dials = old.api.connects
    seconds({ host, old }, 60)
    eq(old.api.connects, dials, "no retry")
    eq(host:said("someone at 73.15.x.x tried to join without an invite code (coop_invite shows yours)"), 1, host:consoleText())
    eq(old:command("connect 203.0.113.20"), "connecting to 203.0.113.20:25560 ...")
    Builder.step({ host, old }, 5)
    eq(old:said("203.0.x.x:25560 uses invite codes: ask them for one, then coop_join <code>."), 2, "said for the typed connect")
    eq(host:said("tried to join without an invite code"), 1, "once per IP")
    eq(old.app.connection:target(), nil)
end)

test("a host that is closing answers 'the session is closing': the joiner stops as on Q", function()
    FakeNet.reset()
    Builder.defineAssets()
    local relays = {}
    local host = Builder.client("Host", relays, "F02", { net = copy(HOST_NET), files = files("Host") })
    host:command("host")
    Builder.step({ host }, 25)
    local invite = lastCode(host, "SBJ1")
    local lan = Builder.client("Lan", { ["192.168.1.10"] = relays["127.0.0.1"] }, "F02",
        { net = { lan = "192.168.1.20", public = "203.0.113.20" }, files = files("Lan", "last_host=d1|192.168.1.10|25560|1\n") })
    local byCode = Builder.client("Code", {}, "F02", { net = copy(FRIEND_NET), files = files("Code") })
    host:command("coop_stophost")
    lan:command("connect 192.168.1.10") -- before the close has ended
    byCode:command("coop_join " .. invite)
    Builder.step({ lan, byCode }, 25)
    eq(lan:said("192.168.x.x:25560 closed the session. You are offline; coop_reconnect joins again once they host."), 1,
        lan:consoleText())
    eq(byCode:said("the host closed the session. You are offline; coop_reconnect joins again once they host."), 1,
        byCode:consoleText())
    local dials = lan.api.connects + byCode.api.connects
    seconds({ host, lan, byCode }, 30)
    eq(lan.api.connects + byCode.api.connects, dials, "nobody retries")
    eq(lan:said("lost the connection"), 0)
    truthy(lan:settingsText():find("last_host=d1|192.168.1.10|25560|", 1, true), "the last host is kept")
end)

test("coop_admission open lets anyone with the address in; invite turns codes back on", function()
    FakeNet.reset()
    Builder.defineAssets()
    local relays = {}
    local host = Builder.client("Host", relays, "F02", { net = copy(HOST_NET), files = files("Host") })
    host:command("host")
    Builder.step({ host }, 25)
    eq(host:command("coop_admission"),
        "admission: invite (players need your invite code; remembered friends and your own network get in)")
    eq(host:command("coop_admission OPEN"), "admission: open (saved): anyone who knows your address can join, as in 1.1.0")
    truthy(host:settingsText():find("admission=open", 1, true))
    eq(host.api.config.admission, "open", "handed to the DLL at once")
    truthy(host:command("coop_status"):find("  admission: open (coop_admission invite turns codes on)", 1, true))
    local s1 = Builder.client("S1", { ["203.0.113.20"] = relays["127.0.0.1"] }, "F02", { net = copy(FRIEND_NET) })
    s1:command("connect 203.0.113.20")
    Builder.step({ host, s1 }, 10)
    truthy(s1.app.connection:id(), "in without a code")
    eq(host:command("coop_admission invite"), "admission: invite (saved): players need your invite code")
    local s2 = Builder.client("S2", { ["203.0.113.20"] = relays["127.0.0.1"] }, "F02", { net = { lan = "10.9.9.9", public = "24.1.2.3" } })
    s2:command("connect 203.0.113.20")
    Builder.step({ host, s2 }, 5)
    eq(s2:said("uses invite codes"), 1, s2:consoleText())
    eq(host:command("coop_admission everyone"), "usage: coop_admission [invite|open]")
    local again = Builder.relaunch(host, relays)
    again:command("coop_admission open")
    truthy(again:command("host"):find("admission: open, anyone who knows your address joins", 1, true), "said at host start")
end)

test("coop_invite new retires the old code: a friend still holding it is not let in", function()
    local host, friend, invite, _, relays = joined()
    local oldToken = host:settingsText():match("invite_token=(%x+)")
    local reply = host:command("coop_invite new")
    local new = codeIn(reply, "SBJ1")
    truthy(new and new ~= invite, reply)
    truthy(reply:find("new invite code: " .. new .. " (copied)", 1, true), reply)
    truthy(reply:find("the old code stops working; remembered friends need the new one too", 1, true), reply)
    falsy(host:settingsText():find(oldToken, 1, true), "the new token is saved")
    truthy(host.files[CODES]:find("invite=" .. new, 1, true))
    eq(host.api.copies[#host.api.copies], "coop_join " .. new, "copied as the friend's command: typed")
    friend = Builder.relaunch(friend, {})
    host = Builder.relaunch(host, relays)
    host:command("host")
    seconds({ host, friend }, 40)
    falsy(friend.app.connection:id(), "the old invite's token no longer matches: " .. friend:consoleText())
    host:command("coop_stophost")
    Builder.step({ host }, 3)
    eq(host:command("coop_invite"), "not hosting: type host first (your invite code comes with it)")
    local before = host:settingsText():match("invite_token=(%x+)")
    eq(host:command("coop_invite new"), "your old invite code is retired: host makes a new one (remembered friends need it too)")
    falsy(host:settingsText():find("invite_token=" .. before, 1, true), "the token is not the retired one")
    eq(host:command("coop_invite again"), "usage: coop_invite [new]")
    -- the next host in the same game run must not bring the retired token back
    host:command("host")
    Builder.step({ host }, 25)
    falsy(host:settingsText():find("invite_token=" .. before, 1, true), "not restored by the next host: " .. host:settingsText())
    local stranger = Builder.client("Stranger", {}, "F02", { net = { lan = "10.20.0.4", public = "24.5.6.7", flags = 0x25 },
        files = files("Stranger") })
    stranger:command("coop_join " .. new)
    Builder.step({ host, stranger }, JOIN_TICKS)
    eq(host:command("coop_accept " .. lastCode(stranger, "SBA1")), "that reply code was made for another invite: they "
        .. "coop_join your current invite (coop_invite shows it) and send you the new reply code")
end)

test("coop_netcheck prints the router verdict once the check is done", function()
    FakeNet.reset()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02", { net = copy(FRIEND_NET) })
    eq(solo:command("coop_netcheck"), "checking your router with public STUN servers (about 10 s)...")
    eq(solo:command("coop_netcheck"), "the network check is still running (about 10 s)")
    seconds({ solo }, 1)
    eq(solo:said("network check"), 0, "still running")
    seconds({ solo }, 2)
    eq(solo:said("network check: your router: endpoint-independent mapping, port kept, address-and-port filtering"), 1,
        solo:consoleText())
    solo.api.netSummary = "53"
    solo:command("coop_netcheck")
    seconds({ solo }, 3)
    eq(solo:said("network check: " .. NatVerdict.router(53)), 1, solo:consoleText())
end)

test("lines said before the in-game console exists are shown once it does", function()
    FakeNet.reset()
    Builder.defineAssets()
    local c = Builder.client("Late", {}, "F02", { noConsole = true,
        files = files("Late", "last_host=d1|198.51.100.20|25560|" .. Builder.EPOCH .. "\n") })
    Builder.step({ c }, 3)
    eq(#c.consoleLines, 0, "no console yet")
    truthy(c:logText():find("auto-connecting to 198.51.x.x:25560", 1, true), "the log has it at once")
    c.viewport.ViewportConsole.valid = true
    Builder.step({ c }, 40)
    eq(c:said("auto-connecting to 198.51.x.x:25560 (your last host)... coop_autoconnect off stops this."), 1, c:consoleText())
    eq(c.app.console:waiting(), 0)
    truthy(c.consoleLines[1]:find("auto-connecting", 1, true), "in the order said")
end)

test("an older SBCoopNet.dll: hosting and joining by address still work, the invite commands say why not", function()
    FakeNet.reset()
    Builder.defineAssets()
    local relays = {}
    local host = Builder.client("Host", relays, "F02", { net = copy(HOST_NET) })
    host.api.makeOld()
    local reply = host:command("host")
    truthy(reply:find("hosting on port 25560; friends type: connect <your-ip>", 1, true), reply)
    truthy(reply:find("invite codes are off: this SBCoopNet.dll is older than the mod", 1, true), reply)
    local code = InviteCodec.encode("invite", { public = { ip = "203.0.113.20", port = 25560 }, lan = { ip = "192.168.1.10",
        port = 25560 }, flags = 0x35, token = "\1\2\3\4\5\6\7\8" })
    for _, command in ipairs({ "coop_invite", "coop_invite new", "coop_accept SBA1-294GY2-8YCFDC-1A000N-HXM9D1-PB1X8B-WA",
        "coop_accept paste", "coop_code", "coop_netcheck", "coop_admission", "coop_join " .. code, "connect " .. code,
        "coop_join paste" }) do
        local answer = host:command(command)
        truthy(answer:find("older than the mod", 1, true), command .. ": " .. answer)
    end
    truthy(host:command("coop_status"):find("invite: not available", 1, true))
    local friend = Builder.client("Friend", { ["203.0.113.20"] = relays["127.0.0.1"] }, "F02", { net = copy(FRIEND_NET) })
    friend.api.makeOld()
    friend:command("connect 203.0.113.20")
    Builder.step({ host, friend }, 20)
    truthy(friend.app.connection:id(), "an old host lets anyone in, as 1.1.0 did")
    local late = Builder.client("Late", {}, "F02", { files = files("Late", "last_host=p1|" .. code .. "|Host|1\n") })
    late.api.makeOld()
    Builder.step({ late }, 3)
    truthy(late:consoleText():find("older than the mod", 1, true), late:consoleText())
    for _, c in ipairs({ host, friend, late }) do falsy(c:logText():find("tick failed", 1, true), c:logText()) end
end)

test("auto_print_code=false keeps the invite code off the console until coop_invite", function()
    FakeNet.reset()
    Builder.defineAssets()
    local host = Builder.client("Host", {}, "F02", { net = copy(HOST_NET), files = files("Host", "auto_print_code=false\n") })
    local reply = host:command("host")
    truthy(reply:find("invite: ready (coop_invite shows it)", 1, true), reply)
    Builder.step({ host }, 40)
    eq(host:said("your invite code"), 0)
    eq(host:said("your public address: 203.0.113.20:25560"), 1, "the network verdict is still said")
    eq(#host.api.copies, 0)
    truthy(host:command("coop_invite"):find("your invite code: SBJ1-", 1, true))
end)

test("a symmetric-NAT joiner and a strict host: the pair verdict, then the one-way text, and no link", function()
    local host, friend, _, reply = invited({ friendNet = { lan = "192.168.0.5", public = "73.15.9.30", flags = 0x22 } })
    eq(friend:said(NatVerdict.PAIR_FAILS), 1, friend:consoleText())
    truthy(friend:said("your router: a new public port for each destination (symmetric NAT), changes your port") == 1)
    host:command("coop_accept " .. reply)
    seconds({ host, friend }, 5)
    eq(friend:said("the host is answering"), 1)
    eq(friend:said("(one way)"), 0, "not before 10 s")
    seconds({ host, friend }, 8)
    eq(friend:said("the host reaches you but your packets do not reach them (one way): their router or firewall drops "
        .. "them. Send your reply code again; if that fails, let the other one host or use a VPN."), 1,
        friend:consoleText())
    seconds({ host, friend }, 30)
    eq(friend:said("(one way)"), 1, "once")
    falsy(friend.app.connection:id())
end)

test("one player id twice (a copied Mods folder) is warned about once", function()
    FakeNet.reset()
    Builder.defineAssets()
    local relays = {}
    local host = Builder.client("Host", relays, "F02", { net = copy(HOST_NET), files = files("Host") })
    host:command("host")
    Builder.step({ host }, 25)
    local hostId = host:settingsText():match("player_id=(%x+)")
    local shared = "player_id=0123456789abcdef\n"
    local function lanClient(name, ip, extra)
        return Builder.client(name, { ["192.168.1.10"] = relays["127.0.0.1"] }, "F02",
            { net = { lan = ip, public = "203.0.113.20" }, files = files("Twin", extra) })
    end
    local a, b = lanClient("A", "192.168.1.21", shared), lanClient("B", "192.168.1.22", shared)
    a:command("connect 192.168.1.10")
    b:command("connect 192.168.1.10")
    Builder.step({ host, a, b }, 20)
    eq(host:said("Twin and another player share one player id: a copied Mods\\SBCoop folder? On one PC delete the "
        .. "player_id line in Mods\\SBCoop\\settings.txt and restart that game."), 1, host:consoleText())
    eq(host:said("remembered Twin"), 1, "one friend record for the id")
    local mirror = lanClient("C", "192.168.1.23", "player_id=" .. hostId .. "\n")
    mirror:command("connect 192.168.1.10")
    Builder.step({ host, mirror }, 20)
    eq(host:said("Twin and you share one player id"), 1, host:consoleText())
    eq(host:said("remembered"), 1, "the host never remembers its own id")
end)

test("coop_status says the invite is ready without printing it; a dial by code and the friends show", function()
    local host, friend, invite, reply = invited()
    local status = host:command("coop_status")
    truthy(status:find("  invite: ready (coop_invite shows it)", 1, true), status)
    falsy(status:find(invite, 1, true), "the status never prints the code itself")
    local joining = friend:command("coop_status")
    truthy(joining:find("connecting to the host (invite code)", 1, true), joining)
    truthy(joining:find("  joining by invite code: dialing; reply code: ready (coop_code copies it)", 1, true), joining)
    host:command("coop_accept " .. reply)
    Builder.step({ host, friend }, 40)
    truthy(host:command("coop_status"):find("  friends: Friend (coop_forget <name>|all)", 1, true))
    truthy(friend:command("coop_status"):find("  auto-connect: on (last host: Host, by invite code, seen ", 1, true))
end)

test("without a STUN answer the host says so, prints a LAN-only invite, and a friend on its LAN gets in by code", function()
    local host, friend = world({ hostNet = { lan = "192.168.1.10", public = "203.0.113.20", flags = 0x35, stun = false },
        friendNet = { lan = "192.168.1.30", public = "203.0.113.20", flags = 0x25 }, friendFiles = files("Lan") })
    host:command("host")
    Builder.step({ host }, 25)
    eq(host:said("no STUN server answered (no answer from 2 STUN servers): only players on your own network can join "
        .. "with your invite"), 1, host:consoleText())
    local invite = lastCode(host, "SBJ1")
    local f = assert(InviteCodec.decode(invite, "invite"))
    eq(f.public.ip, "0.0.0.0", "LAN only"); eq(f.lan.ip, "192.168.1.10")
    friend:command("coop_join " .. invite)
    Builder.step({ host, friend }, 40)
    truthy(friend.app.connection:id(), "the LAN path needs no coop_accept: " .. friend:consoleText())
    eq(friend.api.dial().path, "lan")
    eq(friend:settingsText():match("last_host=p1|([^|]+)|"), invite, "the endpoint that answered is the code's own")
end)

test("a joiner whose STUN gets no answer shows a LAN-only reply code and says why; no verdict is guessed", function()
    local host, friend = world({ friendNet = { lan = "192.168.0.5", public = "73.15.9.30", flags = 0x25, stun = false } })
    host:command("host")
    Builder.step({ host }, 25)
    friend:command("coop_join " .. lastCode(host, "SBJ1"))
    Builder.step({ host, friend }, 100)
    local reply = lastCode(friend, "SBA1")
    local f = assert(InviteCodec.decode(reply, "reply"), friend:consoleText())
    eq(f.public.ip, "0.0.0.0", "LAN only"); eq(f.lan.ip, "192.168.0.5")
    eq(friend:said("no STUN server answered: codes work on your own network only (is the internet up?)"), 1,
        friend:consoleText())
    eq(friend:said(NatVerdict.PAIR_FAILS), 0, "not measured: no pair verdict")
end)

test("a warning that comes with a started dial (a busy client port) is shown", function()
    local host, friend = world()
    host:command("host")
    Builder.step({ host }, 25)
    friend.api.dialWarning = "UDP port 25562 is busy (another copy of the game?); using port 50123, so your reply code "
        .. "lasts this session"
    eq(friend:command("coop_join " .. lastCode(host, "SBJ1")), "joining by invite code: your reply code follows in a few "
        .. "seconds...\nUDP port 25562 is busy (another copy of the game?); using port 50123, so your reply code lasts this session")
    truthy(friend.app.connection:target(), "the dial goes on")
end)

test("coop_code copies the reply code while joining and the invite while hosting", function()
    local host, friend, invite, reply = invited()
    eq(friend:command("coop_code"), "your reply code: " .. reply .. " (copied)")
    eq(friend.api.copies[#friend.api.copies], reply)
    eq(host:command("coop_code"), "your invite code: " .. invite .. " (copied)")
    eq(host.api.copies[#host.api.copies], "coop_join " .. invite, "the invite goes out as the friend's command")
    local solo = Builder.client("Solo", {}, "F02", { net = { lan = "10.60.0.2", public = "24.6.6.6" } })
    eq(solo:command("coop_code"), "no code yet: host makes your invite code, coop_join makes your reply code")
end)

test("coop_help has a line for every command", function()
    FakeNet.reset()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02", { net = { lan = "10.70.0.2", public = "24.7.7.7" } })
    local help = solo:command("coop_help")
    local names = {}
    for name in pairs(solo.commands) do names[#names + 1] = name end
    table.sort(names)
    for _, name in ipairs(names) do
        if name ~= "coop_host" and name ~= "coop_connect" then -- aliases of host and connect
            truthy(help:find(name, 1, true), name .. " is missing from coop_help")
        end
    end
    for line in help:gmatch("[^\n]+") do truthy(#line <= 200, line) end
end)

test("a code that comes more than 10 s after the command is not copied; the host hears when it changes", function()
    local net = copy(HOST_NET)
    net.stunDelay = 20000
    local host, friend = world({ hostNet = net, friendNet = { lan = "192.168.0.5", public = "73.15.9.30", flags = 0x25,
        stunDelay = 12000 } })
    host:command("host")
    seconds({ host }, 16)
    eq(host:said("no public address yet: this invite works on your own network for now"), 1, host:consoleText())
    local lanOnly = lastCode(host, "SBJ1")
    eq(host:said("your invite code: " .. lanOnly .. " (coop_code copies it)"), 1, host:consoleText())
    eq(#host.api.copies, 0, "16 s after host: not copied")
    seconds({ host }, 5)
    eq(host:said("your invite code changed (your public address is now 203.0.113.20:25560): coop_invite shows it "
        .. "(coop_code copies it)"), 1, host:consoleText())
    eq(#host.api.copies, 0)
    local public = codeIn(host:command("coop_code"), "SBJ1")
    truthy(public ~= lanOnly)
    eq(host.api.copies[1], "coop_join " .. public, "coop_code copies the new one")
    friend:command("coop_join " .. public)
    seconds({ host, friend }, 13)
    local reply = lastCode(friend, "SBA1")
    eq(friend:said("your reply code: " .. reply .. " (coop_code copies it)"), 1, friend:consoleText())
    eq(#friend.api.copies, 0, "12 s after coop_join: not copied")
end)
