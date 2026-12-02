-- Unit tests of the 1.2.0 invite-joining classes against small fakes (spec 1.2.0 sections 1, 5-9).
local Builder = require("client_builder")
local Clipboard = require("Clipboard")
local CodeText = require("CodeText")
local FriendBook = require("FriendBook")
local GameConsole = require("GameConsole")
local InviteCodec = require("InviteCodec")
local Log = require("Log")
local NatVerdict = require("NatVerdict")
local NetCheck = require("NetCheck")
local NetLink = require("NetLink")
local NetSettings = require("NetSettings")
local PeerBook = require("PeerBook")
local Settings = require("Settings")

local function quietLog()
    local lines = {}
    return Log.new("[t] ", function(t) lines[#lines + 1] = t end, false), lines
end

local PATH = "C:/fake/SBCoop/settings.txt"
local function settingsOn(files, log)
    local fs = Builder.memoryFs(files)
    local s = Settings.new(PATH, fs, log or quietLog())
    s:load()
    return s, fs
end

local function count(text, part)
    local n, at = 0, 1
    while true do
        local s, e = text:find(part, at, true)
        if not s then return n end
        n, at = n + 1, e + 1
    end
end

-- Vectors computed with Python's base64.b32encode (RFC 4648 bit order) mapped to the Crockford
-- alphabet, and binascii-style CRC-16/CCITT-FALSE.
local TOKEN = "\1\2\3\4\5\6\7\8"
local INVITE = "SBJ1-275G0W-8MCFCC-1A0119-HXGD81-081G81-860W46-3YR" -- 203.0.113.20:25560, 192.168.1.10:25560, 0x35
local REPLY = "SBA1-294GY2-8YCFDC-1A000N-HXM9D1-PB1X8B-WA"         -- 73.15.9.30:25562, 192.168.0.5:25562, 0x25

-- ---- InviteCodec ----------------------------------------------------------------------------------
test("CRC-16/CCITT-FALSE and Crockford Base32 match the reference vectors", function()
    eq(InviteCodec.crc16("123456789"), 0x29B1, "the standard check value")
    eq(InviteCodec.toBase32("\255"), "ZW")
    eq(InviteCodec.toBase32("\0\0\0\0\0"), "00000000")
    eq(InviteCodec.toBase32("Hello!"), "91JPRV3F44")
    eq(InviteCodec.toBase32("\222\173\190\239"), "VTPVXVR")
    local seq = {}
    for i = 1, 24 do seq[i] = string.char(i) end
    eq(InviteCodec.toBase32(table.concat(seq)), "041061050R3GG28A1C60T3GF208H44RM2MB1E60")
    eq(InviteCodec.fromBase32("041061050R3GG28A1C60T3GF208H44RM2MB1E60", 24), table.concat(seq), "round trip")
    eq(InviteCodec.fromBase32("zw", 1), "\255", "lower case reads")
    eq(InviteCodec.fromBase32("ZX", 1), nil, "stray padding bits are refused")
    eq(InviteCodec.fromBase32("ZU", 1), nil, "U is not in the alphabet")
    eq(InviteCodec.fromBase32("ZW0", 1), nil, "one character too many")
end)

test("invite and reply codes encode to the reference codes and read back", function()
    local code = InviteCodec.encode("invite", { public = { ip = "203.0.113.20", port = 25560 },
        lan = { ip = "192.168.1.10", port = 25560 }, flags = 0x35, token = TOKEN })
    eq(code, INVITE)
    local f = assert(InviteCodec.decode(INVITE, "invite"))
    eq(f.kind, "invite"); eq(f.public.ip, "203.0.113.20"); eq(f.public.port, 25560)
    eq(f.lan.ip, "192.168.1.10"); eq(f.lan.port, 25560); eq(f.flags, 0x35); eq(f.token, TOKEN)
    eq(InviteCodec.encode("reply", { public = { ip = "73.15.9.30", port = 25562 }, lan = { ip = "192.168.0.5", port = 25562 },
        flags = 0x25, tag = "\161\178\195\212" }), REPLY)
    local r = assert(InviteCodec.decode(REPLY))
    eq(r.kind, "reply"); eq(r.tag, "\161\178\195\212"); eq(r.flags, 0x25)
    truthy(InviteCodec.decode(INVITE:lower():gsub("%-", " "), "invite"), "any case, dashes or spaces")
    truthy(InviteCodec.decode(INVITE:gsub("0", "O"), "invite"), "O reads as 0")
end)

test("a bad code gives the DLL's typed error", function()
    local typo = INVITE:sub(1, 10) .. (INVITE:sub(11, 11) == "Z" and "Y" or "Z") .. INVITE:sub(12)
    eq(select(2, InviteCodec.decode(typo, "invite")), "mistyped", "one character changed: the CRC")
    eq(select(2, InviteCodec.decode(INVITE:sub(1, -2), "invite")), "mistyped", "one character short")
    eq(select(2, InviteCodec.decode(REPLY, "invite")), "wrong_kind")
    eq(select(2, InviteCodec.decode(INVITE, "reply")), "wrong_kind")
    eq(select(2, InviteCodec.decode("SBJ2" .. INVITE:sub(5), "invite")), "newer_version")
    eq(select(2, InviteCodec.decode("hello", "invite")), "mistyped")
    eq(select(2, InviteCodec.decode(string.rep("SBJ1", 40), "invite")), "mistyped", "bounded")
    local none = InviteCodec.encode("invite", { public = { ip = "0.0.0.0", port = 0 }, lan = { ip = "0.0.0.0", port = 0 },
        flags = 8, token = TOKEN })
    eq(select(2, InviteCodec.decode(none, "invite")), "bad_address", "no endpoint at all")
end)

test("an invite moves to the host endpoint that answered; the token stays", function()
    local moved = assert(InviteCodec.withEndpoint(INVITE, "203.0.113.20:31000", "public"))
    local f = assert(InviteCodec.decode(moved, "invite"))
    eq(f.public.port, 31000); eq(f.public.ip, "203.0.113.20"); eq(f.lan.ip, "192.168.1.10"); eq(f.token, TOKEN)
    local lan = assert(InviteCodec.decode(InviteCodec.withEndpoint(INVITE, "192.168.1.77:25570", "lan"), "invite"))
    eq(lan.lan.ip, "192.168.1.77"); eq(lan.lan.port, 25570); eq(lan.public.port, 25560)
    eq(InviteCodec.withEndpoint(INVITE, "203.0.113.20:25560", "public"), INVITE, "unchanged: the same code")
    for _, bad in ipairs({ "203.0.113.20", "203.0.113.20:0", "203.0.113.256:1", "host:1", "" }) do
        eq(InviteCodec.withEndpoint(INVITE, bad, "public"), nil, bad)
    end
    eq(InviteCodec.withEndpoint(REPLY, "203.0.113.20:31000", "public"), nil, "a reply is not moved")
end)

-- ---- CodeText --------------------------------------------------------------------------------------
test("a typed code is every parameter joined, its kind read from the prefix in any case", function()
    eq(CodeText.join({ "SBJ1-ABCDEF-", "GHJKMN", " x " }), "SBJ1-ABCDEF-GHJKMNx")
    eq(CodeText.kind(INVITE), "invite"); eq(CodeText.kind(REPLY), "reply")
    eq(CodeText.kind("sbj1-abc"), "invite"); eq(CodeText.kind("SBJl-abc"), "invite", "l reads as 1")
    local kind, version = CodeText.kind("SBJ2-abc")
    eq(kind, "invite"); eq(version, 2)
    for _, other in ipairs({ "hello", "SB", "SBX1-", "", "10.0.0.5" }) do eq(CodeText.kind(other), nil, other) end
    truthy(CodeText.usable(INVITE)); falsy(CodeText.usable(INVITE .. "!")); falsy(CodeText.usable(string.rep("A", 100)))
end)

test("pasted text loses a leading console command (the host copies 'coop_join <code>' since 1.2.18)", function()
    eq(CodeText.withoutCommand("coop_join " .. INVITE), INVITE)
    eq(CodeText.withoutCommand("  COOP_JOIN   " .. INVITE .. "\r\n"), INVITE, "any case, spaces and a line end")
    eq(CodeText.withoutCommand("connect " .. INVITE), INVITE)
    eq(CodeText.withoutCommand("coop_accept " .. REPLY), REPLY)
    eq(CodeText.withoutCommand(INVITE), INVITE, "a bare code stays")
    eq(CodeText.withoutCommand("hello there"), "hello there", "other words stay")
    eq(CodeText.withoutCommand("coop_join"), "coop_join", "the word alone stays")
    eq(CodeText.withoutCommand(nil), nil)
end)

test("the log form of a code keeps only its last 4 characters", function()
    eq(CodeText.redactCodes("your invite code: " .. INVITE .. " (copied)"), "your invite code: SBJ1-...-63YR (copied)")
    eq(CodeText.redactCodes(REPLY), "SBA1-...-8BWA")
    eq(CodeText.redactCodes(INVITE:lower()), "SBJ1-...-63YR", "any case")
    eq(CodeText.redactCodes((INVITE:gsub("%-", ""))), "SBJ1-...-63YR", "no dashes")
    eq(CodeText.redactCodes(INVITE .. " and " .. REPLY), "SBJ1-...-63YR and SBA1-...-8BWA", "two codes")
    eq(CodeText.redactCodes("SBJ1 is the prefix"), "SBJ1 is the prefix", "too short to be a code")
end)

test("IP addresses are masked to a.b.x.x; versions, times and ports stay", function()
    eq(CodeText.maskIps("connected to 203.0.113.7:25560 as #1."), "connected to 203.0.x.x:25560 as #1.")
    eq(CodeText.maskIps("at 10.0.0.5."), "at 10.0.x.x.", "a sentence dot")
    eq(CodeText.maskIps("SBCoop 1.2.0 and 1.2.3.4.5"), "SBCoop 1.2.0 and 1.2.3.4.5")
    eq(CodeText.maskIps("999.1.1.1"), "999.1.1.1", "not an address")
    eq(CodeText.maskIps("seen 2026-11-28 10:30"), "seen 2026-11-28 10:30")
    eq(CodeText.maskIps("fe80::1 and [2001:db8:85a3::8a2e:370:7334]:25561"), "fe80:x:x and [2001:x:x]:25561")
    local once = CodeText.maskIps("203.0.113.20")
    eq(CodeText.maskIps(once), once, "masking twice changes nothing")
    eq(CodeText.forLog("join " .. INVITE .. " at 203.0.113.20"), "join SBJ1-...-63YR at 203.0.x.x")
end)

test("the DLL's typed errors are told in words for each side", function()
    truthy(CodeText.explain("mistyped", "join"):find("typo", 1, true))
    truthy(CodeText.explain("wrong_kind", "join"):find("that is a reply code", 1, true))
    truthy(CodeText.explain("wrong_kind", "accept"):find("that is an invite code", 1, true))
    truthy(CodeText.explain("tag_mismatch", "accept"):find("another invite", 1, true))
    truthy(CodeText.explain("newer_version", "join"):find("newer SBCoop", 1, true))
    truthy(CodeText.explain("bad_address", "join"):find("cannot be used", 1, true))
    truthy(CodeText.explain("own_endpoint", "accept"):find("your own address", 1, true))
    truthy(CodeText.explain("busy", "accept"):find("8 friends", 1, true))
    eq(CodeText.explain("something new", "join"), nil, "unknown errors are shown as they are by the caller")
end)

-- ---- NatVerdict ------------------------------------------------------------------------------------
test("the pair verdict and the auto-reconnect verdict follow spec section 5", function()
    local XFI, EIM_ADF, EDM, NO_NAT = 0x35, 0x25, 0x22, 0x13
    truthy(NatVerdict.pairFails(XFI, EDM), "APDF host, endpoint-dependent joiner")
    falsy(NatVerdict.pairFails(EIM_ADF, EDM), "an address-filtering host can be reached")
    falsy(NatVerdict.pairFails(XFI, EIM_ADF))
    eq(NatVerdict.reconnect(XFI, EIM_ADF), "works", "both keep their ports")
    eq(NatVerdict.reconnect(XFI, EDM), "codes", "a strict host and a joiner whose port changes")
    eq(NatVerdict.reconnect(EIM_ADF, EDM), "works", "the host filters by address only")
    eq(NatVerdict.reconnect(XFI, NO_NAT), "works", "no NAT keeps its port")
    eq(NatVerdict.reconnect(XFI, 0x08), nil, "a LAN-only side tells nothing")
    eq(NatVerdict.reconnect(0x30, EIM_ADF), nil, "an unmeasured mapping tells nothing")
    eq(NatVerdict.reconnectText(XFI, EIM_ADF), NatVerdict.RECONNECT_WORKS)
    truthy(NatVerdict.reconnectText(XFI, EDM):find("each session needs a reply code", 1, true))
    eq(NatVerdict.router(XFI), "your router: one public port for every destination, keeps your port, lets in only the "
        .. "exact address and port you contacted")
    truthy(NatVerdict.router(0x08):find("own network only", 1, true))
    falsy(NatVerdict.router(0x06):find("changes your port", 1, true), "0x06 keeps the port")
    truthy(NatVerdict.router(0x02):find("changes your port", 1, true))
    eq(NatVerdict.read("0x35").filtering, 3, "text flags read too")
    eq(NatVerdict.read(999).known, false, "out of range reads as unknown")
end)

-- ---- Settings: atomic save and the backup ---------------------------------------------------------
test("settings are saved through settings.txt.tmp and the last good file is kept as .bak", function()
    local files = {}
    local s, fs = settingsOn(files)
    s:set("name", "Nova")
    truthy(s:save())
    eq(files[PATH], "name=Nova\n")
    eq(files[PATH .. ".bak"], nil, "nothing to keep yet")
    eq(files[PATH .. ".tmp"], nil, "the temporary file is renamed away")
    eq(fs.log[1], "write " .. PATH .. ".tmp", "the new content goes to the .tmp first")
    s:set("auto_connect", "off")
    fs.log = {}
    truthy(s:save())
    eq(files[PATH], "auto_connect=off\nname=Nova\n")
    eq(files[PATH .. ".bak"], "name=Nova\n", "the previous file")
    eq(table.concat(fs.log, ";"), table.concat({ "write " .. PATH .. ".tmp", "remove " .. PATH .. ".bak",
        "rename " .. PATH .. " " .. PATH .. ".bak", "rename " .. PATH .. ".tmp " .. PATH }, ";"), "the order")
end)

test("a failed write leaves the old settings.txt as it was", function()
    local files = { [PATH] = "name=Nova\n" }
    local s, fs = settingsOn(files)
    s:set("name", "Other")
    fs.failWrite[PATH .. ".tmp"] = true
    falsy(s:save())
    eq(files[PATH], "name=Nova\n"); eq(files[PATH .. ".tmp"], nil); eq(files[PATH .. ".bak"], nil)
    fs.failWrite[PATH .. ".tmp"] = nil
    local realRename = fs.rename
    fs.rename = function(from, to) if from == PATH .. ".tmp" then return nil, "locked" end return realRename(from, to) end
    falsy(s:save(), "the last rename fails")
    eq(files[PATH], "name=Nova\n", "the last good file is put back")
    eq(files[PATH .. ".tmp"], nil)
end)

test("load falls back to settings.txt.bak when settings.txt is empty, missing or has no name", function()
    for _, main in ipairs({ "", "auto_connect=on\n", false }) do
        local files = { [PATH .. ".bak"] = "name=Nova\nplayer_id=0123456789abcdef\n" }
        if main then files[PATH] = main end
        local log, lines = quietLog()
        local s = settingsOn(files, log)
        eq(s:get("name"), "Nova", tostring(main))
        eq(s:get("player_id"), "0123456789abcdef")
        eq(#lines, 1, "one warning")
        truthy(s:save())
        eq(files[PATH], "name=Nova\nplayer_id=0123456789abcdef\n", "the main file is whole again")
        eq(files[PATH .. ".bak"], "name=Nova\nplayer_id=0123456789abcdef\n", "the good backup is not overwritten by the damaged file")
    end
    local s = settingsOn({ [PATH] = "name=Nova\n", [PATH .. ".bak"] = "name=Old\n" })
    eq(s:get("name"), "Nova", "a good main file wins")
    eq(settingsOn({}):get("name"), nil, "neither file: empty")
end)

test("settings list keys by prefix and ignore an oversized file past 256 keys", function()
    local lines = {}
    for i = 1, 400 do lines[i] = "k" .. i .. "=v" end
    local s = settingsOn({ [PATH] = "name=R\nfriend_2=b\nfriend_1=a\n" .. table.concat(lines, "\n") })
    eq(table.concat(s:keys("friend_"), ","), "friend_1,friend_2")
    local n = 0
    for _ in pairs(s._values) do n = n + 1 end
    truthy(n <= 256, "bounded: " .. n)
end)

-- ---- FriendBook ------------------------------------------------------------------------------------
local ID1, ID2 = "a1a2a3a4a5a6a7a8", "b1b2b3b4b5b6b7b8"

test("friends are kept by player id, at most 16, the one seen longest ago evicted", function()
    local files = { [PATH] = "name=Host\n" }
    local s = settingsOn(files)
    local book = FriendBook.new(s, quietLog(), function() return 1000 end)
    local r = book:remember(ID1, "Bob", "73.15.9.30:25562", "192.168.0.5:25562", 1000)
    truthy(r.added)
    truthy(files[PATH]:find("friend_1=f1|" .. ID1 .. "|Bob|73.15.9.30:25562|192.168.0.5:25562|1000", 1, true), files[PATH])
    falsy(book:remember(ID1:upper(), "Bobby", "73.15.9.30:25562", "", 1001).added, "the same id, any case: no new friend")
    eq(book:count(), 1)
    eq(book:all()[1].name, "Bobby", "the name follows"); eq(book:all()[1].lan, "192.168.0.5:25562", "an empty LAN keeps the old")
    for i = 1, 15 do book:remember(string.format("%016x", i), "P" .. i, "1.2.3." .. i .. ":25562", "", 2000 + i) end
    eq(book:count(), 16)
    local evicted = book:remember("c1c2c3c4c5c6c7c8", "New", "5.6.7.8:25562", "", 3000)
    eq(evicted.evicted, "Bobby", "the oldest one goes")
    eq(book:count(), 16)
    eq(#s:keys("friend_"), 16)
    eq(book:remember("0000000000000000", "Zero", "5.6.7.8:1", "", 1), nil, "no player id")
    eq(book:remember("xyz", "Bad", "5.6.7.8:1", "", 1), nil)
    eq(book:remember(ID2, "Bad", "not an endpoint", "", 1), nil)
end)

test("a friend's seen time alone is written at most once a minute", function()
    local files = { [PATH] = "name=Host\n" }
    local s, fs = settingsOn(files)
    local book = FriendBook.new(s, quietLog(), os.time)
    book:remember(ID1, "Bob", "73.15.9.30:25562", "", 1000)
    local function writes() local n = 0 for _, l in ipairs(fs.log) do if l:find("^write") then n = n + 1 end end return n end
    local before = writes()
    book:remember(ID1, "Bob", "73.15.9.30:25562", "", 1030)
    eq(writes(), before, "30 s later, only the seen time: not written")
    book:remember(ID1, "Bob", "73.15.9.30:25562", "", 1061)
    eq(writes(), before + 1, "a minute after the last write: written")
    book:remember(ID1, "Bob", "73.15.9.30:40000", "", 1062)
    eq(writes(), before + 2, "a new endpoint is written at once")
    truthy(files[PATH]:find("73.15.9.30:40000|", 1, true))
end)

test("junk friend lines are ignored with one warning, duplicates keep the newest", function()
    local log, lines = quietLog()
    local s = settingsOn({ [PATH] = "name=Host\nfriend_1=f1|" .. ID1 .. "|Bob|1.2.3.4:5|5.6.7.8:9|100\nfriend_2=garbage|secret\n"
        .. "friend_3=f1|" .. ID1 .. "|Bobby|1.2.3.4:6||200\nfriend_x=f1|zz|Bad|||1\n" }, log)
    local book = FriendBook.new(s, log, os.time)
    eq(book:count(), 1)
    eq(book:all()[1].name, "Bobby"); eq(book:all()[1].pub, "1.2.3.4:6")
    eq(#lines, 1, "one warning")
    falsy(lines[1]:find("secret", 1, true), "the value is not echoed")
end)

test("friends are forgotten by name in any case, or all", function()
    local s = settingsOn({ [PATH] = "name=Host\n" })
    local book = FriendBook.new(s, quietLog(), os.time)
    book:remember(ID1, "Bob", "1.2.3.4:5", "", 100)
    book:remember(ID2, "Ann", "1.2.3.5:5", "", 200)
    eq(#book:recent(200 + 30 * 86400, 30 * 86400), 1, "only Ann was seen within 30 days")
    eq(#book:forget("nobody"), 0)
    eq(book:forget("BOB")[1].id, ID1)
    eq(book:count(), 1)
    eq(#book:forget("all"), 1)
    eq(book:count(), 0)
    eq(#s:keys("friend_"), 0)
end)

-- ---- PeerBook: p1 records -------------------------------------------------------------------------
test("the last invite host is a p1 record with its code and name; junk is ignored", function()
    local s = settingsOn({ [PATH] = "name=Joiner\n" })
    local log, lines = quietLog()
    local book = PeerBook.new(s, log, function() return 5000 end)
    truthy(book:setLastInviteHost(INVITE, "Nova|x\n"))
    eq(s:get("last_host"), "p1|" .. INVITE .. "|Novax|5000")
    local last = book:lastHost()
    eq(last.kind, "invite"); eq(last.code, INVITE); eq(last.hostName, "Novax"); eq(last.seen, 5000)
    falsy(book:setLastInviteHost(REPLY, "R"), "a reply code is no invite")
    falsy(book:setLastInviteHost("not a code", "R"))
    for _, junk in ipairs({ "p1|" .. REPLY .. "|R|1", "p1|nonsense|R|1", "p1|" .. INVITE .. "|R", "p1|" .. INVITE .. "|R|x" }) do
        s:set("last_host", junk)
        eq(book:lastHost(), nil, junk)
    end
    eq(#lines, 1, "one warning for all of them")
    truthy(book:setLastInviteHost(INVITE, "Nova"))
    eq(book:forgetNamed("someone else"), nil)
    eq(book:forgetNamed("NOVA").kind, "invite", "by name, any case")
    eq(s:get("last_host"), nil)
    book:setLastHost("10.0.0.5", 25560)
    falsy(book:forgetDirect("10.0.0.5", 25561)); truthy(book:forgetDirect("10.0.0.5", 25560))
end)

test("a last host whose seen time alone changed is written at most once a minute", function()
    local files = { [PATH] = "name=Joiner\n" }
    local s, fs = settingsOn(files)
    local now = 1000
    local book = PeerBook.new(s, quietLog(), function() return now end)
    book:setLastHost("10.0.0.5", 25560)
    local writes = #fs.log
    now = 1030
    truthy(book:setLastHost("10.0.0.5", 25560))
    eq(#fs.log, writes, "not written 30 s later")
    eq(s:get("last_host"), "d1|10.0.0.5|25560|1030", "but kept in memory")
    now = 1061
    book:setLastHost("10.0.0.5", 25560)
    truthy(#fs.log > writes, "written a minute later")
    writes = #fs.log
    now = 1062
    book:setLastHost("10.0.0.6", 25560)
    truthy(#fs.log > writes, "another host is written at once")
end)

-- ---- NetLink on an older DLL ----------------------------------------------------------------------
test("every 1.2.0 binding degrades on an older DLL: a clear message, never an error", function()
    local net = NetLink.new({ SBNet_HostInfo = function() return false, 0, 0 end })
    falsy(net:hasInvites())
    local ok, err = net:configure("admission", "invite")
    eq(ok, false); eq(err, NetLink.MISSING)
    eq(net:randomHex(8), nil); eq(net:hostPoll(), nil)
    local code, token, inviteErr = net:hostInvite(false)
    eq(code, nil); eq(token, nil); eq(inviteErr, NetLink.MISSING)
    eq(select(2, net:hostAccept(REPLY)), NetLink.MISSING)
    eq(net:hostAllow("x"), false); eq(net:hostForget("all"), 0); eq(net:hostNetwork(), nil)
    eq(select(2, net:netCheck()), NetLink.MISSING)
    local state, _, checkErr = net:netCheckResult()
    eq(state, "failed"); eq(checkErr, NetLink.MISSING)
    eq(select(2, net:connectCode(INVITE)), NetLink.MISSING)
    eq(net:clientInfo(), nil); eq(select(3, net:readCode(INVITE)), NetLink.MISSING)
    eq(net:copyText("x"), false); eq(net:pasteText(), nil)
    falsy(net:hasClipboardWatch()); eq(net:clipboardWatch(true), false); eq(net:clipboardReply(), nil)
    truthy(NetLink.MISSING:find("older than the mod", 1, true))
end)

test("auto-accept's bindings: the watch is asked as a boolean, the reply code comes back bounded or nil", function()
    local asked = {}
    local api = { SBNet_ClipboardWatch = function(on) asked[#asked + 1] = on return true end,
        SBNet_ClipboardReply = function() return REPLY .. "\1" end }
    local net = NetLink.new(api)
    truthy(net:hasClipboardWatch())
    eq(net:clipboardWatch(1), true); eq(asked[1], false, "only true turns it on")
    eq(net:clipboardWatch(true), true); eq(asked[2], true)
    eq(net:clipboardReply(), REPLY .. " ", "no control characters")
    api.SBNet_ClipboardReply = function() return "" end
    eq(net:clipboardReply(), nil, "nothing copied")
    api.SBNet_ClipboardReply = function() error("raised") end
    eq(net:clipboardReply(), nil, "a binding that raises reads as nothing")
    api.SBNet_ClipboardWatch = function() return false end
    eq(net:clipboardWatch(true), false)
end)

test("NetLink catches a binding that raises and bounds what the DLL returns", function()
    local api = {
        SBNet_Configure = function() error("bad argument #1") end,
        SBNet_HostPoll = function() return "F|" .. ID1 .. "|Bob\1\n|1.2.3.4:5|" .. string.rep("x", 900) end,
        SBNet_RandomHex = function(n) return n == 8 and "0123456789ABCDEF" or "zz" end,
        SBNet_ClientInfo = function() return "dialing", 0x3525, 3, "public", REPLY, "203.0.113.20:25560" end,
        SBNet_PasteText = function() return "" end,
    }
    local net = NetLink.new(api)
    local ok, err = net:configure("stun", "x")
    eq(ok, false); truthy(err:find("bad argument", 1, true), err)
    local event = net:hostPoll()
    eq(#event, 512, "bounded"); falsy(event:find("[\1\n]"), "no control characters")
    eq(net:randomHex(8), "0123456789abcdef"); eq(net:randomHex(4), nil, "wrong length")
    local info = net:clientInfo()
    eq(info.ownFlags, 0x25); eq(info.hostFlags, 0x35, "flags = host << 8 | own"); eq(info.punches, 3); eq(info.replyCode, REPLY)
    api.SBNet_ClientInfo = function() return "stun", "37|53", nil, nil, nil, nil end
    info = net:clientInfo()
    eq(info.ownFlags, 37); eq(info.hostFlags, 53); eq(info.punches, 0); eq(info.replyCode, ""); eq(info.path, "")
    api.SBNet_ClientInfo = function() return "stun", 37 end
    eq(net:clientInfo().hostFlags, nil, "own flags only")
    eq(net:pasteText(), nil, "an empty clipboard")
end)

-- ---- Clipboard -------------------------------------------------------------------------------------
test("a code is copied only within 10 s of a command typed for it", function()
    local copies = {}
    local clip = Clipboard.new(NetLink.new({ SBNet_CopyText = function(t) copies[#copies + 1] = t return true end }))
    falsy(clip:offer("invite", "A", 0), "nothing typed")
    clip:typed("invite", 1000)
    falsy(clip:offer("reply", "B", 2000), "typed for the other code")
    truthy(clip:offer("invite", "C", 11000), "10 s after")
    falsy(clip:offer("invite", "D", 11001), "past 10 s")
    truthy(clip:copy("E"), "the typed command itself")
    eq(table.concat(copies, ","), "C,E")
end)

-- ---- NetSettings -----------------------------------------------------------------------------------
local function netSettings(values, api)
    local files = { [PATH] = "name=R\n" }
    for k, v in pairs(values or {}) do files[PATH] = files[PATH] .. k .. "=" .. v .. "\n" end
    local s = settingsOn(files)
    local configured = {}
    api = api or {}
    api.SBNet_Configure = api.SBNet_Configure or function(k, v) configured[#configured + 1] = k .. "=" .. tostring(v) return true, "" end
    api.SBNet_RandomHex = api.SBNet_RandomHex or function(n) return string.rep("ab", n) end
    for _, name in ipairs({ "SBNet_HostPoll", "SBNet_HostInvite", "SBNet_HostAccept", "SBNet_HostAllow", "SBNet_HostForget",
        "SBNet_HostNetwork", "SBNet_NetCheck", "SBNet_NetCheckResult", "SBNet_ConnectCode", "SBNet_ClientInfo",
        "SBNet_ReadCode", "SBNet_CopyText", "SBNet_PasteText" }) do api[name] = api[name] or function() end end
    local log, lines = quietLog()
    local config = { Admission = "invite", ClientPort = 25562, AutoPrintCode = true, TrustedRanges = "" }
    return NetSettings.new({ settings = s, native = NetLink.new(api), config = config, log = log }), s, configured, lines, files
end

test("the player id is made once with SBNet_RandomHex(8) and saved", function()
    local net, s, _, _, files = netSettings()
    eq(net:playerId(), "abababababababab")
    eq(net:playerId(), "abababababababab")
    truthy(files[PATH]:find("player_id=abababababababab", 1, true))
    local again, _, _, lines = netSettings({ player_id = "nothex!" })
    eq(again:playerId(), "abababababababab", "a damaged id is made again")
    eq(#lines, 1); falsy(lines[1]:find("nothex", 1, true), "not echoed")
    eq(netSettings({ player_id = "0123456789ABCDEF" }):playerId(), "0123456789abcdef", "a saved id is kept")
end)

test("apply hands every setting to the DLL; the token only for hosting; bad values are skipped", function()
    local net, _, configured, lines = netSettings({ admission = "open", trusted_ranges = "25.0.0.0/8", client_port = "40000",
        stun_servers = "stun.example.org:3478", invite_token = "1122334455667788" })
    truthy(net:apply(false))
    local text = table.concat(configured, ";")
    for _, want in ipairs({ "admission=open", "trusted=25.0.0.0/8", "client_port=40000", "stun=stun.example.org:3478",
        "player_id=abababababababab" }) do
        truthy(text:find(want, 1, true), want .. " in " .. text)
    end
    falsy(text:find("invite_token", 1, true), "not for dialing")
    falsy(text:find("stun_change", 1, true), "unset: the DLL's own list")
    truthy(net:apply(true))
    truthy(table.concat(configured, ";"):find("invite_token=1122334455667788", 1, true))
    eq(#lines, 0)
    local bad, _, badConfigured, badLines = netSettings({ admission = "everyone", trusted_ranges = "all of them",
        client_port = "80", stun_servers = "a b|c" })
    bad:apply(false)
    local badText = table.concat(badConfigured, ";")
    truthy(badText:find("admission=invite", 1, true), "a bad admission reads as invite")
    truthy(badText:find("trusted=;", 1, true) or badText:find("trusted=$"), "bad ranges: none")
    truthy(badText:find("client_port=25562", 1, true), "the default port")
    eq(#badLines, 4, "one warning per bad key")
    local old = NetSettings.new({ settings = settingsOn({}), native = NetLink.new({}), config = {}, log = quietLog() })
    eq(select(2, old:apply(true)), NetLink.MISSING)
end)

-- ---- GameConsole -----------------------------------------------------------------------------------
test("long console texts are split at spaces into lines of at most 200 characters", function()
    local text = string.rep("word ", 100)
    for _, line in ipairs(GameConsole.split(text, 200)) do truthy(#line <= 200, #line) end
    eq(#GameConsole.split("short", 200), 1)
    local hard = GameConsole.split(string.rep("x", 450), 200)
    eq(#hard, 3, "no space: cut hard")
    eq(table.concat(hard):gsub(" ", ""), string.rep("x", 450), "nothing is lost")
end)

test("lines said before the in-game console exists wait for it, at most 32, then show in order", function()
    local log, lines = quietLog()
    local shown = {}
    local consoleObject = { valid = false, IsValid = function(self) return self.valid end }
    local controller = { IsValid = function() return true end,
        Player = { IsValid = function() return true end, ViewportClient = { IsValid = function() return true end,
            ViewportConsole = consoleObject } },
        ClientMessage = function(_, text) shown[#shown + 1] = text end }
    local objects = { name = function() return "None" end }
    local console = GameConsole.new(function() return controller end, objects, log)
    for i = 1, 40 do console:say("line %d at 10.0.0.%d", i, i) end
    eq(#shown, 0, "no console yet")
    eq(#lines, 40, "the log has them at once")
    eq(console:waiting(), 32, "bounded")
    console:flush(0)
    eq(#shown, 0)
    consoleObject.valid = true
    console:flush(100)
    eq(#shown, 0, "checked every 0.5 s")
    console:flush(600)
    eq(#shown, 32)
    eq(shown[1], "[SBCoop] line 9 at 10.0.x.x", "the oldest kept first, masked")
    console:say("now")
    eq(shown[33], "[SBCoop] now")
    local nilConsole = GameConsole.new(function() return nil end, objects, log)
    nilConsole:say("before the controller")
    eq(nilConsole:waiting(), 1, "no controller yet")
end)

-- ---- HostInvites: the host events ----------------------------------------------------------------
test("host events: junk is ignored, C is logged, T is said once per IP and bounded, F needs a player id", function()
    local HostInvites = require("HostInvites")
    local events, said = {}, {}
    local api = {}
    for _, name in ipairs({ "SBNet_Configure", "SBNet_RandomHex", "SBNet_HostAccept", "SBNet_HostAllow", "SBNet_HostForget",
        "SBNet_HostNetwork", "SBNet_NetCheck", "SBNet_NetCheckResult", "SBNet_ConnectCode", "SBNet_ClientInfo",
        "SBNet_ReadCode", "SBNet_CopyText", "SBNet_PasteText" }) do api[name] = function() end end
    api.SBNet_HostPoll = function() return table.remove(events, 1) end
    api.SBNet_HostInvite = function() return INVITE, "0102030405060708", "" end
    api.SBNet_HostInfo = function() return true, 25560, 2, false end
    local log, lines = quietLog()
    local s = settingsOn({ [PATH] = "name=Host\nplayer_id=1111111111111111\n" })
    local friends = FriendBook.new(s, log, function() return 5000 end)
    local net = NetSettings.new({ settings = s, native = NetLink.new(api), config = { AutoPrintCode = true }, log = log })
    local invites = HostInvites.new({ native = NetLink.new(api), net = net, friends = friends, log = log, clock = function() return 5000 end,
        console = { say = function(_, fmt, ...) said[#said + 1] = string.format(fmt, ...) end },
        clipboard = Clipboard.new(NetLink.new(api)), codes = { set = function() return true end } })
    invites:onHostStarted(0)
    for _, e in ipairs({ "", "Z", "Mx|1", "C|3", "T|203.0.x.x", "T|203.0.x.x", "F|zz|Bob|1.2.3.4:5|", "F|1111111111111111|Me|1.2.3.4:5|",
        "F|" .. ID1 .. "|Bob|bad endpoint|", "F|" .. ID1 .. "|Bob|73.15.9.30:25562|0.0.0.0:0" }) do events[#events + 1] = e end
    for i = 1, 70 do events[#events + 1] = "T|10." .. i .. ".x.x" end
    for _ = 1, 4 do invites:tick(100, true) end
    truthy(log and table.concat(lines):find("the session close finished (3)", 1, true), table.concat(lines))
    local text = table.concat(said, "\n")
    eq(count(text, "someone at 203.0.x.x tried"), 1, "once per IP")
    eq(count(text, "tried to join without an invite code"), 64, "at most 64 addresses are said")
    eq(count(text, "remembered Bob"), 1, text)
    eq(friends:all()[1].lan, "", "0.0.0.0:0 is no LAN endpoint")
    eq(count(text, "Me and you share one player id"), 1, "our own id from another PC")
    eq(friends:count(), 1, "junk and our own id are not remembered")
    eq(invites:currentCode(), INVITE)
    invites:tick(200, false)
    eq(invites:currentCode(), nil, "hosting ended")
end)

-- ---- NetCheck --------------------------------------------------------------------------------------
test("coop_netcheck reads the result until it is done, as text or as a flags number", function()
    local said = {}
    local state, summary = "running", ""
    local api = { SBNet_NetCheck = function() return true, "" end,
        SBNet_NetCheckResult = function() return state, summary, "" end }
    for _, name in ipairs({ "SBNet_Configure", "SBNet_RandomHex", "SBNet_HostPoll", "SBNet_HostInvite", "SBNet_HostAccept",
        "SBNet_HostAllow", "SBNet_HostForget", "SBNet_HostNetwork", "SBNet_ConnectCode", "SBNet_ClientInfo",
        "SBNet_ReadCode", "SBNet_CopyText", "SBNet_PasteText" }) do api[name] = function() end end
    local check = NetCheck.new({ native = NetLink.new(api), console = { say = function(_, fmt, ...) said[#said + 1] = string.format(fmt, ...) end } })
    truthy(check:start(0):find("checking your router", 1, true))
    truthy(check:start(10):find("still running", 1, true))
    check:tick(300)
    eq(#said, 0)
    state, summary = "done", "mapping endpoint-independent, port kept, filtering address and port; public 203.0.x.x:25560"
    check:tick(600)
    eq(said[1], "network check: your router: mapping endpoint-independent, port kept, filtering address and port; public "
        .. "203.0.x.x:25560")
    check:start(1000)
    summary = "53"
    check:tick(1300)
    eq(said[2], "network check: " .. NatVerdict.router(53))
    check:start(2000)
    state = "running"
    check:tick(40000)
    truthy(said[3]:find("no result in 30 s", 1, true))
    state, summary = "failed", "no STUN server answered: codes work on your own network only"
    check:start(50000)
    check:tick(50300)
    truthy(said[4]:find("the network check failed: no STUN server answered", 1, true), said[4])
end)

-- 1.2.26 (review wf_ebd957df-5d3): a room code is the only key to a private room: UE4SS.log never gets it whole.
test("room codes are redacted in UE4SS.log, wherever a message names a room", function()
    eq(CodeText.forLog("your room: sbr-0123456789ab (copied: coop_room join sbr-0123456789ab)"),
        "your room: sbr-...-89ab (copied: coop_room join sbr-...-89ab)")
    eq(CodeText.forLog("you are in room friends_only on the hub (2 player(s) there)"),
        "you are in room ...-only on the hub (2 player(s) there)")
    eq(CodeText.forLog("you are in the public room on the hub"), "you are in the public room on the hub")
    eq(CodeText.forLog("usage: coop_room [new | join <code> | leave]"), "usage: coop_room [new | join <code> | leave]")
end)
