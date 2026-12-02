-- Pure modules: Protocol, Appearance, PoseMessage, Quat.
local Appearance = require("Appearance")
local PoseMessage = require("PoseMessage")
local Protocol = require("Protocol")
local Quat = require("Quat")

test("protocol builds client messages", function()
    eq(Protocol.hello("Eve 01"), "H|2|Eve 01")
    eq(Protocol.hello("a|b\n"), "H|2|ab")
    eq(Protocol.hello(""), "H|2|Player")
    eq(Protocol.level("F02"), "L|F02")
    eq(Protocol.keepalive(), "K")
end)

test("protocol parses relay messages", function()
    local k, f = Protocol.parse("W|7|1|hello relay")
    eq(k, "W"); eq(f.id, 7); eq(f.motd, "hello relay")
    k, f = Protocol.parse("J|3|Lily")
    eq(k, "J"); eq(f.id, 3); eq(f.name, "Lily")
    k, f = Protocol.parse("X|3")
    eq(k, "X"); eq(f.id, 3)
    k, f = Protocol.parse("V|4|E04|Lily") -- the roster (1.2.20)
    eq(k, "V"); eq(f.id, 4); eq(f.level, "E04"); eq(f.name, "Lily")
    k, f = Protocol.parse("V|4||Lily")
    eq(k, "V"); eq(f.level, "", "no level: a menu or loading")
    k, f = Protocol.parse("G|4")
    eq(k, "G"); eq(f.id, 4)
    eq(Protocol.parse("V|x|E04|Lily"), nil); eq(Protocol.parse("V|4"), nil); eq(Protocol.parse("G|"), nil)
    k, f = Protocol.parse("P|12|1;2;a|b")
    eq(k, "P"); eq(f.id, 12); eq(f.blob, "1;2;a|b")
    k, f = Protocol.parse("E|relay full")
    eq(k, "E"); eq(f.reason, "relay full")
    eq((Protocol.parse("K")), "K")
    for _, junk in ipairs({ "", "Z|1", "J|x|y", "X|", "P|abc", "W|", 5 }) do
        eq((Protocol.parse(junk)), nil, tostring(junk))
    end
end)

test("protocol parses the end of a session (Q)", function()
    local k, f = Protocol.parse("Q|host closed the session")
    eq(k, "Q"); eq(f.reason, "host closed the session")
    k, f = Protocol.parse("Q|relay shutting down")
    eq(k, "Q"); eq(f.reason, "relay shutting down")
    k, f = Protocol.parse("Q|")
    eq(k, "Q"); eq(f.reason, "", "an empty reason is still a Q")
    k, f = Protocol.parse("Q|" .. string.rep("r", 100))
    eq(f.reason, string.rep("r", 64), "cut to 64 characters")
    k, f = Protocol.parse("Q|bad\nline\1|x")
    eq(f.reason, "badlinex", "control bytes and separators never reach the player")
    eq((Protocol.parse("Q")), nil, "no reason field")
    eq((Protocol.parse("Qx")), nil)
end)

test("addresses parse with and without port", function()
    local h, p = Protocol.parseAddress("192.168.1.20", 25560)
    eq(h, "192.168.1.20"); eq(p, 25560)
    h, p = Protocol.parseAddress(" relay.example.net:30000 ", 25560)
    eq(h, "relay.example.net"); eq(p, 30000)
    h, p = Protocol.parseAddress("[::1]:25561", 25560)
    eq(h, "::1"); eq(p, 25561)
    h, p = Protocol.parseAddress("fe80::1", 25560)
    eq(h, "fe80::1"); eq(p, 25560)
    falsy(Protocol.parseAddress("", 25560))
    falsy(Protocol.parseAddress("1.2.3.4:99999", 25560))
    falsy(Protocol.parseAddress("bad host!:1", 25560))
end)

local function sampleDoc()
    local doc = Appearance.newDocument()
    doc.tracks[0] = { mesh = "/Game/A/Body.Body", bones = { "root", "pelvis", "head" } }
    doc.tracks[1] = { mesh = "/Game/A/Hair.Hair", bones = { "root", "pony" } }
    doc.components[1] = { kind = "SK", parent = -1, socket = "", mesh = "/Game/A/Body.Body", visible = true,
        location = { X = 0, Y = 0, Z = 0 }, rotation = { Pitch = 0, Yaw = 0, Roll = 0 }, scale = { X = 1, Y = 1, Z = 1 },
        follow = 0, physics = "", shadow = true, materials = {
            [0] = { path = "/Game/A/MI.MI", dynamic = true, scalars = { { name = "Gloss", value = 0.25 } },
                vectors = { { name = "Tint", R = 1, G = 0.5, B = 0, A = 1 } },
                textures = { { name = "Pattern", path = "/Game/A/T.T" } } },
        } }
    doc.components[2] = { kind = "SM", parent = 1, socket = "ear_l", mesh = "/Game/A/Ear.Ear", visible = false,
        location = { X = 1.5, Y = -2, Z = 0.125 }, rotation = { Pitch = 10, Yaw = -90, Roll = 0 }, scale = { X = 1, Y = 1, Z = 2 },
        follow = -1, physics = "", shadow = false, materials = {} }
    return doc
end

test("appearance round-trips", function()
    local text = Appearance.encode(sampleDoc())
    local doc = assert(Appearance.decode(text))
    eq(#doc.components, 2)
    eq(doc.tracks[1].bones[2], "pony")
    local ear = doc.components[2]
    eq(ear.socket, "ear_l"); eq(ear.visible, false); eq(ear.shadow, false)
    near(ear.location.X, 1.5); near(ear.rotation.Yaw, -90); near(ear.scale.Z, 2)
    local m = doc.components[1].materials[0]
    eq(m.dynamic, true); near(m.scalars[1].value, 0.25); near(m.vectors[1].G, 0.5); eq(m.textures[1].path, "/Game/A/T.T")
    eq(Appearance.encode(doc), text, "stable re-encode")
end)

test("a part's lighting channels, custom depth and stencil travel as an R record, only when not the default", function()
    local doc = sampleDoc()
    doc.components[1].render = { channels = { true, true, false }, customDepth = true, stencil = 7 }
    doc.components[2].render = { channels = { true, false, false }, customDepth = false, stencil = 0 } -- the default
    local text = Appearance.encode(doc)
    truthy(text:find("\nR;1;110;1;7", 1, true), text)
    falsy(text:find("\nR;2;", 1, true), "the default is not sent")
    local back = assert(Appearance.decode(text))
    local r = back.components[1].render
    eq(r.channels[1], true); eq(r.channels[2], true); eq(r.channels[3], false); eq(r.customDepth, true); eq(r.stencil, 7)
    eq(back.components[2].render, nil, "no record: the engine default")
    truthy(Appearance.sameRender(Appearance.renderOf(back.components[2]), Appearance.DEFAULT_RENDER))
    eq(Appearance.encode(back), text, "stable re-encode")
    truthy(Appearance.sameStructure(sampleDoc(), back), "lighting is not structure: an update, no rebuild")
    -- a malformed R record is skipped (the part keeps the default): never the sender's whole appearance
    for _, bad in ipairs({ "R;1;112;1;7", "R;1;110;1;256", "R;3;110;1;7", "R;1;1101;1;7", "R;1;110;2;7" }) do
        local skipped = assert(Appearance.decode((text:gsub("R;1;110;1;7", bad))), bad .. " drops the whole appearance")
        eq(skipped.components[1].render, nil, bad)
        eq(#skipped.components, 2, bad)
    end
end)

test("hidden material sections (H) and switched-off cloth (Q) travel only when there are some", function()
    local doc = sampleDoc()
    doc.components[1].hiddenSections = { 3, 4, 29 }
    doc.components[1].clothOff = true
    local text = Appearance.encode(doc)
    truthy(text:find("\nH;1;3,4,29", 1, true), text)
    truthy(text:find("\nQ;1;1", 1, true), text)
    falsy(text:find("\nH;2;", 1, true), "no record when nothing is hidden")
    falsy(text:find("\nQ;2;", 1, true))
    local back = assert(Appearance.decode(text))
    eq(table.concat(back.components[1].hiddenSections, ","), "3,4,29")
    eq(back.components[1].clothOff, true)
    eq(back.components[2].hiddenSections, nil)
    eq(back.components[2].clothOff, nil)
    eq(Appearance.encode(back), text, "stable re-encode")
    truthy(Appearance.sameStructure(sampleDoc(), back), "an update, no rebuild")
    eq(table.concat(assert(Appearance.decode((text:gsub("H;1;3,4,29", "H;1;39,63")))).components[1].hiddenSections, ","),
        "39,63", "the Floria dress hides slot 39")
    for _, bad in ipairs({ "H;1;3,64", "H;1;", "H;1;x", "H;9;3" }) do
        local skipped = assert(Appearance.decode((text:gsub("H;1;3,4,29", bad))), bad .. " drops the whole appearance")
        eq(skipped.components[1].hiddenSections, nil, bad .. " is skipped")
    end
    eq(assert(Appearance.decode((text:gsub("Q;1;1", "Q;1;2")))).components[1].clothOff, nil, "Q other than 1 is skipped")
    eq(table.concat(assert(Appearance.decode(text:gsub("H;1;3,4,29", "H;1;3,3,4"))).components[1].hiddenSections, ","), "3,4",
        "a repeated slot counts once")
end)

test("material slots up to 63 travel, and a blob that would pass the relays' limit drops parameters, not parts", function()
    local doc = sampleDoc()
    local body = doc.components[1]
    for slot = 1, 63 do
        local m = { path = "/Game/A/MI.MI", dynamic = true, scalars = {}, vectors = {}, textures = {} }
        for p = 1, 90 do m.scalars[p] = { name = "Param" .. p, value = p / 7 } end
        body.materials[slot] = m
    end
    local text = Appearance.encode(doc)
    truthy(#text <= Appearance.MAX_BYTES, "under the limit: " .. #text)
    local back = assert(Appearance.decode(text))
    truthy(back.components[1].materials[63], "slot 63 arrives")
    eq(#back.components, 2, "every part arrives")
    eq(back.components[2].visible, false)
    local params = 0
    for _ in text:gmatch("\nS;") do params = params + 1 end
    truthy(params > 1000 and params < 64 * 90, "as many parameters as fit: " .. params)
end)

test("appearance rejects malformed documents", function()
    local good = Appearance.encode(sampleDoc())
    falsy(Appearance.decode("v2\n"))
    falsy(Appearance.decode(good:gsub("C;2;SM;1", "C;2;SM;2")), "parent after itself")
    falsy(Appearance.decode(good:gsub("B;1;/Game/A/Hair.Hair;2", "B;1;/Game/A/Hair.Hair;3")), "bone count")
    falsy(Appearance.decode(good:gsub("C;1;SK", "C;1;XX")), "kind")
    falsy(Appearance.decode(good:gsub("S;1;0;Gloss;0.25", "S;9;0;Gloss;0.25")), "material on missing component")
    falsy(Appearance.decode(good:gsub("B;0;[^\n]*\n", "")), "follows a missing track")
    truthy(Appearance.decode(good .. "\nZ;future;record"), "unknown records are skipped")
end)

test("appearance sanitizes separators in names", function()
    local doc = sampleDoc()
    doc.components[2].socket = "bad;socket\nname|x"
    local back = assert(Appearance.decode(Appearance.encode(doc)))
    eq(back.components[2].socket, "bad_socket_name_x")
end)

test("sameStructure tells rebuilds from updates", function()
    local a = sampleDoc()
    local b = assert(Appearance.decode(Appearance.encode(a)))
    b.components[2].visible = true
    b.components[1].materials[0].scalars[1].value = 0.9
    truthy(Appearance.sameStructure(a, b), "visibility/material only")
    b.components[1].mesh = "/Game/A/Other.Other"
    falsy(Appearance.sameStructure(a, b), "mesh changed")
end)

test("pose message round-trips", function()
    local msg = { seq = 42, location = { X = 1234.567, Y = -5, Z = 0.001 }, rotation = { X = 0, Y = 0, Z = 0.7071, W = 0.7071 },
        scale = { X = 1, Y = 1, Z = 1 }, tracks = { [0] = "K6:BAAAAA", [1] = "D4:" } }
    local back = assert(PoseMessage.decode(PoseMessage.encode(msg)))
    eq(back.seq, 42); near(back.location.X, 1234.57, 0.001); near(back.rotation.W, 0.7071, 1e-5)
    eq(back.tracks[0], "K6:BAAAAA"); eq(back.tracks[1], "D4:")
    falsy(PoseMessage.decode("2;1;0,0,0;0,0,0,1;1,1,1"))
    falsy(PoseMessage.decode("1;x;0,0,0;0,0,0,1;1,1,1"))
    eq(next(assert(PoseMessage.decode("1;1;0,0,0;0,0,0,1;1,1,1;0=bad text!")).tracks), nil, "bad track text dropped")
end)

test("quat to rotator matches Unreal for basic turns", function()
    local function axis(x, y, z, deg)
        local h = math.rad(deg) / 2
        return { X = x * math.sin(h), Y = y * math.sin(h), Z = z * math.sin(h), W = math.cos(h) }
    end
    near(Quat.toRotator(axis(0, 0, 1, 90)).Yaw, 90, 1e-4)
    -- Unreal is left-handed: a right-handed +30 deg turn about Y is pitch -30, about X roll -45.
    near(Quat.toRotator(axis(0, 1, 0, 30)).Pitch, -30, 1e-4)
    near(Quat.toRotator(axis(1, 0, 0, 45)).Roll, -45, 1e-4)
    near(Quat.toRotator({ X = 0, Y = 0, Z = 0, W = 1 }).Yaw, 0)
end)

-- FRotator::Quaternion() from UE4 (UnrealMath.cpp), to check that our rotators reproduce the quat.
local function ueQuat(r)
    local d = math.pi / 360
    local sp, cp = math.sin(r.Pitch * d), math.cos(r.Pitch * d)
    local sy, cy = math.sin(r.Yaw * d), math.cos(r.Yaw * d)
    local sr, cr = math.sin(r.Roll * d), math.cos(r.Roll * d)
    return { X = cr * sp * sy - sr * cp * cy, Y = -cr * sp * cy - sr * cp * sy,
        Z = cr * cp * sy - sr * sp * cy, W = cr * cp * cy + sr * sp * sy }
end

test("rotators round-trip through Unreal's own FRotator to FQuat", function()
    math.randomseed(7)
    for i = 1, 500 do
        local q = Quat.normalize({ X = math.random() * 2 - 1, Y = math.random() * 2 - 1, Z = math.random() * 2 - 1,
            W = math.random() * 2 - 1 })
        local back = ueQuat(Quat.toRotator(q))
        local dot = math.abs(q.X * back.X + q.Y * back.Y + q.Z * back.Z + q.W * back.W)
        near(dot, 1, 1e-6, "sample " .. i)
    end
end)

test("relative transform inverts the frame", function()
    local h = math.rad(90) / 2
    local frame = { Translation = { X = 100, Y = 0, Z = 0 }, Rotation = { X = 0, Y = 0, Z = math.sin(h), W = math.cos(h) },
        Scale3D = { X = 1, Y = 1, Z = 1 } }
    local world = { Translation = { X = 100, Y = 10, Z = 5 }, Rotation = frame.Rotation, Scale3D = { X = 2, Y = 2, Z = 2 } }
    local rel = Quat.relativeTransform(frame, world)
    near(rel.location.X, 10, 1e-6); near(rel.location.Y, 0, 1e-6); near(rel.location.Z, 5, 1e-6)
    near(rel.rotation.W, 1, 1e-6); near(rel.scale.X, 2)
end)

-- ---- Json (1.2.13: the CustomNanosuitSystem catalog of stock meshes) --------------------------------
local Json = require("Json")

test("json decodes objects, arrays, strings with escapes, numbers and literals", function()
    -- a UTF-8 byte order mark first, as some editors save the catalog files
    local text = "\239\187\191" .. [[ {"a": [1, -2.5, 3e2, true, false, null], "s": "q\"\\\/\n\u00e9\ud83d\ude00",
        "o": {"k": {}}, "e": []} ]]
    local v = assert(Json.decode(text))
    eq(v.a[1], 1)
    eq(v.a[2], -2.5)
    eq(v.a[3], 300)
    eq(v.a[4], true)
    eq(v.a[5], false)
    eq(v.a[6], Json.null)
    eq(v.s, "q\"\\/\n\195\169\240\159\152\128", "escapes, a \\u letter and a surrogate pair")
    eq(next(v.o.k), nil)
    eq(#v.e, 0)
end)

test("json refuses what is not json, with the place", function()
    for _, bad in ipairs({ '{"a": 1,}', '{"a" 1}', '[1 2]', '"open', [[{"a": "\x"}]], '[1] 2', "", "nul", '{"a":"\1"}' }) do
        local v, why = Json.decode(bad)
        eq(v, nil, bad)
        truthy(type(why) == "string" and why ~= "", bad)
    end
    local deep = string.rep("[", 70) .. string.rep("]", 70)
    eq(Json.decode(deep), nil, "nested too deep")
    eq(select(2, Json.decode(nil)), "not text")
end)
