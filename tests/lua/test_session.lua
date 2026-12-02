-- End to end through the real SBCoop classes: two fake game clients on one fake relay.
local Appearance = require("Appearance")
local Builder = require("client_builder")
local Fake = require("fake_ue")
local FakeNet = require("fake_net")

local function setup(mapA, mapB)
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local a = Builder.client("A", relays, mapA or "F02")
    local b = Builder.client("B", relays, mapB or "F02")
    return a, b, relays
end

local function connectBoth(a, b)
    truthy(a:command("connect 10.0.0.5"):find("connecting", 1, true), "connect reply")
    b:command("connect 10.0.0.5:25560")
    Builder.step({ a, b }, 20)
end

local function puppetActor(client, id)
    local puppet = Builder.puppetOf(client, id)
    return puppet and puppet._actor, puppet
end

local function partsByMesh(actor)
    local out = {}
    for _, c in ipairs(actor.components) do
        local mesh = c.SkeletalMesh or c.StaticMesh
        local key = mesh and mesh._path or "?"
        local cls = c._class.short
        out[key .. "@" .. cls] = c
    end
    return out
end

test("two players on one level see each other with every part", function()
    local a, b = setup()
    connectBoth(a, b)
    local actor, puppet = puppetActor(b, 1)
    truthy(actor, "B shows a puppet of A")
    truthy(actor:IsValid())
    eq(actor.collision, false, "puppet collision off")
    local parts = partsByMesh(actor)

    local driver0 = parts[Builder.BODY .. "@PoseableMeshComponent"]
    local driver1 = parts[Builder.HAIR .. "@PoseableMeshComponent"]
    truthy(driver0, "body driver"); truthy(driver1, "hair driver (own animation -> own track)")
    eq(actor.root, driver0, "body driver is the root")
    eq(driver0.mainPass, false, "driver is not drawn")

    local body = parts[Builder.BODY .. "@SkeletalMeshComponent"]
    local hair = parts[Builder.HAIR .. "@SkeletalMeshComponent"]
    local eyes = parts[Builder.EYES .. "@SkeletalMeshComponent"]
    local earring = parts[Builder.EARRING .. "@StaticMeshComponent"]
    local sword = parts[Builder.SWORD .. "@SkeletalMeshComponent"]
    truthy(body and hair and eyes and earring and sword, "all five visible parts exist")
    eq(body.MasterPoseComponent, driver0, "body follows the body skeleton (cloth runs locally)")
    eq(eyes.MasterPoseComponent, driver0, "eyes follow the body like on the sender")
    eq(hair.MasterPoseComponent, driver1, "hair follows its own streamed skeleton")
    eq(hair.physics._path, Builder.PONY_PA, "ponytail cloth physics asset copied")
    eq(sword.MasterPoseComponent, nil, "the sword is rigid, not posed by the body")
    eq(earring.attachParent, body, "earring hangs from the body"); eq(earring.socket, "ear_l")
    near(earring.relLocation.Z, -5, 1e-6, "earring offset below the socket")
    eq(sword.socket, "weapon_r"); eq(sword.visible, false, "sheathed sword hidden")
    for _, c in ipairs(actor.components) do eq(c.collisionEnabled, 0, "no collision on " .. c._class.short) end

    local mid = body.materials[1]
    eq(mid._class.short, "MaterialInstanceDynamic", "dynamic dress material recreated")
    near(mid._scalars.Gloss, 0.5); near(mid._vectors.Tint.G, 0.2); eq(mid._textures.Pattern._path, Builder.PATTERN)

    near(actor.location.X, 100, 1e-6, "puppet stands where A stands")
    eq(Fake.pose[driver0._address].live[2].tag, "idle", "A's body pose reached B's driver")
    eq(Fake.pose[driver1._address].live[3].tag, "sway", "A's hair pose reached B's hair driver")
    truthy((driver0.dirty or 0) > 0, "pose writes mark the driver dirty")

    falsy(Builder.puppetOf(a, 1), "A does not see itself")
    truthy(Builder.puppetOf(a, 2), "and A sees B")
end)

test("a part with its own animation on a socket hangs its skeleton from the same socket, at the same offset", function()
    -- Hair that sits on the head: its streamed bones are relative to its own component, so a skeleton left at the
    -- body's root shows the hair at her feet.
    local a, b = setup()
    local function at(x, y, z)
        return { Translation = { X = x, Y = y, Z = z }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
    end
    a.parts.body.sockets.head = at(100, 200, 200)
    a.parts.hair.socket = "head"
    a.parts.hair.world = at(100, 200, 212)
    connectBoth(a, b)
    local actor = puppetActor(b, 1)
    truthy(actor, "B shows a puppet of A")
    local parts = partsByMesh(actor)
    local driver0 = parts[Builder.BODY .. "@PoseableMeshComponent"]
    local driver1 = parts[Builder.HAIR .. "@PoseableMeshComponent"]
    truthy(driver0 and driver1, "both skeletons")
    eq(driver1.attachParent, driver0, "the hair's skeleton hangs from the body's")
    eq(driver1.socket, "head", "from the head socket, as on A")
    near(driver1.relLocation.Z, 12, 1e-6, "12 cm above it, as on A")
    local hair = parts[Builder.HAIR .. "@SkeletalMeshComponent"]
    eq(hair.MasterPoseComponent, driver1, "the hair still follows its streamed skeleton")
    eq(hair.attachParent, driver1, "and sits where it is")

    -- a hair on a socket of a rigid part cannot follow it: its skeleton stays on the body's root as before
    local c, d = setup()
    c.parts.hair.attachParent = c.parts.earring
    connectBoth(c, d)
    local rigid = partsByMesh(puppetActor(d, 1))
    eq(rigid[Builder.HAIR .. "@PoseableMeshComponent"].attachParent, rigid[Builder.BODY .. "@PoseableMeshComponent"])
    eq(rigid[Builder.HAIR .. "@PoseableMeshComponent"].socket, "None")
end)

test("each build logs what was made once: parts shown, skeletons, and the parts hidden or missing", function()
    local a, b = setup()
    Fake.remove(Builder.EYES) -- B's install lacks A's eye mesh
    connectBoth(a, b)
    truthy(puppetActor(b, 1), "B shows a puppet of A")
    local text = b:logText()
    local line = ": puppet built: 3 parts shown, 2 skeletons; hidden as on their side: SK_BloodEdge; not built: SK_Eyes"
    truthy(text:find(line, 1, true), text)
    Builder.step({ a, b }, 40)
    local _, count = b:logText():gsub("puppet built:", "")
    eq(count, 1, "said once while nothing changes")
end)

test("each part of a puppet is lit like the sender's: lighting channels, custom depth and stencil", function()
    -- A game can light its heroine with a lighting channel of her own: parts left on channel 0 alone look darker.
    local a, b = setup()
    a.parts.body.LightingChannels = { bChannel0 = true, bChannel1 = true, bChannel2 = false }
    a.parts.body.bRenderCustomDepth = true
    a.parts.body.CustomDepthStencilValue = 7
    connectBoth(a, b)
    local parts = partsByMesh(puppetActor(b, 1))
    local body = parts[Builder.BODY .. "@SkeletalMeshComponent"]
    local hair = parts[Builder.HAIR .. "@SkeletalMeshComponent"]
    eq(body.LightingChannels.bChannel1, true, "channel 1 as on A")
    eq(body.LightingChannels.bChannel0, true)
    eq(body.bRenderCustomDepth, true)
    eq(body.CustomDepthStencilValue, 7)
    eq(#Fake.callsOf(hair, "SetLightingChannels"), 0, "a part with the default is left as made")
    -- back to the default on A: an update, no rebuild
    local actor = puppetActor(b, 1)
    a.parts.body.LightingChannels = { bChannel0 = true, bChannel1 = false, bChannel2 = false }
    a.parts.body.bRenderCustomDepth = false
    a.parts.body.CustomDepthStencilValue = 0
    Builder.step({ a, b }, 1000) -- the full appearance read comes every 15 s (1.2.26; was 5 s)
    eq(puppetActor(b, 1), actor, "the same puppet")
    eq(body.LightingChannels.bChannel1, false, "channel 1 gone again")
    eq(body.bRenderCustomDepth, false)
end)

test("material sections the sender hides are hidden on the puppet too, and shown again when they come back", function()
    -- The Floria dress shows one panel variant by hiding the others' sections (ShowMaterialSection at LOD 0).
    local a, b = setup()
    a.parts.body.hiddenSlots[0] = true
    connectBoth(a, b)
    local actor = puppetActor(b, 1)
    local body = partsByMesh(actor)[Builder.BODY .. "@SkeletalMeshComponent"]
    eq(body.hiddenSlots[0], true, "slot 0 hidden as on A")
    local hair = partsByMesh(actor)[Builder.HAIR .. "@SkeletalMeshComponent"]
    eq(#Fake.callsOf(hair, "ShowMaterialSection"), 0, "nothing hidden on a part with no hidden section")
    a.parts.body.hiddenSlots[0] = nil
    Builder.step({ a, b }, 1000) -- the full appearance read comes every 15 s (1.2.26; was 5 s)
    eq(puppetActor(b, 1), actor, "an update, not a rebuild")
    eq(body.hiddenSlots[0], nil, "shown again")
end)

test("a part whose cloth simulation is off on the sender has it off on the puppet", function()
    local a, b = setup()
    a.parts.hair.bDisableClothSimulation = true
    connectBoth(a, b)
    local parts = partsByMesh(puppetActor(b, 1))
    eq(parts[Builder.HAIR .. "@SkeletalMeshComponent"].bDisableClothSimulation, true)
    eq(parts[Builder.BODY .. "@SkeletalMeshComponent"].bDisableClothSimulation, false, "the body keeps its cloth")
end)

test("a material instance an outfit mod made at runtime arrives as its asset parent with every parameter", function()
    -- /Engine/Transient.X exists only in the game that made it: the friend's game recreates it from the asset parent.
    local a, b = setup()
    local middle = Fake.runtimeInstance(Fake.assets[Builder.DRESS_MAT], { Gloss = 0.3, Rough = 0.5 })
    a.parts.body.materials[2] = Fake.runtimeInstance(middle, { Gloss = 0.8 }, { Tint = { R = 0, G = 0, B = 0, A = 1 } })
    connectBoth(a, b)
    local body = partsByMesh(puppetActor(b, 1))[Builder.BODY .. "@SkeletalMeshComponent"]
    local m = body.materials[2]
    eq(m and m._class.short, "MaterialInstanceDynamic", "recreated as a dynamic instance")
    eq(m.Parent, Fake.assets[Builder.DRESS_MAT], "of the asset parent")
    near(m._scalars.Gloss, 0.8, 1e-6, "the nearest instance's value wins")
    near(m._scalars.Rough, 0.5, 1e-6, "a parameter set on the runtime parent comes too")
    near(m._vectors.Tint.R, 0, 1e-6)
end)

test("a hidden part that animates on its own does not take the last pose track from a visible one", function()
    -- An earring the game hides must not keep a drawn sword from animating.
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local a = Builder.client("A", relays, "F02", { config = { MaxTracks = 2 } })
    local b = Builder.client("B", relays, "F02")
    local hidden = Fake.component("SkeletalMeshComponent", a.character, { anim = a.parts.hair.anim,
        world = a.parts.body.world, attachParent = a.parts.body, visible = false })
    hidden:SetSkeletalMesh(Fake.assets[Builder.SWORD], true)
    table.insert(a.character.components, 2, hidden) -- read before the hair
    connectBoth(a, b)
    local parts = partsByMesh(puppetActor(b, 1))
    truthy(parts[Builder.HAIR .. "@PoseableMeshComponent"], "the visible hair keeps its own skeleton")
    eq(parts[Builder.SWORD .. "@PoseableMeshComponent"], nil, "the hidden part gets none")
end)

test("hair with its own animation blueprint runs it on the puppet: its physics follows the puppet's movement", function()
    -- The operator wants the copy's hair to move on its own from the copy's movement, with the same physics.
    local a, b = setup()
    a.parts.hair.AnimClass = Fake.assets[Builder.HAIR_ANIM]
    a.parts.hair.socket = "head"
    a.parts.body.sockets.head = a.parts.body.world
    connectBoth(a, b)
    local parts = partsByMesh(puppetActor(b, 1))
    local driver0 = parts[Builder.BODY .. "@PoseableMeshComponent"]
    local hair = parts[Builder.HAIR .. "@SkeletalMeshComponent"]
    eq(hair.AnimClass, Fake.assets[Builder.HAIR_ANIM], "the same animation blueprint as on A")
    eq(hair.MasterPoseComponent, nil, "not a replay of A's hair")
    eq(hair.attachParent, driver0, "on the body's skeleton")
    eq(hair.socket, "head", "at the same socket as on A")
    -- the sword keeps replaying A's motion (Config.ReplayedParts: /Weapon/)
    a.parts.sword.anim = a.parts.hair.anim
end)

test("a part whose blueprint will not load here, or that is listed in ReplayedParts, replays the sender's skeleton", function()
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local a = Builder.client("A", relays, "F02")
    local b = Builder.client("B", relays, "F02", { config = { ReplayedParts = { "/Hair/" } } })
    a.parts.hair.AnimClass = Fake.assets[Builder.HAIR_ANIM]
    connectBoth(a, b)
    local parts = partsByMesh(puppetActor(b, 1))
    eq(parts[Builder.HAIR .. "@SkeletalMeshComponent"].MasterPoseComponent, parts[Builder.HAIR .. "@PoseableMeshComponent"],
        "listed: it follows A's streamed hair skeleton")
    -- a class B's install does not have
    local c, d = setup()
    c.parts.hair.AnimClass = Fake.assets[Builder.HAIR_ANIM]
    Fake.remove(Builder.HAIR_ANIM)
    connectBoth(c, d)
    local back = partsByMesh(puppetActor(d, 1))
    eq(back[Builder.HAIR .. "@SkeletalMeshComponent"].MasterPoseComponent, back[Builder.HAIR .. "@PoseableMeshComponent"],
        "missing here: it replays A's hair")
end)

test("animation changes stream live", function()
    local a, b = setup()
    connectBoth(a, b)
    a.parts.body.animPose[4] = { X = 0, Y = 0, Z = 31, tag = "ladder_climb" }
    Builder.step({ a, b }, 6)
    local actor = puppetActor(b, 1)
    local driver0 = partsByMesh(actor)[Builder.BODY .. "@PoseableMeshComponent"]
    eq(Fake.pose[driver0._address].live[4].tag, "ladder_climb")
end)

test("movement glides the puppet and cloth is not teleported", function()
    local a, b = setup()
    connectBoth(a, b)
    a.parts.body.world.Translation = { X = 160, Y = 200, Z = 50 }
    Builder.step({ a, b }, 12)
    local actor = puppetActor(b, 1)
    near(actor.location.X, 160, 0.01)
end)

test("drawing the weapon shows it without a rebuild", function()
    local a, b = setup()
    connectBoth(a, b)
    local before = puppetActor(b, 1)
    a.parts.sword.visible = true
    Builder.step({ a, b }, 40)
    local after = puppetActor(b, 1)
    eq(after, before, "same puppet actor")
    eq(partsByMesh(after)[Builder.SWORD .. "@SkeletalMeshComponent"].visible, true)
end)

test("changing outfit rebuilds the puppet with the new mesh", function()
    local a, b = setup()
    connectBoth(a, b)
    local before = puppetActor(b, 1)
    local puppet = Builder.puppetOf(b, 1)
    a.parts.body:SetSkeletalMesh(Fake.assets[Builder.BODY2], true)
    Builder.step({ a, b }, 200) -- 1.2.23: a new shape is built once it held 1 s, 3 s after the last build
    local after = puppetActor(b, 1)
    truthy(after ~= before and after:IsValid(), "rebuilt")
    falsy(before:IsValid(), "old puppet destroyed")
    truthy(partsByMesh(after)[Builder.BODY2 .. "@SkeletalMeshComponent"], "wears the new outfit")
    -- 1.2.16: the same puppet object, rebuilt: its new parts' cloth starts over too once their first pose is on
    eq(Builder.puppetOf(b, 1), puppet, "the same Puppet object is rebuilt")
    local resets = 0
    for _, c in ipairs(after.components) do resets = resets + #Fake.callsOf(c, "ForceClothNextUpdateTeleportAndReset") end
    truthy(resets >= 1, "the rebuilt parts' cloth starts over")
end)

test("a missing outfit mod falls back to the local body, remapped by bone name", function()
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local a = Builder.client("A", relays, "F02")
    a.parts.body:SetSkeletalMesh(Fake.assets[Builder.MODBODY], true)
    local b = Builder.client("B", relays, "F02")
    Fake.remove(Builder.MODBODY) -- B's install does not have the mod (A's mesh is already loaded)
    a:command("connect 10.0.0.5")
    b:command("connect 10.0.0.5")
    Builder.step({ a, b }, 30)
    local actor = puppetActor(b, 1)
    truthy(actor, "still shown")
    truthy(partsByMesh(actor)[Builder.BODY .. "@PoseableMeshComponent"], "driver uses B's own body")
    eq(b.api.remaps["1:0"], "0,1,2,3,4,5,-1", "bones matched by name; the missing skirt bone is skipped")
    truthy(b:logText():find("does not have", 1, true), "B is told which mesh is missing")
    Fake.skeletalMesh(Builder.MODBODY, { "root", "pelvis", "spine", "head", "hand_r", "pony_root", "skirt_1" }, {})
end)

test("players on different levels never appear", function()
    local a, b = setup("F02", "Xion")
    connectBoth(a, b)
    falsy(Builder.puppetOf(b, 1)); falsy(Builder.puppetOf(a, 2))
    local poses = 0
    for _, text in ipairs(a.api.sent) do if text:sub(1, 2) == "P|" then poses = poses + 1 end end
    eq(poses, 0, "no pose is sent while nobody shares the level")
end)

test("a level change despawns, and meeting again respawns", function()
    local a, b = setup()
    connectBoth(a, b)
    local actor = puppetActor(b, 1)
    a:moveTo("Xion")
    Builder.step({ a, b }, 20)
    falsy(actor:IsValid(), "B no longer shows A")
    falsy(Builder.puppetOf(b, 1))
    b:moveTo("Xion")
    Builder.step({ a, b }, 30)
    truthy(Builder.puppetOf(b, 1), "B sees A again on Xion")
    truthy(Builder.puppetOf(a, 2), "and A sees B")
end)

test("the menu level hides you", function()
    local a, b = setup()
    connectBoth(a, b)
    a:moveTo("Lobby")
    Builder.step({ a, b }, 20)
    falsy(Builder.puppetOf(b, 1))
end)

-- 1.2.9 crashed going back to the main menu with the mirror on: the map load freed the old world, and the
-- next tick asked the freed mirror puppet (and capture skeleton) IsValid. The runner fails a test that
-- touches anything freed (fake_ue TEST_AFTER_EACH).
test("back to the menu with the mirror on, nothing the level change freed is touched", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    solo:command("coop_mirror")
    Builder.step({ solo }, 20)
    truthy(puppetActor(solo, 0), "the mirror is shown on F02")
    solo:moveTo("Lobby")
    Builder.step({ solo }, 30)
    eq(#Fake.freedTouches, 0, "freed objects touched: " .. table.concat(Fake.freedTouches, ", "))
    falsy(solo:logText():find("tick failed", 1, true), solo:logText())
    solo:moveTo("F02")
    Builder.step({ solo }, 30)
    local actor = puppetActor(solo, 0)
    truthy(actor and actor.world == solo.world and actor:IsValid(), "the mirror is back, in the new F02")
end)

test("the menu hides the mirror too", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    solo:command("coop_mirror")
    Builder.step({ solo }, 20)
    local spawnedBefore = #Fake.spawned
    solo:moveTo("Lobby")
    Builder.step({ solo }, 30)
    eq(#Fake.spawned, spawnedBefore, "no mirror puppet or capture skeleton is made on the menu level")
    local puppet = Builder.puppetOf(solo, 0)
    falsy(puppet and puppet:alive(), "no mirror on the menu")
end)

test("a part the outfit drops and the engine frees is never touched again", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    solo:command("coop_mirror")
    Builder.step({ solo }, 20)
    local before = solo.app.capture._layout
    truthy(before:find(Builder.HAIR, 1, true), "the hair has its own capture track: " .. before)
    -- an outfit mod takes the hair off (its component is destroyed), and a garbage collection frees it
    local hair = solo.parts.hair
    local kept = {}
    for _, c in ipairs(solo.character.components) do if c ~= hair then kept[#kept + 1] = c end end
    solo.character.components = kept
    Fake.free(hair)
    Builder.step({ solo }, 30)
    eq(#Fake.freedTouches, 0, "freed objects touched: " .. table.concat(Fake.freedTouches, ", "))
    falsy(solo.app.capture._layout:find(Builder.HAIR, 1, true), "the rig was rebuilt without the hair")
    truthy(puppetActor(solo, 0), "the mirror still shows")
end)

-- 1.2.9 crashed loading a new level: UE4SS's UEHelpers kept the player controller and the tick asked it IsValid()
-- after the level load freed it. The mod finds the player itself now (PlayerLookup).
local function levelLoadWithMirror(options)
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02", options)
    solo:command("coop_mirror")
    Builder.step({ solo }, 20)
    truthy(puppetActor(solo, 0), "the mirror is shown on F02")
    solo:moveTo("Xion") -- a level load between two game levels: the old controller goes with its world
    Builder.step({ solo }, 40)
    return solo
end

test("a level load frees the old player controller, and the mod finds the new one without touching it", function()
    local solo = levelLoadWithMirror()
    eq(#Fake.freedTouches, 0, "freed objects touched: " .. table.concat(Fake.freedTouches, ", "))
    eq(solo.app.players:controller(), solo.controller, "the new level's controller")
    eq(solo.app.avatar:character(), solo.character, "and its pawn")
    local actor = puppetActor(solo, 0)
    truthy(actor and actor.world == solo.world, "the mirror is back, in Xion")
    solo.app.console:say("still talking")
    truthy(solo.consoleLines[#solo.consoleLines]:find("still talking", 1, true), "the in-game console goes to the new controller")
end)

-- 1.2.11 in game: StaticFindObject cannot find a spawned actor or the controller by its path there, so the
-- player was never kept and every object was scanned four times a second ("something is killing my framerate").
test("the player is found with one scan per level, though nothing can be found by path, and the mirror shows", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    solo:command("coop_mirror")
    Builder.step({ solo }, 100) -- 1.6 s on one level
    eq(solo.findAllOf.PlayerController or 0, 1, "one FindAllOf for the whole level")
    eq(solo.findAllOf.Controller or 0, 0, "and no fallback scan")
    truthy(puppetActor(solo, 0), "the player was found and kept: the mirror shows")
    falsy(solo:logText():find("cannot keep track", 1, true), solo:logText())
    solo:moveTo("Xion")
    Builder.step({ solo }, 100)
    eq(solo.findAllOf.PlayerController, 2, "one more after the level load")
    truthy(puppetActor(solo, 0), "the mirror shows on the new level")
end)

test("even with UE4SS's UEHelpers in the environment (as up to 1.2.10), a level load touches nothing freed", function()
    local solo = levelLoadWithMirror({ ueHelpers = true })
    eq(#Fake.freedTouches, 0, "freed objects touched: " .. table.concat(Fake.freedTouches, ", "))
    truthy(puppetActor(solo, 0), "the mirror is back")
end)

test("a level change with someone there frees both worlds' copies untouched", function()
    local a, b = setup()
    connectBoth(a, b)
    truthy(puppetActor(a, 2) and puppetActor(b, 1), "both see each other")
    a:moveTo("Xion")
    b:moveTo("Xion")
    Builder.step({ a, b }, 40)
    eq(#Fake.freedTouches, 0, "freed objects touched: " .. table.concat(Fake.freedTouches, ", "))
    local seen = puppetActor(b, 1)
    truthy(seen and seen.world == b.world, "B sees A again, in B's new world")
end)

test("disconnect removes everyone; the relay drop reconnects", function()
    local a, b = setup()
    connectBoth(a, b)
    local actor = puppetActor(b, 1)
    truthy(a:command("coop_disconnect"):find("^disconnected"), "A leaves")
    Builder.step({ a, b }, 5)
    falsy(actor:IsValid(), "B's puppet of A is gone")
    falsy(Builder.puppetOf(a, 2), "A cleared its puppets")

    b.api.kick()
    Builder.step({ b }, 3)
    truthy(b:consoleText():find("lost the connection", 1, true), "B reports the drop")
    FakeNet.clock = FakeNet.clock + 6000
    Builder.step({ b }, 3)
    eq(b.api.SBNet_State(), 2, "B reconnected on its own")
end)

test("host starts the in-game relay and joins it", function()
    Builder.defineAssets()
    local relays = {}
    local host = Builder.client("Host", relays, "F02")
    local reply = host:command("host")
    truthy(reply:find("hosting on port 25560", 1, true), reply)
    eq(host.api.connectedTo.host, "127.0.0.1"); eq(host.api.connectedTo.port, 25560)
    -- 1.2.0: a friend on the host's LAN is trusted; 127.0.0.1 is not trusted by address
    local friend = Builder.client("Friend", { ["10.0.0.7"] = relays["127.0.0.1"] }, "F02")
    friend:command("connect 10.0.0.7")
    Builder.step({ host, friend }, 25)
    truthy(Builder.puppetOf(friend, 1), "friend sees the host")
    truthy(host:command("coop_status"):find("hosting on port 25560, 2 client", 1, true))
    truthy(host:command("host 70000"):find("usage", 1, true))
    falsy(host:settingsText():find("last_host", 1, true), "your own loopback session is not a last host")
    eq(host:command("coop_stophost"), "closing your session: telling 1 player(s) to leave...")
    eq(host.api.SBNet_State(), 0, "the host's own loopback connection is closed, not retried")
    Builder.step({ host, friend }, 3)
    eq(friend:said("10.0.x.x:25560 closed the session."), 1, friend:consoleText())
    eq(host:said("session closed; you are offline."), 1, host:consoleText())
    truthy(host:command("coop_status"):find("offline", 1, true))
    eq(host:command("coop_stophost"), "not hosting")
end)

-- ---- 1.2.0: the host ends the session; auto-connect at launch ---------------------------------
-- -> host, friend, and the relays the host can reach (add one to give it another host to join)
local function hostWithFriend()
    Builder.defineAssets()
    local relays = {}
    local host = Builder.client("Host", relays, "F02")
    host:command("host")
    -- the friend reaches the host's relay at the host's public address
    local friend = Builder.client("Friend", { ["10.0.0.7"] = relays["127.0.0.1"] }, "F02")
    friend:command("connect 10.0.0.7")
    Builder.step({ host, friend }, 25)
    return host, friend, relays
end

test("the host's coop_disconnect ends the session for everyone and nobody retries", function()
    local host, friend = hostWithFriend()
    truthy(Builder.puppetOf(friend, 1), "friend sees the host")
    eq(host:command("coop_disconnect"), "closing your session: telling 1 player(s) to leave...")
    eq(host.api.closeReasons[1], "host closed the session")
    eq(host.api.SBNet_State(), 0, "the host's own connection is closed first, not retried")
    eq(host:command("host"), "the last session is still closing (up to 3 s); try again")
    eq(host:command("coop_disconnect"), "your session is already closing")
    eq(host:command("coop_stophost"), "your session is already closing")
    truthy(host:command("coop_status"):find("  closing your session", 1, true), "status shows the close")
    eq(#host.api.closeReasons, 1, "one close")
    -- the host ticks first: the friend's link is closed (BYE) by the time it reads the notice
    Builder.step({ host, friend }, 3)
    eq(friend:said("10.0.x.x:25560 closed the session. You are offline; coop_reconnect joins again once they host."), 1,
        friend:consoleText())
    eq(friend:said("lost the connection"), 0, "the drop after the notice is not a reconnect")
    falsy(Builder.puppetOf(friend, 1), "the host's puppet is gone")
    local dials = friend.api.connects
    FakeNet.clock = FakeNet.clock + 60000
    Builder.step({ host, friend }, 5)
    eq(friend.api.connects, dials, "no retry in 60 s")
    eq(friend.app.connection:target(), nil)
    truthy(friend:command("coop_status"):find("offline", 1, true))
    eq(host:said("session closed; you are offline."), 1, host:consoleText())
    eq(host:said("closed the session"), 0, "the host does not hear its own notice")
    local status = host:command("coop_status")
    truthy(status:find("offline", 1, true), status)
    falsy(status:find("hosting on port", 1, true), status)
end)

test("after the host closes, coop_reconnect joins again once they host", function()
    local host, friend = hostWithFriend()
    host:command("coop_disconnect")
    Builder.step({ host, friend }, 3)
    truthy(friend:settingsText():find("last_host=d1|10.0.0.7|25560|", 1, true), "the friend keeps its last host")
    truthy(host:command("host"):find("hosting on port 25560", 1, true), "the host can host again")
    truthy(friend:command("coop_reconnect"):find("connecting to 10.0.0.7:25560", 1, true))
    Builder.step({ host, friend }, 25)
    local hostId = host.app.connection:id()
    truthy(hostId and Builder.puppetOf(friend, hostId), "together again")
end)

test("a relay that shuts down (Q) is not retried by anyone", function()
    local a, b, relays = setup()
    connectBoth(a, b)
    relays["10.0.0.5"]:announceClose("relay shutting down")
    relays["10.0.0.5"]:shutDown()
    Builder.step({ a, b }, 3)
    eq(a:said("10.0.x.x:25560 closed the session."), 1, a:consoleText())
    eq(b:said("10.0.x.x:25560 closed the session."), 1, b:consoleText())
    local dials = a.api.connects + b.api.connects
    FakeNet.clock = FakeNet.clock + 60000
    Builder.step({ a, b }, 3)
    eq(a.api.connects + b.api.connects, dials, "nobody redials")
    falsy(Builder.puppetOf(a, 2)); falsy(Builder.puppetOf(b, 1))
end)

test("a Q queued behind more messages than one tick reads is still heard before the drop", function()
    local host, friend = hostWithFriend()
    -- the friend's game thread stalls (a loading screen) while poses pile up, then the host closes
    for i = 1, 450 do friend.api.arrive(string.format("P|1|1;%d;100,200,50;0,0,0,1;1,1,1", 1000 + i)) end
    host:command("coop_disconnect")
    Builder.step({ host }, 1) -- the close ends: the friend's link closes behind the Q
    eq(friend.api.SBNet_State(), 3, "closed, with 450 poses, the host's X and the Q still waiting")
    Builder.step({ friend }, 1)
    eq(friend:said("closed the session"), 0, "a tick reads 400 messages: the Q is still waiting")
    eq(friend:said("lost the connection"), 0, "and a closed link is not acted on before its inbox is empty")
    Builder.step({ friend }, 2)
    eq(friend:said("10.0.x.x:25560 closed the session."), 1, friend:consoleText())
    eq(friend:said("lost the connection"), 0, friend:consoleText())
    local dials = friend.api.connects
    FakeNet.clock = FakeNet.clock + 60000
    Builder.step({ host, friend }, 5)
    eq(friend.api.connects, dials, "no redial")
    eq(friend.app.connection:target(), nil)
end)

-- Review leftover of phase 1: the network thread queues the Q and closes the link just as a tick's
-- last poll comes back empty. The state was read before the polls, so the closed link waits for the
-- next tick, which reads the Q first.
test("a Q queued as a tick's last poll comes back empty is heard once, never as a lost connection", function()
    local host, friend = hostWithFriend()
    local real = friend.api.SBNet_Poll
    local armed, fired = true, false
    friend.api.SBNet_Poll = function()
        local message = real()
        if message == nil and armed then
            armed, fired = false, true
            friend.api.arrive("Q|host closed the session")
            friend.api.closeLink("the relay closed the connection")
        end
        return message
    end
    Builder.step({ friend }, 1)
    truthy(fired, "the poll came back empty during the tick")
    eq(friend:said("closed the session"), 0, "the Q came after the last poll of that tick")
    eq(friend:said("lost the connection"), 0, "and the link that closed meanwhile is not acted on yet")
    Builder.step({ friend }, 2)
    eq(friend:said("10.0.x.x:25560 closed the session."), 1, friend:consoleText())
    eq(friend:said("lost the connection"), 0, friend:consoleText())
    local dials = friend.api.connects
    FakeNet.clock = FakeNet.clock + 60000
    Builder.step({ host, friend }, 5)
    eq(friend.api.connects, dials, "no redial")
    eq(friend.app.connection:target(), nil)
end)

test("a host whose SBCoopNet.dll has no SBNet_HostClose hears that nobody was told", function()
    local host, friend = hostWithFriend()
    host.api.SBNet_HostClose = nil -- a DLL older than the mod
    eq(host:command("coop_disconnect"),
        "closing your session...\nthis SBCoopNet.dll is older than the mod: players were dropped without notice")
    Builder.step({ host, friend }, 3)
    eq(host:said("session closed; you are offline."), 1, host:consoleText())
    eq(friend:said("closed the session"), 0, "no Q reached the friend")
    eq(friend:said("lost the connection"), 1, "dropped without notice: " .. friend:consoleText())
end)

test("while its session closes, the host can leave a host it joined meanwhile", function()
    local host, friend, relays = hostWithFriend()
    relays["10.0.0.5"] = FakeNet.relay()
    host:command("coop_disconnect") -- the close takes up to 2.5 s
    truthy(host:command("connect 10.0.0.5"):find("connecting to 10.0.0.5:25560", 1, true))
    eq(host:command("coop_disconnect"), "disconnected (your session is still closing)")
    eq(host.app.connection:target(), nil, "left")
    eq(host:command("coop_disconnect"), "your session is already closing", "nothing else to leave")
    Builder.step({ host, friend }, 3)
    eq(host:said("session closed; you are offline."), 1, host:consoleText())
end)

test("a close that ends while the host is on another host does not call it offline", function()
    local host, friend, relays = hostWithFriend()
    relays["10.0.0.5"] = FakeNet.relay()
    host:command("coop_disconnect")
    host:command("connect 10.0.0.5") -- still dialing when the close ends, then welcomed
    Builder.step({ host, friend }, 3)
    eq(host:said("session closed."), 1, host:consoleText())
    eq(host:said("you are offline"), 0, host:consoleText())
    truthy(host.app.connection:id(), "on 10.0.0.5: " .. host:consoleText())
    eq(friend:said("10.0.x.x:25560 closed the session."), 1, friend:consoleText())
end)

test("a joiner's coop_disconnect keeps the last host and says auto-connect stays on, once", function()
    local a, b = setup()
    connectBoth(a, b)
    local seen = tonumber(a:settingsText():match("last_host=d1|10%.0%.0%.5|25560|(%d+)"))
    truthy(seen and seen >= Builder.EPOCH, "saved at the welcome: " .. a:settingsText())
    eq(a:command("coop_disconnect"),
        "disconnected\nauto-connect stays on for your next launch (coop_autoconnect off to stop it).")
    truthy(a:settingsText():find("last_host=d1|10.0.0.5|25560|", 1, true), "kept")
    a:command("connect 10.0.0.5")
    Builder.step({ a, b }, 10)
    eq(a:command("coop_disconnect"), "disconnected", "said once per launch")
end)

test("a relaunch joins the last host by itself, once, and says so", function()
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local a = Builder.client("A", relays, "F02")
    a:command("connect 10.0.0.5")
    Builder.step({ a }, 5)
    local again = Builder.relaunch(a, relays) -- quits without coop_disconnect
    eq(again.api.connects, 0, "nothing is dialed before the first tick")
    Builder.step({ again }, 20)
    eq(again.api.connects, 1, "dialed once")
    eq(again.api.connectedTo.host, "10.0.0.5"); eq(again.api.connectedTo.port, 25560)
    eq(again:said("auto-connecting to 10.0.x.x:25560 (your last host)... coop_autoconnect off stops this."), 1,
        again:consoleText())
    truthy(again.app.connection:id(), "joined: " .. again:consoleText())
    local status = again:command("coop_status")
    truthy(status:find("  auto%-connect: on %(last host: 10%.0%.0%.5:25560, seen %d%d%d%d%-%d%d%-%d%d %d%d:%d%d%)"), status)
end)

test("an auto-connected player dropped without a notice reconnects as before", function()
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local a = Builder.client("A", relays, "F02")
    a:command("connect 10.0.0.5")
    Builder.step({ a }, 5)
    local again = Builder.relaunch(a, relays)
    Builder.step({ again }, 10)
    truthy(again.app.connection:id(), "auto-connected")
    again.api.kick() -- the host crashed or the network blinked: no Q
    Builder.step({ again }, 3)
    eq(again:said("lost the connection"), 1, again:consoleText())
    FakeNet.clock = FakeNet.clock + 2000
    Builder.step({ again }, 5)
    truthy(again.app.connection:id(), "back in: " .. again:consoleText())
end)

test("coop_autoconnect off is saved and stops the launch dial; coop_reconnect still joins", function()
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local a = Builder.client("A", relays, "F02")
    a:command("connect 10.0.0.5")
    Builder.step({ a }, 5)
    truthy(a:command("coop_autoconnect"):find("auto-connect: on (last host: 10.0.0.5:25560", 1, true))
    truthy(a:command("coop_autoconnect off"):find("auto-connect off", 1, true))
    truthy(a:settingsText():find("auto_connect=off", 1, true), a:settingsText())
    eq(a:command("coop_autoconnect"), "auto-connect: off")
    eq(a:command("coop_autoconnect maybe"), "usage: coop_autoconnect [on|off]")
    eq(a:command("coop_disconnect"), "disconnected", "no auto-connect reminder while it is off")
    local again = Builder.relaunch(a, relays)
    Builder.step({ again }, 20)
    eq(again.api.connects, 0, "no dial at launch")
    eq(again:said("auto-connecting"), 0)
    truthy(again:command("coop_status"):find("  auto-connect: off", 1, true))
    truthy(again:command("coop_reconnect"):find("connecting to 10.0.0.5:25560", 1, true), "whatever the toggle says")
    Builder.step({ again }, 10)
    truthy(again.app.connection:id(), "joined")
    truthy(again:command("coop_autoconnect on"):find("auto-connect on", 1, true))
    truthy(again:settingsText():find("auto_connect=on", 1, true))
end)

test("coop_reconnect without a last host says what to do", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    eq(solo:command("coop_reconnect"), "no last host yet: join someone first")
    eq(solo.api.connects, 0)
    truthy(solo:command("coop_status"):find("  auto-connect: on (no last host yet)", 1, true))
end)

-- A game whose settings.txt already names a last host, as after an earlier session.
local function launchWithLastHost(relays, host)
    Builder.defineAssets()
    local files = { [Builder.SETTINGS] = "last_host=d1|" .. host .. "|25560|" .. Builder.EPOCH .. "\nname=Eve500\n" }
    return Builder.client("Late", relays, "F02", { files = files })
end

test("auto-connect is quiet, slows to every 15 s after a minute and gives up after 30 min", function()
    local c = launchWithLastHost({}, "198.51.100.20")
    Builder.step({ c }, 2)
    eq(c:said("auto-connecting to 198.51.x.x:25560 (your last host)"), 1, c:consoleText())
    for _ = 1, 58 do FakeNet.clock = FakeNet.clock + 1000; Builder.step({ c }, 1) end
    eq(c:said("198.51.x.x:25560 did not answer yet"), 1, c:consoleText())
    eq(c:said("could not connect"), 0, "not the manual connect's texts")
    truthy(c.api.connects >= 10, "about every 5 s in the first minute: " .. c.api.connects)
    eq(c:said("is not answering"), 0, "not before a minute")
    FakeNet.clock = FakeNet.clock + 2000; Builder.step({ c }, 1)
    eq(c:said("198.51.x.x:25560 is not answering (not hosting yet?). Still trying every 15 s for 30 min."), 1,
        c:consoleText())
    local before = c.api.connects
    for _ = 1, 60 do FakeNet.clock = FakeNet.clock + 1000; Builder.step({ c }, 1) end
    local perMinute = c.api.connects - before
    truthy(perMinute >= 3 and perMinute <= 5, "about every 15 s after the first minute: " .. perMinute)
    for _ = 1, 28 * 4 + 2 do FakeNet.clock = FakeNet.clock + 15000; Builder.step({ c }, 1) end
    eq(c:said("198.51.x.x:25560 did not answer for 30 min; auto-connect stopped. coop_reconnect tries again."), 1,
        c:consoleText())
    eq(c.app.connection:target(), nil, "given up")
    local dials = c.api.connects
    FakeNet.clock = FakeNet.clock + 600000
    Builder.step({ c }, 3)
    eq(c.api.connects, dials, "no dial after giving up")
    eq(c:said("did not answer yet"), 1, "the failure was said once in 30 min")
    eq(c:said("is not answering"), 1)
    truthy(c:settingsText():find("last_host=d1|198.51.100.20|25560|", 1, true), "kept for the next launch")
end)

test("coop_autoconnect off stops an auto-connect that is still dialing", function()
    local c = launchWithLastHost({ ["198.51.100.7"] = "blackhole" }, "198.51.100.7")
    Builder.step({ c }, 2)
    truthy(c.app.connection:target(), "dialing")
    truthy(c:command("coop_autoconnect off"):find("stopped dialing 198.51.100.7:25560", 1, true))
    eq(c.app.connection:target(), nil)
    local dials = c.api.connects
    FakeNet.clock = FakeNet.clock + 60000
    Builder.step({ c }, 3)
    eq(c.api.connects, dials, "stopped")
end)

test("a junk last_host in settings.txt is ignored with one warning", function()
    Builder.defineAssets()
    local files = { [Builder.SETTINGS] = "last_host=d1|bad host!|nope\nname=Eve501\n" }
    local c = Builder.client("Junk", {}, "F02", { files = files })
    Builder.step({ c }, 3)
    c:command("coop_status")
    eq(c.api.connects, 0, "nothing to dial")
    local _, warnings = c:logText():gsub("last_host", "")
    eq(warnings, 1, c:logText())
end)

-- 1.2.16: a new copy's cloth was made from the mesh's reference pose and thrown by its first pose ("up in the air
-- before settling"): it starts over once that pose is on, once per build.
test("a new puppet's cloth starts over once its first pose is on", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    solo:command("coop_mirror")
    Builder.step({ solo }, 20)
    local actor = puppetActor(solo, 0)
    truthy(actor, "the mirror")
    local resets = 0
    local function count()
        local n = 0
        for _, c in ipairs(actor.components) do n = n + #Fake.callsOf(c, "ForceClothNextUpdateTeleportAndReset") end
        return n
    end
    resets = count()
    truthy(resets >= 1, "the parts that follow a skeleton start over")
    Builder.step({ solo }, 20)
    eq(count(), resets, "once per build")
end)

test("mirror shows a copy of yourself offline", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    truthy(solo:command("coop_mirror"):find("mirror on", 1, true))
    Builder.step({ solo }, 20)
    local actor, puppet = puppetActor(solo, 0)
    truthy(actor, "mirror puppet")
    near(actor.location.Y, 350, 0.01, "offset to the side")
    eq(solo:command("coop_mirror"), "mirror off")
    falsy(actor:IsValid())
end)

test("coop_name is saved and sent", function()
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local a = Builder.client("A", relays, "F02")
    eq(a:command("coop_name Nova the Brave"), "your name is now 'Nova the Brave'")
    truthy(a.files["C:/fake/SBCoop/settings.txt"]:find("name=Nova the Brave", 1, true))
    a:command("connect 10.0.0.5")
    Builder.step({ a }, 3)
    local hello
    for _, t in ipairs(a.api.sent) do if t:sub(1, 2) == "H|" then hello = t end end
    eq(hello, "H|2|Nova the Brave")
end)

test("bad input from peers is ignored", function()
    local a, b = setup()
    connectBoth(a, b)
    local remotes = b.app.remotes
    remotes:onAppearance(1, "v1\nC;1;XX")
    remotes:onPose(1, "garbage", FakeNet.clock)
    remotes:onPose(99, "1;1;0,0,0;0,0,0,1;1,1,1", FakeNet.clock)
    Builder.step({ a, b }, 3)
    truthy(Builder.puppetOf(b, 1):alive(), "existing puppet unaffected")
end)

test("coop_dump writes a report", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    -- the dump writes with the real io library; point it at a temp file
    solo.app.dump._d.reader = solo.app.reader
    local path = os.tmpname()
    local ok, result = solo.app.dump:write(path)
    truthy(ok, tostring(result))
    local f = assert(io.open(path, "r"))
    local text = f:read("a")
    f:close()
    os.remove(path)
    truthy(text:find("mesh components: 5", 1, true), "lists body, hair, eyes, earring and the attached sword")
    truthy(text:find("B;0;" .. Builder.BODY, 1, true), "includes the appearance blob")
end)

test("coop_dump shows what the game's equipment menu has on and what the item tables make it of", function()
    Builder.defineAssets()
    Builder.defineItemTables()
    local solo = Builder.client("Solo", {}, "F02")
    Builder.step({ solo }, 1)
    Builder.dress(solo, 0)
    local path = os.tmpname()
    truthy(solo.app.dump:write(path))
    local f = assert(io.open(path, "r"))
    local text = f:read("a")
    f:close()
    os.remove(path)
    truthy(text:find("the game dressing you (its NotifyBP_SetMesh): watched, 1 mesh(es) seen since the mod started", 1, true), text)
    truthy(text:find("mesh slot 0: " .. Builder.BODY, 1, true), text)
    truthy(text:find("the save being played: StellarBladeSave01: 1=Gear_Common_1*, 5=BS_08*, 8=Hair_000, 10=Earring_001*",
        1, true), text)
    truthy(text:find("cutscenes:\n  in your cutscenes: the other players are hidden", 1, true), text)
    falsy(text:find(Builder.ACCOUNT, 1, true), "no account id")
    truthy(text:find("CurrentSaveContext: 5 suit=BS_08, 8 hair=Hair_000, 10 accessory 1=Earring_001", 1, true), text)
    truthy(text:find("FindAllOf SBSaveGame /Engine/Transient.SBSaveGame_Solo: 5 suit=BS_08", 1, true), text)
    truthy(text:find("BS_08: Category=NanoSuit EquipmentAlias=Body_BS_08 EquipmentAlias2=None", 1, true), text)
    truthy(text:find("Body_BS_08: Type=Body MountingResourcePath=SkeletalMesh'" .. Builder.SUIT_MESH .. "'", 1, true), text)
    truthy(text:find("Hair_Default_Part1: Type=Hair1 MountingResourcePath=SkeletalMesh'" .. Builder.HAIR .. "' AnimAssetPath="
        .. Builder.HAIR_ANIM, 1, true), text)
    truthy(text:find("Earring_001: Type=Accessory1", 1, true), text)
end)

test("loading screens queue at most one tick, and none at all while alone", function()
    Builder.defineAssets()
    local alone = Builder.client("Alone", {}, "F02")
    for _ = 1, 100 do alone.loops[1]() end -- 25 s of watchdog looks without a frame
    eq(#alone.queue, 0, "alone (not connected, not hosting): nothing is queued (1.2.25)")
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local solo = Builder.client("Solo", relays, "F02")
    solo:command("connect 10.0.0.5")
    Builder.step({ solo }, 5)
    -- no frame for 25 s (the watchdog's background tick starts after 1 s without one, then once a second)
    for _ = 1, 100 do solo.loops[1]() end
    eq(#solo.queue, 1, "connected: one queued at a time")
end)

test("oversized pose messages are split per track", function()
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local a = Builder.client("A", relays, "F02")
    local b = Builder.client("B", relays, "F02")
    connectBoth(a, b)
    -- make every encoded track huge, as with a very large skeleton
    local real = a.api.SBPose_Encode
    a.api.SBPose_Encode = function(...)
        local text = real(...)
        return text and (text .. string.rep("A", 120000)) or nil
    end
    local before = #a.api.sent
    a.parts.body.animPose[2] = { X = 9, Y = 0, Z = 90, tag = "big" }
    a.app.broadcast:forceKeyframe()
    Builder.step({ a, b }, 6)
    local biggest, poses = 0, 0
    for i = before + 1, #a.api.sent do
        local t = a.api.sent[i]
        if t:sub(1, 2) == "P|" then
            poses = poses + 1
            biggest = math.max(biggest, #t)
        end
    end
    truthy(poses >= 2, "tracks went out as separate messages")
    truthy(biggest < 192 * 1024, "each message fits the relay limit: " .. biggest)
end)

-- ---- review lua-mod pass 1 -------------------------------------------------------------------
test("a puppet whose body cannot load fails cleanly and stops retrying", function()
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local a = Builder.client("A", relays, "F02")
    a.parts.body:SetSkeletalMesh(Fake.assets[Builder.MODBODY], true)
    local b = Builder.client("B", relays, "F02")
    Fake.remove(Builder.MODBODY)
    b.parts.body.SkeletalMesh = nil -- and no fallback body either (e.g. mid map load)
    a:command("connect 10.0.0.5")
    b:command("connect 10.0.0.5")
    Builder.step({ a, b }, 60)
    falsy(b:logText():find("tick failed", 1, true), "no error escaped the tick")
    local leaked = 0
    for _, actor in ipairs(Fake.spawned) do
        if actor.world == b.world and actor:IsValid() then leaked = leaked + 1 end
    end
    eq(leaked, 0, "no leaked puppet actors")
    local peer = b.app.remotes._peers[1]
    eq(peer.failures, 3, "three attempts, then it stops")
    Fake.skeletalMesh(Builder.MODBODY, { "root", "pelvis", "spine", "head", "hand_r", "pony_root", "skirt_1" }, {})
end)

test("appearance spam is applied at most four times a second", function()
    local a, b = setup()
    connectBoth(a, b)
    local puppet = Builder.puppetOf(b, 1)
    local updates = 0
    local real = puppet.update
    puppet.update = function(...) updates = updates + 1; return real(...) end
    local blob = assert(a.app.broadcast._blob)
    for _ = 1, 50 do
        b.app.remotes:onAppearance(1, blob:gsub("Gloss;0%.5", "Gloss;0." .. math.random(1, 9)))
        Builder.step({ b }, 1)
    end
    truthy(updates <= 4, "50 appearance messages in 0.8 s, " .. updates .. " applied")
end)

test("a protocol refusal stops the retries", function()
    Builder.defineAssets()
    local relay = FakeNet.relay()
    relay.receive = function(_, c, text)
        if text:sub(1, 2) == "H|" then c.inbox[#c.inbox + 1] = "E|protocol mismatch: relay speaks 2, client 1" end
    end
    local a = Builder.client("A", { ["10.0.0.9"] = relay }, "F02")
    a:command("connect 10.0.0.9")
    Builder.step({ a }, 3)
    FakeNet.clock = FakeNet.clock + 20000
    Builder.step({ a }, 3)
    eq(a.app.connection:target(), nil)
    eq(a.api.connects, 1, "dialed once")
    truthy(a:command("coop_status"):find("offline", 1, true))
end)

test("bone names from peers are looked up without growing the name pool", function()
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local a = Builder.client("A", relays, "F02")
    a.parts.body:SetSkeletalMesh(Fake.assets[Builder.MODBODY], true)
    local b = Builder.client("B", relays, "F02")
    Fake.remove(Builder.MODBODY)
    a:command("connect 10.0.0.5")
    b:command("connect 10.0.0.5")
    Fake.findLog = {}
    Builder.step({ a, b }, 30)
    truthy(Fake.findLog["skirt_1"], "the remap looked the bone name up in find mode")
    Fake.skeletalMesh(Builder.MODBODY, { "root", "pelvis", "spine", "head", "hand_r", "pony_root", "skirt_1" }, {})
end)

-- ---- in-game console messages ----------------------------------------------------------------
test("joins, leaves and the connection show in everyone's in-game console", function()
    local a, b = setup()
    connectBoth(a, b)
    truthy(a:consoleText():find("[SBCoop] connected to 10.0.x.x:25560 as #1", 1, true), a:consoleText())
    local bName = b.app.session:name()
    local aName = a.app.session:name()
    truthy(a:consoleText():find(bName .. " joined your level", 1, true), a:consoleText())
    truthy(b:consoleText():find(aName .. " joined your level", 1, true), b:consoleText())
    b:command("coop_disconnect")
    Builder.step({ a, b }, 3)
    truthy(a:consoleText():find(bName .. " left your level", 1, true), a:consoleText())
end)

test("a failed connect is reported in the console, once", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    solo:command("connect 203.0.113.9")
    Builder.step({ solo }, 3)
    FakeNet.clock = FakeNet.clock + 6000
    Builder.step({ solo }, 3)
    local text = solo:consoleText()
    truthy(text:find("could not connect: cannot connect to 203.0.x.x", 1, true), text)
    local _, count = text:gsub("could not connect", "")
    eq(count, 1, "not repeated on every retry")
end)

test("the host sees players connect before they reach its level", function()
    Builder.defineAssets()
    local relays = {}
    local host = Builder.client("Host", relays, "F02")
    host:command("host")
    Builder.step({ host }, 3)
    local friend = Builder.client("Friend", { ["10.0.0.7"] = relays["127.0.0.1"] }, "Xion")
    friend:command("connect 10.0.0.7")
    Builder.step({ host, friend }, 3)
    truthy(host:consoleText():find("host: 2 player(s) connected", 1, true), host:consoleText())
    falsy(host:consoleText():find("joined your level", 1, true), "different level: no join yet")
end)

test("no answer within 10 s is reported, with what to check, then retried", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", { ["198.51.100.7"] = "blackhole" }, "F02")
    solo:command("connect 198.51.100.7")
    Builder.step({ solo }, 300) -- 4.8 s
    falsy(solo:consoleText():find("could not reach", 1, true), "not before 10 s")
    Builder.step({ solo }, 400) -- 11.2 s
    local text = solo:consoleText()
    truthy(text:find("could not reach 198.51.x.x:25560 within 10 s", 1, true), text)
    truthy(text:find("over the internet ask the host for an invite code (coop_join)", 1, true), text)
    falsy(text:find("port forward", 1, true), "1.2.0 needs no port forward: " .. text)
    local before = solo.api.connects
    FakeNet.clock = FakeNet.clock + 6000
    Builder.step({ solo }, 2)
    truthy(solo.api.connects > before, "it dials again")
    FakeNet.clock = FakeNet.clock + 11000
    Builder.step({ solo }, 2)
    local _, count = solo:consoleText():gsub("could not reach", "")
    eq(count, 1, "said once, not on every retry")
end)

test("a port that accepts but never answers is reported as such", function()
    Builder.defineAssets()
    local silent = FakeNet.relay()
    silent.receive = function() end -- accepts the connection, never welcomes
    local solo = Builder.client("Solo", { ["198.51.100.8"] = silent }, "F02")
    solo:command("connect 198.51.100.8")
    Builder.step({ solo }, 700)
    truthy(solo:consoleText():find("nothing answered in 10 s", 1, true), solo:consoleText())
end)

-- 1.2.0 invite joining end to end (tests/test_lua_mod.py runs this file; test_invite registers with the
-- same runner), and auto-accept.
require("test_invite")
require("test_autoaccept")

-- ---- 1.2.13: others see the outfit the game's equipment menu has on, not an outfit mod's -------------------
local function moddedSolo(options)
    Builder.defineAssets()
    options = options or {}
    options.files = Builder.catalogFiles(options.files or {})
    options.config = options.config or {}
    options.config.VanillaCatalogFolder = Builder.CATALOG
    local solo = Builder.client("Solo", {}, "F02", options)
    -- an outfit mod: the body wears its mesh, and it adds a part of its own that follows the body
    solo.parts.body:SetSkeletalMesh(Fake.assets[Builder.MODBODY], true)
    local stocking = Fake.component("SkeletalMeshComponent", solo.character,
        { world = solo.parts.body.world, attachParent = solo.parts.body })
    stocking:SetSkeletalMesh(Fake.assets[Builder.MOD_PART], true)
    stocking.MasterPoseComponent = solo.parts.body
    solo.character.components[#solo.character.components + 1] = stocking
    return solo
end

test("the mirror shows the game's equipped suit, not the outfit mod you wear, and the mod's own part is hidden", function()
    local solo = moddedSolo()
    solo:command("coop_mirror")
    Builder.step({ solo }, 30)
    local actor = puppetActor(solo, 0)
    truthy(actor, "the mirror")
    local parts = partsByMesh(actor)
    truthy(parts[Builder.SUIT_MESH .. "@SkeletalMeshComponent"], "the body shows the game's suit")
    falsy(parts[Builder.MODBODY .. "@SkeletalMeshComponent"], "not the outfit mod's body")
    truthy(parts[Builder.SUIT_MESH .. "@PoseableMeshComponent"], "its skeleton is the suit's too")
    eq(solo.api.remaps["0:0"], "0,1,2,3,4,5,-1", "the stream (the mod body's bones) is matched to it by name")
    local stocking = parts[Builder.MOD_PART .. "@SkeletalMeshComponent"]
    truthy(stocking and stocking.visible == false, "the mod's own part is hidden")
    truthy(parts[Builder.HAIR .. "@SkeletalMeshComponent"], "the equipped hair is the one worn: kept")
    truthy(parts[Builder.SWORD .. "@SkeletalMeshComponent"], "the weapon is kept")
    -- 1.2.13 took the suit from a save object in memory (a title-screen leftover in game); the save being played on
    -- disk (StellarBladeSave01, named by the controller; Save00 is an older playthrough with another suit) says BS_08
    truthy(solo:logText():find("others see the game's outfit (the save StellarBladeSave01): suit BS_08 instead of "
        .. "VK_Nier | hidden (outfit mod parts): SK_Stocking", 1, true), solo:logText())
    -- the stream's bones the game's suit lacks are named (1.2.16: is the ponytail chain among them?)
    truthy(solo:logText():find("1 of their 7 bones (track 0) have no match on CH_P_EVE_16: skirt_1", 1, true),
        solo:logText())
    local reply = solo:command("coop_outfit")
    truthy(reply:find("sent: suit BS_08 instead of VK_Nier", 1, true), reply)
    truthy(reply:find("as worn (already the game's): hair Hair_000", 1, true), reply)
end)

-- 1.2.15: the operator, "it's using the games default outfit now, now just need to get it to use the selected outfit"
test("what the game itself dresses you in wins over the save, and an equipment change is sent at once", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02", { files = Builder.catalogFiles({}),
        config = { VanillaCatalogFolder = Builder.CATALOG } })
    solo:command("coop_mirror")
    Builder.step({ solo }, 1) -- your character exists: the mod watches the game dressing it
    Builder.dress(solo, 0)    -- the game puts on the suit picked in its equipment menu (the body wears CH_P_EVE_09)
    -- then the outfit mod puts its own dress on, which sends the same event: its mesh is not one of the game's
    solo.parts.body:SetSkeletalMesh(Fake.assets[Builder.MODBODY], true)
    Builder.dress(solo, 0)
    Builder.step({ solo }, 200)
    local parts = partsByMesh(puppetActor(solo, 0))
    truthy(parts[Builder.BODY .. "@SkeletalMeshComponent"], "the suit the game put on, not the save's BS_08")
    falsy(parts[Builder.MODBODY .. "@SkeletalMeshComponent"], "not the outfit mod's")
    truthy(solo:logText():find("others see the game's outfit (the game dressing you and the save StellarBladeSave01): "
        .. "suit CH_P_EVE_09 instead of VK_Nier", 1, true), solo:logText())
    -- another suit in the equipment menu: the game's mesh, then the mod's again (the parts look unchanged after it)
    solo.parts.body:SetSkeletalMesh(Fake.assets[Builder.SUIT_MESH], true)
    Builder.dress(solo, 0)
    solo.parts.body:SetSkeletalMesh(Fake.assets[Builder.MODBODY], true)
    Builder.step({ solo }, 30) -- well before the next full read of your look (5 s)
    truthy(solo.app.broadcast._blob:find(Builder.SUIT_MESH, 1, true), "the new suit is sent at once")
    Builder.step({ solo }, 170) -- the copy rebuilds for it once it held (1.2.23)
    truthy(partsByMesh(puppetActor(solo, 0))[Builder.SUIT_MESH .. "@SkeletalMeshComponent"], "and the copy wears it")
end)

test("coop_outfit worn sends what you wear again, and is saved", function()
    local solo = moddedSolo()
    solo:command("coop_mirror")
    Builder.step({ solo }, 200)
    local reply = solo:command("coop_outfit worn")
    truthy(reply:find("what you wear", 1, true), reply)
    Builder.step({ solo }, 200)
    local parts = partsByMesh(puppetActor(solo, 0))
    truthy(parts[Builder.MODBODY .. "@SkeletalMeshComponent"], "the outfit mod's body again")
    truthy(parts[Builder.MOD_PART .. "@SkeletalMeshComponent"].visible, "and its part")
    truthy(solo:settingsText():find("outfit=worn", 1, true), solo:settingsText())
    eq(solo:command("coop_outfit nonsense"), "usage: coop_outfit [game|worn]")
    solo:command("coop_outfit game")
    Builder.step({ solo }, 200)
    truthy(partsByMesh(puppetActor(solo, 0))[Builder.SUIT_MESH .. "@SkeletalMeshComponent"], "the game's again")
end)

test("without the item catalog, or with nothing readable equipped, what you wear is sent, and the log says why", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02", { config = { VanillaCatalogFolder = "C:/nowhere/" } })
    solo.parts.body:SetSkeletalMesh(Fake.assets[Builder.MODBODY], true)
    solo:command("coop_mirror")
    Builder.step({ solo }, 30)
    truthy(partsByMesh(puppetActor(solo, 0))[Builder.MODBODY .. "@SkeletalMeshComponent"], "as worn")
    truthy(solo:logText():find("no item catalog", 1, true), solo:logText())
    local blind = moddedSolo({ noSaves = true })
    blind:command("coop_mirror")
    Builder.step({ blind }, 30)
    truthy(partsByMesh(puppetActor(blind, 0))[Builder.MODBODY .. "@SkeletalMeshComponent"], "as worn")
    truthy(blind:logText():find("what the game has equipped is not known (no save found in your save folder): sending what "
        .. "you wear", 1, true), blind:logText())
    falsy(blind:logText():find(Builder.ACCOUNT, 1, true), "the account id is never logged")
end)

-- ---- 1.2.15: "when my character is in a live cutscene, hide all other users until I'm out" ----------------------
local function posesSent(client)
    local out = {}
    for _, text in ipairs(client.api.sent) do
        if text:sub(1, 2) == "P|" then out[#out + 1] = text:sub(3) end
    end
    return out
end

test("in your cutscene the others are hidden, and you on their screens, until it ends", function()
    local a, b = setup()
    connectBoth(a, b)
    Builder.step({ a, b }, 20)
    local onA, onB = puppetActor(a, 2), puppetActor(b, 1)
    truthy(onA and onB, "both see each other")
    falsy(onA.hidden)
    falsy(onB.hidden)
    -- a story scene plays A's character: the game counts it (AttachedToLevelSequenceRefCount), A has no control
    a.character.AttachedToLevelSequenceRefCount = 1
    a.character.PlayableWhenLevelSequenceRefCount = 0
    a.api.sent = {}
    Builder.step({ a, b }, 30)
    eq(onA.hidden, true, "A sees nobody")
    eq(onB.hidden, true, "B does not see A in their cutscene")
    truthy(a:logText():find("you are in a cutscene: the other players are hidden until it ends", 1, true))
    local poses = posesSent(a)
    truthy(#poses >= 1 and #poses <= 3, "a slow heartbeat, not 60 poses a second: " .. #poses)
    for _, blob in ipairs(poses) do
        eq(blob:sub(-2), ";c", "says A is in a cutscene")
        falsy(blob:find(";0=", 1, true), "no bones: nothing is read from A's character")
    end
    truthy(b:command("coop_status"):find("hidden: in a cutscene", 1, true), "B's status says why")
    truthy(a:command("coop_status"):find("hidden: you are in a cutscene", 1, true), "A's status says why")
    -- the scene cuts to its next take: A's count drops for a moment
    a.character.AttachedToLevelSequenceRefCount = 0
    Builder.step({ a, b }, 5)
    eq(onA.hidden, true, "a cut does not show the others")
    a.character.AttachedToLevelSequenceRefCount = 1
    Builder.step({ a, b }, 5)
    -- the scene ends
    a.character.AttachedToLevelSequenceRefCount = 0
    a.api.sent = {}
    Builder.step({ a, b }, 50)
    eq(onA.hidden, false, "A sees B again")
    eq(onB.hidden, false, "B sees A again")
    truthy(a:logText():find("cutscene over: the other players are shown again", 1, true))
    local key = false
    for _, blob in ipairs(posesSent(a)) do if blob:find(";0=K", 1, true) then key = true end end
    truthy(key, "a full pose goes out once it is over")
    truthy(Builder.puppetOf(a, 2):alive() and Builder.puppetOf(b, 1):alive(), "nobody was rebuilt for it")
    eq(Builder.puppetOf(a, 2)._actor, onA, "the same puppet")
end)

test("coop_cutscene show keeps the others shown in your cutscenes, and is saved", function()
    local a, b = setup()
    connectBoth(a, b)
    Builder.step({ a, b }, 20)
    local reply = a:command("coop_cutscene show")
    truthy(reply:find("the other players stay shown", 1, true), reply)
    truthy(a:settingsText():find("cutscenes=show", 1, true), a:settingsText())
    a.character.AttachedToLevelSequenceRefCount = 1
    Builder.step({ a, b }, 30)
    falsy(puppetActor(a, 2).hidden, "shown")
    falsy(puppetActor(b, 1).hidden, "and A on B's screen")
    eq(a:command("coop_cutscene nonsense"), "usage: coop_cutscene [hide|show]")
    reply = a:command("coop_cutscene hide")
    Builder.step({ a, b }, 5)
    eq(puppetActor(a, 2).hidden, true, "hidden again")
    truthy(reply:find("AttachedToLevelSequenceRefCount=1", 1, true), reply)
end)

-- tp (1.2.19): jump next to another player on your level, and back through a history.
local function placeAt(client, x, y)
    client.character.location = { X = x, Y = y, Z = 140 } -- the capsule's middle, 90 above the feet
    client.parts.body.world = { Translation = { X = x, Y = y, Z = 50 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 },
        Scale3D = { X = 1, Y = 1, Z = 1 } }
end

local function near(v, x, y, z, what)
    truthy(math.abs(v.X - x) < 0.01 and math.abs(v.Y - y) < 0.01 and math.abs(v.Z - z) < 0.01,
        string.format("%s: expected %.1f %.1f %.1f, got %.1f %.1f %.1f", what, x, y, z, v.X, v.Y, v.Z))
end

test("tp lists the players by join order (0 is the first, the host), jumps next to one and tp back undoes it", function()
    local a, b = setup()
    connectBoth(a, b)
    placeAt(a, 100, 200)
    placeAt(b, 3000, 200)
    Builder.step({ a, b }, 10)
    local A, B = a.app.session:name(), b.app.session:name()
    local list = a:command("tp")
    truthy(list:find("  0  " .. A .. " (you)", 1, true), list)
    truthy(list:find("  1  " .. B, 1, true), list)
    truthy(b:command("tp"):find("  1  " .. B .. " (you)", 1, true), "the same numbers on every game")

    eq(a:command("tp 1"), "teleported to " .. B .. " (tp back returns you; 1 in your history)")
    near(a.character.location, 2920, 200, 140, "80 cm from B on A's side, A's own height above B's feet")
    eq(a.character.rotation.Yaw, 0, "facing B")
    eq(a.world.controller and a.world.controller.controlRotation and a.world.controller.controlRotation.Yaw or 0, 0)

    placeAt(b, 3000, 1000) -- B walks on; A jumps again, by name this time
    Builder.step({ a, b }, 10)
    eq(a:command("tp " .. B:lower()), "teleported to " .. B .. " (tp back returns you; 2 in your history)")
    truthy(math.abs(a.character.location.Y - 1000) < 81, "next to B's new spot")

    eq(a:command("tp back"), "back where you were before jumping to " .. B .. " (1 more in your history)")
    near(a.character.location, 2920, 200, 140, "the spot before the second jump")
    eq(a:command("tp back"), "back where you were before jumping to " .. B .. " (0 more in your history)")
    near(a.character.location, 100, 200, 140, "where A started")
    eq(a:command("tp back"), "nowhere to go back to: your teleport history is empty")

    eq(a:command("tp 0"), "that is you (tp lists the others)")
    eq(a:command("tp 7"), "nobody is number or name '7' (2 player(s) in the session, numbered from 0; tp lists them)")
    eq(b:command("tp 0"), "teleported to " .. A .. " (tp back returns you; 1 in your history)", "the joiner jumps to the host's number")
    eq(a:command("coop_tp"), a:command("tp"), "coop_tp is the same command")
end)

test("tp works when the engine's teleport refuses the spot", function()
    local a, b = setup()
    connectBoth(a, b)
    placeAt(a, 100, 200)
    placeAt(b, -500, 200)
    Builder.step({ a, b }, 10)
    local B = b.app.session:name()
    a.character.teleportBlocked = true
    eq(a:command("tp 1"), "teleported to " .. B .. " (tp back returns you; 1 in your history)")
    near(a.character.location, -420, 200, 140, "set directly when TeleportTo says no")
    local solo = Builder.client("Solo", {}, "F02")
    eq(solo:command("tp"), "not in a session: tp jumps between players of one session")
    eq(solo:command("tp back"), "nowhere to go back to: your teleport history is empty")
end)

-- 1.2.20: the relay's roster names every player's level; a player on another level waits for you to travel there.
test("tp to a player on another level waits until you travel there, then jumps; tp back waits for your old level", function()
    local a, b = setup("F02", "E04")
    connectBoth(a, b)
    placeAt(a, 100, 200)
    Builder.step({ a, b }, 10)
    local B = b.app.session:name()
    local list = a:command("tp")
    truthy(list:find("  1  " .. B .. " - on Xion (E04)", 1, true), list)
    local reply = a:command("tp 1")
    truthy(reply:find(B .. " is on Xion (E04) and you are on F02", 1, true), reply)
    truthy(reply:find("fast travel", 1, true), reply)
    truthy(a:command("tp"):find("waiting: travel to Xion (E04) and you jump to " .. B, 1, true), "the list says it waits")
    near(a.character.location, 100, 200, 140, "nobody moved yet")

    a:moveTo("E04") -- the game's own fast travel takes A there
    placeAt(a, 0, 0)
    placeAt(b, 5000, 0)
    Builder.step({ a, b }, 150) -- settled on the level, B's pose came
    near(a.character.location, 4920, 0, 140, "next to B")
    eq(a:said("tp: teleported to " .. B), 1, a:consoleText())
    falsy(a.app.teleport:waiting())

    reply = a:command("tp back")
    truthy(reply:find("your last spot is on F02 and you are on Xion (E04)", 1, true), reply)
    a:moveTo("F02")
    placeAt(a, 9, 9)
    Builder.step({ a, b }, 150)
    near(a.character.location, 100, 200, 140, "back where tp was typed")
    eq(a:said("tp: back where you were before jumping to " .. B), 1, a:consoleText())
    eq(a.app.teleport:historySize(), 0)
end)

test("tp cancel stops waiting, a player leaving ends the wait, and an older relay lists only your level", function()
    local a, b = setup("F02", "E04")
    connectBoth(a, b)
    Builder.step({ a, b }, 10)
    local B = b.app.session:name()
    a:command("tp 1")
    eq(a:command("tp cancel"), "stopped waiting (your teleport history is kept)")
    eq(a:command("tp cancel"), "nothing to cancel: tp is not waiting for a level")
    a:command("tp 1")
    b:command("coop_disconnect")
    Builder.step({ a, b }, 10)
    eq(a:said("tp: " .. B .. " left the session"), 1, a:consoleText())
    falsy(a.app.teleport:waiting())

    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    relays["10.0.0.5"].noRoster = true
    local c = Builder.client("C", relays, "F02")
    local e = Builder.client("E", relays, "E04")
    truthy(c:command("connect 10.0.0.5"):find("connecting", 1, true))
    e:command("connect 10.0.0.5")
    Builder.step({ c, e }, 30)
    local list = c:command("tp")
    truthy(list:find("only your level is listed", 1, true), list)
    falsy(list:find("  1  " .. e.app.session:name(), 1, true), "a player on another level is not known")
end)

-- 1.2.21: the cross-level travel dry run (tp check): reads the pin and the travel state from the DLL, and your camps from
-- your save; it never travels.
local FakeSave = require("fake_save")
local SaveCamps = require("SaveCamps")

local GOOD = "pin=1;stamp=6ad8eff1;size=15fa3000;header=1;code=1;camp=1;warp=1;globals=1;client=1;world=1;guid=42;"
    .. "worldname=900,0;flow=2;phase=e;warpblock=0;started=0;arrival=0;other=0;death=0,0;respawn=1"

local function withCamps(client)
    local extra = FakeSave.camps({ { "DED10_Camp_01", "CampIndicator" }, { "DED10_Camp_03", "TeleportCamp" },
        { "Xion_Camp_10", "CampIndicator" }, { "Lobby_Thing", "SomethingElse" } },
        { { "DED10_EnvS_084", "Active" }, { "DED10_EnvS_085", "None" }, { "Xion_10_EnvS_009", "Active" } })
    client.files[Builder.SAVES .. Builder.SAVE_SLOT .. ".sav"] = FakeSave.file(300, FakeSave.entries(Builder.EQUIPPED),
        false, extra)
end

test("the save's camps are read per world: the camp screens' entries and the activated rows", function()
    local data = FakeSave.file(1, {}, false, FakeSave.camps(
        { { "DED10_Camp_01", "CampIndicator" }, { "DED10_Camp_03", "TeleportCamp" }, { "DED10_Camp_03", "CampIndicator" },
            { "Xion_Camp_10", "CampIndicator" }, { "DEDA_Camp_01", "CampIndicator" }, { "Other_1", "Menu" } },
        { { "DED10_EnvS_084", "Active" }, { "DED10_EnvS_085", "None" }, { "WLB_10_EnvS_001", "Active" },
            { "ME01_EnvS_002", "Deactive" } }))
    local r = assert(SaveCamps.parse(data))
    eq(table.concat(r.camps, ","), "DED10_Camp_01,DED10_Camp_03,Xion_Camp_10,DEDA_Camp_01", "once each, camp parents only")
    truthy(r.teleport.DED10_Camp_03); falsy(r.teleport.DED10_Camp_01)
    eq(table.concat(r.active, ","), "DED10_EnvS_084,WLB_10_EnvS_001")
    eq(#r.worlds.DrownedEidosDistrict.camps, 2); eq(r.worlds.DrownedEidosDistrict.active, 1)
    eq(r.worlds.DEDA.camps[1], "DEDA_Camp_01", "DEDA is not the Drowned Eidos District")
    eq(r.worlds.WasteLandB.active, 1); eq(r.worlds.MatrixEleven, nil, "a deactivated row counts for nothing")
    eq(SaveCamps.worldOf("MET10_Camp_00"), "Metropolitan"); eq(SaveCamps.worldOf("ME01_Camp_00"), "MatrixEleven")
    eq(SaveCamps.worldOf("SEcret"), nil, "a prefix counts only before a digit or _")
    eq(SaveCamps.parse("GVAS..."), nil)
end)

test("tp check names the camp a travel would use, with every guard, and travels nowhere", function()
    local a, b = setup("E04", "F02")
    withCamps(a)
    Fake.nameIndices = { Xion = 900, DrownedEidosDistrict = 901 }
    a.api.travelReport = GOOD
    connectBoth(a, b)
    placeAt(a, 100, 200)
    Builder.step({ a, b }, 10)
    local B = b.app.session:name()
    local text = a:command("tp check 1")
    truthy(text:find("travel dry run (reads only; nothing travels):", 1, true), text)
    truthy(text:find("game build 26123051: yes", 1, true), text)
    for _, guard in ipairs({ "ok   in game (flow 2", "ok   playing (phase e", "ok   no warp pending",
        "ok   no death-screen camp request", "ok   no respawn in flight" }) do
        truthy(text:find(guard, 1, true), guard .. " in " .. text)
    end
    truthy(text:find("you: level E04 = world Xion by the table; the game says Xion (name 900,0): the table agrees", 1, true), text)
    truthy(text:find("your save: DrownedEidosDistrict 2 camp(s), 1 active; Xion 1 camp(s), 1 active", 1, true), text)
    truthy(text:find("it would: fast travel to your camp DED10_Camp_03 in DrownedEidosDistrict (F02), then jump next to "
        .. B, 1, true), text)
    near(a.character.location, 100, 200, 140, "nobody moved")
    eq(Fake.fnameAdds > 0 and Fake.findLog.Xion == true, true, "the world names are looked up with FNAME_Find")
    truthy(a:command("tp 1"):find("tp check 1: what a mod travel there would do (dry run)", 1, true), "tp points at it")
    truthy(a:command("tp check"):find("you: level E04", 1, true), "tp check alone: your state")
    Fake.nameIndices = {}
end)

test("tp check stops on another game build, a guard, a disagreeing table, an unknown level or no camp there", function()
    local a, b = setup("E04", "F02")
    withCamps(a)
    Fake.nameIndices = { Xion = 900 }
    connectBoth(a, b)
    Builder.step({ a, b }, 10)
    local text = a:command("tp check 1") -- the fake's default: not build 26123051
    truthy(text:find("game build 26123051: NO", 1, true), text)
    truthy(text:find("a travel would be refused", 1, true), text)
    falsy(text:find("it would:", 1, true), text)

    a.api.travelReport = GOOD:gsub("warpblock=0", "warpblock=1"):gsub("respawn=1", "respawn=2")
    text = a:command("tp check 1")
    truthy(text:find("STOP no warp pending (1)", 1, true), text)
    truthy(text:find("STOP no respawn in flight (2)", 1, true), text)
    truthy(text:find("it would NOT go; it would: fast travel", 1, true), text)

    a.api.travelReport = GOOD:gsub("worldname=900,0", "worldname=12,0")
    text = a:command("tp check 1")
    truthy(text:find("the game says nil (name 12,0): CHECK THIS", 1, true), text)

    a.api.travelReport = GOOD:gsub("globals=1", "globals=0")
    truthy(a:command("tp check 1"):find("the game's travel objects are not set", 1, true))

    a.api.travelReport = GOOD
    a.files[Builder.SAVES .. Builder.SAVE_SLOT .. ".sav"] = FakeSave.file(300, FakeSave.entries(Builder.EQUIPPED), false,
        FakeSave.camps({ { "Xion_Camp_10", "CampIndicator" } }, {}))
    a.app.equipped._savedAt = -math.huge -- read the save again now
    text = a:command("tp check 1")
    truthy(text:find("STOP no camp of yours in DrownedEidosDistrict (F02)", 1, true), text)
    b:moveTo("Q99")
    Builder.step({ a, b }, 10)
    truthy(a:command("tp check 1"):find("level Q99 is not in the level table", 1, true))
    Fake.nameIndices = {}
end)

-- 1.2.22: tp's safe landing (held while the ground loads, put back on a fall through, else returned) and one history
-- entry however often a waiting tp is typed.
test("a jump holds you in place, then lets you fall onto the ground that loaded meanwhile", function()
    local a, b = setup()
    connectBoth(a, b)
    placeAt(a, 100, 200)
    placeAt(b, 3000, 200)
    Builder.step({ a, b }, 10)
    local moves = a.character.CharacterMovement
    a:command("tp 1")
    eq(moves.mode, 0, "held: no movement")
    truthy(a.app.teleport:landing())
    Builder.step({ a, b }, 60) -- 1 s: still held
    eq(moves.mode, 0)
    Builder.step({ a, b }, 40) -- past 1.5 s: let go, falling onto the floor
    eq(moves.modes[#moves.modes], 3, "MOVE_Falling")
    truthy(a.app.teleport:landing(), "watched while she falls")
    moves.mode = 1 -- she lands
    Builder.step({ a, b }, 20) -- she stood: nothing more happens
    falsy(a.app.teleport:landing())
    near(a.character.location, 2920, 200, 140, "where she landed")
    eq(a:said("tp: no ground"), 0)
end)

test("falling through the ground puts you back on the spot, and after two tries back where you jumped from", function()
    local a, b = setup()
    connectBoth(a, b)
    placeAt(a, 100, 200)
    placeAt(b, 3000, 200)
    Builder.step({ a, b }, 10)
    a:command("tp 1")
    local moves = a.character.CharacterMovement
    local function fallThrough()
        Builder.step({ a, b }, 100) -- held, then let go
        a.character.location = { X = 2920, Y = 200, Z = -2000 } -- through the floor that has not loaded
        Builder.step({ a, b }, 2)
    end
    fallThrough()
    eq(a:said("tp: no ground there yet: holding you on the spot while it loads"), 1, a:consoleText())
    near(a.character.location, 2920, 200, 140, "put back on the spot")
    eq(moves.mode, 0, "and held again")
    fallThrough()
    eq(a:said("tp: no ground there yet"), 2)
    fallThrough()
    eq(a:said("tp: the ground there did not load: you are back where you jumped from"), 1, a:consoleText())
    near(a.character.location, 100, 200, 140, "where tp was typed")
    eq(a.app.teleport:historySize(), 0, "that jump is undone")
end)

test("typing tp again while it waits for your travel keeps one history entry", function()
    local a, b = setup("F02", "E04")
    connectBoth(a, b)
    placeAt(a, 100, 200)
    Builder.step({ a, b }, 10)
    a:command("tp 1")
    local again = a:command("tp 1")
    truthy(again:find("still waiting: travel to Xion (E04) and you jump to", 1, true), again)
    truthy(again:find("(1 in your history)", 1, true), again)
    a:command("tp " .. b.app.session:name())
    eq(a.app.teleport:historySize(), 1, "one entry, whatever the repeats")
end)

-- 1.2.22: one timeline. The copy's root and skeleton are drawn the same delay behind, long enough to cover the send
-- interval and the network's jitter.
test("the copy's root and skeleton share one delay, at least 50 ms, longer on a jittery link", function()
    local a, b = setup()
    connectBoth(a, b)
    local x = 0
    local function walk(clients, ticks) -- A moves every frame: a pose each frame (standing still sends a heartbeat)
        for _ = 1, ticks do
            x = x + 5
            placeAt(a, x, 0)
            Builder.step(clients, 1)
        end
    end
    walk({ a, b }, 120)
    local puppet = Builder.puppetOf(b, 1)
    truthy(puppet, "B shows A")
    local steady = puppet._delay
    truthy(steady >= 50 and steady <= 150, "steady link: " .. tostring(steady))
    local delays = b.api.delays or {}
    truthy(#delays > 0, "the skeleton is drawn through SBPose_ApplyDelayed")
    eq(delays[#delays], puppet._delay, "the skeleton uses the root's delay")
    -- a jittery link: A's poses come in bursts (two ticks of nothing, then several at once)
    for _ = 1, 30 do
        walk({ a }, 3)
        Builder.step({ b }, 1)
    end
    truthy(puppet._delay > steady, string.format("longer with jitter: %.1f > %.1f", puppet._delay, steady))
    truthy(puppet._delay <= 150, "never past 150 ms")
end)

test("a late pose holds the copy on the last one it had, and the next one does not jump it past the timeline", function()
    local a, b = setup()
    connectBoth(a, b)
    placeAt(a, 0, 0)
    Builder.step({ a, b }, 60)
    local puppet = Builder.puppetOf(b, 1)
    local actor = puppet._actor
    for i = 1, 10 do -- A walks 10 cm a frame
        placeAt(a, i * 10, 0)
        Builder.step({ a, b }, 1)
    end
    local before = actor.location.X
    truthy(before < 100, "drawn behind A: " .. tostring(before))
    Builder.step({ b }, 4) -- A's packets are late: B goes on drawing its delayed timeline
    local held = actor.location.X
    truthy(held >= before and held <= 100, "no jump ahead while waiting: " .. tostring(held))
end)

-- 1.2.22: coop_soundprobe writes the game's sound notifies, the character's sound components and the montages Eve runs
-- with their notifies; it plays and changes nothing.
local function fakeObject(fullName, className, props)
    local class = { IsValid = function() return true end, GetFName = function() return Fake.FName(className) end,
        GetSuperStruct = function() return Fake.invalid end,
        ForEachProperty = function(_, fn)
            for _, name in ipairs(props.order) do fn({ GetFName = function() return Fake.FName(name) end }) end
        end }
    local o = { IsValid = function() return true end, GetFullName = function() return fullName end,
        GetClass = function() return class end }
    for k, v in pairs(props.values) do o[k] = v end
    return o
end

test("coop_soundprobe writes the sound notifies with their properties and the montages Eve runs", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    Builder.step({ solo }, 3)
    local cue = fakeObject("SoundCue /Game/Sound/PC/SC_Eve_Swing.SC_Eve_Swing", "SoundCue", { order = {}, values = {} })
    local swing = fakeObject("SBAnimNotify_CharSESound /Game/Anim/AM_Attack.AM_Attack:SBAnimNotify_CharSESound_0",
        "SBAnimNotify_CharSESound", { order = { "Sound", "VolumeMultiplier", "bFollow" },
            values = { Sound = cue, VolumeMultiplier = 1.5, bFollow = true } })
    solo.loaded = { SBAnimNotify_CharSESound = { swing } }
    eq(solo:command("coop_soundprobe 2"), "usage: coop_soundprobe [seconds 5-300]")
    local reply = solo:command("coop_soundprobe 5")
    truthy(reply:find("sound probe on for 5 s", 1, true), reply)
    eq(solo:command("coop_soundprobe 5"), "the sound probe is already running")
    -- Eve attacks: a montage with a sound notify
    local montage = { IsValid = function() return true end,
        GetFullName = function() return "AnimMontage /Game/Anim/AM_Attack.AM_Attack" end,
        Notifies = { { NotifyName = Fake.FName("Swing"), Notify = swing, LinkValue = 0.3 } } }
    local anim = solo.parts.body.anim
    anim.GetCurrentActiveMontage = function() return montage end
    anim.Montage_GetPosition = function() return 0.1 end
    Builder.step({ solo }, 10)
    anim.GetCurrentActiveMontage = function() return Fake.invalid end
    Builder.step({ solo }, 400) -- past 5 s
    local file
    for path, data in pairs(solo.files) do
        if path:match("soundprobe%.txt$") then file = data end
    end
    truthy(file, "soundprobe.txt written")
    truthy(file:find("SBAnimNotify_CharSESound: 1 loaded", 1, true), file)
    truthy(file:find("Sound = SoundCue /Game/Sound/PC/SC_Eve_Swing.SC_Eve_Swing", 1, true), file)
    truthy(file:find("VolumeMultiplier = 1.5", 1, true), file)
    truthy(file:find("/Game/Anim/AM_Attack.AM_Attack at 0.1", 1, true), file)
    truthy(file:find("NotifyName=\"Swing\"", 1, true) or file:find("NotifyName=Swing", 1, true), file)
    truthy(file:find("LinkValue=0.3", 1, true), file)
    truthy(file:find("done: 1 montage(s) seen", 1, true), file)
    eq(solo:said("sound probe done: Mods/SBCoop/soundprobe.txt (1 montage(s) seen); send it over"), 1, solo:consoleText())
    anim.GetCurrentActiveMontage, anim.Montage_GetPosition = nil, nil
end)

-- review wf_67b98c6b-ac9 (1.2.22): the fixes, each with the case that showed it.
test("landing on real ground far below the spot ends the landing: a ledge drop is not a fall through the world", function()
    local a, b = setup()
    connectBoth(a, b)
    placeAt(a, 100, 200)
    placeAt(b, 3000, 200)
    Builder.step({ a, b }, 10)
    a:command("tp 1")
    local moves = a.character.CharacterMovement
    Builder.step({ a, b }, 100) -- held, then let go
    a.character.location = { X = 2920, Y = 200, Z = 140 - 2000 } -- 20 m down, still falling: not through yet...
    moves.mode = 1 -- ...she lands on the ground down there
    Builder.step({ a, b }, 2)
    falsy(a.app.teleport:landing(), "landed: the watch ends")
    eq(a:said("tp: no ground"), 0, a:consoleText())
    eq(a:said("did not load"), 0)
    eq(a.character.location.Z, 140 - 2000, "left where she landed")
    eq(a.app.teleport:historySize(), 1, "the jump stays in the history")
end)

test("a tp back whose spot does not load puts the spot back in the history and you where you typed it", function()
    local a, b = setup()
    connectBoth(a, b)
    placeAt(a, 100, 200)
    placeAt(b, 3000, 200)
    Builder.step({ a, b }, 10)
    local moves = a.character.CharacterMovement
    a:command("tp 1")
    Builder.step({ a, b }, 100)
    moves.mode = 1 -- landed next to B
    Builder.step({ a, b }, 2)
    a:command("tp back")
    eq(a.app.teleport:historySize(), 0)
    for _ = 1, 3 do -- the old spot's ground never loads
        Builder.step({ a, b }, 100)
        a.character.location = { X = 100, Y = 200, Z = -3000 }
        Builder.step({ a, b }, 2)
    end
    eq(a:said("tp: the ground there did not load: you are back where you jumped from"), 1, a:consoleText())
    near(a.character.location, 2920, 200, 140, "back next to B, where tp back was typed")
    eq(a.app.teleport:historySize(), 1, "the spot is back in the history: tp back can try it again")
end)

test("typing tp again while waiting starts the 15-minute wait over", function()
    local a, b = setup("F02", "E04")
    connectBoth(a, b)
    Builder.step({ a, b }, 10)
    a:command("tp 1")
    local pending = a.app.teleport._pending
    pending.since = pending.since - 14 * 60000 -- waited 14 minutes
    a:command("tp 1")
    Builder.step({ a, b }, 10)
    truthy(a.app.teleport:waiting(), "still waiting")
    truthy(FakeNet.clock - a.app.teleport._pending.since < 1000, "the wait started over")
end)

test("the sound probe dumps a notify state's properties and says when its file was cut", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    Builder.step({ solo }, 3)
    local state = fakeObject("SBAnimNotifyState_PlaySound /Game/Anim/AM_Run.AM_Run:SBAnimNotifyState_PlaySound_1",
        "SBAnimNotifyState_PlaySound", { order = { "Sound" }, values = { Sound = 7 } })
    local montage = { IsValid = function() return true end,
        GetFullName = function() return "AnimMontage /Game/Anim/AM_Run.AM_Run" end,
        Notifies = { { NotifyName = Fake.FName("Loop"), Notify = Fake.invalid, NotifyStateClass = state } } }
    local anim = solo.parts.body.anim
    anim.GetCurrentActiveMontage = function() return montage end
    anim.Montage_GetPosition = function() return 0 end
    solo:command("coop_soundprobe 5")
    Builder.step({ solo }, 400)
    local file
    for path, data in pairs(solo.files) do if path:match("soundprobe%.txt$") then file = data end end
    truthy(file and file:find("SBAnimNotifyState_PlaySound /Game/Anim/AM_Run.AM_Run:SBAnimNotifyState_PlaySound_1", 1, true),
        tostring(file))
    truthy(file:find("Sound = 7", 1, true), file)

    local SoundProbe = require("SoundProbe")
    local cap = SoundProbe.MAX_LINES
    SoundProbe.MAX_LINES = 5
    solo:command("coop_soundprobe 5")
    Builder.step({ solo }, 400)
    SoundProbe.MAX_LINES = cap
    for path, data in pairs(solo.files) do if path:match("soundprobe%.txt$") then file = data end end
    truthy(file:find("... truncated here (5 lines)", 1, true), file)
    truthy(file:find("done: 1 montage(s) seen (the file was cut at its line cap)", 1, true), file)
    anim.GetCurrentActiveMontage, anim.Montage_GetPosition = nil, nil
end)

-- 1.2.23: a friend's parts hiding and showing (a Bayonetta-outfit dodge hides all of Eve for a moment) rebuilt their copy
-- each time (108 builds in an evening, up to 3 in 4 s: frame drops). Tracks stay put now, and a rebuild waits.
local function setVisible(client, on)
    for _, c in ipairs(client.character.components) do c.visible = on end
end

test("parts hiding and showing again keep the copy: no rebuild, the tracks stay put", function()
    local a, b = setup()
    connectBoth(a, b)
    Builder.step({ a, b }, 30)
    local peer = b.app.remotes._peers[1]
    eq(peer.builds, 1, "built once")
    local tracks = {}
    for t, tr in pairs(peer.doc.tracks) do tracks[t] = tr.mesh end
    for _ = 1, 6 do -- a dodge: everything hidden for a moment, then shown, again and again
        setVisible(a, false)
        Builder.step({ a, b }, 20)
        setVisible(a, true)
        Builder.step({ a, b }, 20)
    end
    eq(peer.builds, 1, "never rebuilt")
    for t, tr in pairs(peer.doc.tracks) do eq(tr.mesh, tracks[t], "track " .. t .. " kept its part") end
    truthy(b:logText():find("Eve%d+: copy built in %d+ ms %(1 build%(s%) so far%)") or
        b:logText():find(": copy built in ", 1, true), "the build time is logged")
end)

test("a copy is rebuilt for a new shape only once it has held a second, and at most every 3 s", function()
    -- An older SBCoop reshuffled its tracks at every flicker: two shapes, back and forth. Replayed into B directly.
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local a = Builder.client("A", relays, "F02", { config = { MaxTracks = 2 } })
    local b = Builder.client("B", relays, "F02")
    local other = Fake.component("SkeletalMeshComponent", a.character, { anim = a.parts.hair.anim,
        world = a.parts.body.world, attachParent = a.parts.body })
    other:SetSkeletalMesh(Fake.assets[Builder.SWORD], true)
    table.insert(a.character.components, other)
    connectBoth(a, b)
    Builder.step({ a, b }, 30)
    local peer = b.app.remotes._peers[1]
    eq(peer.builds, 1)
    local shapeA = a.app.broadcast._blob
    a.parts.hair.visible = false -- the hair's track goes to the part that shows: another shape
    Builder.step({ a }, 50) -- the look is checked every 0.75 s (1.2.26; was 0.25 s)
    local shapeB = a.app.broadcast._blob
    truthy(shapeB ~= shapeA, "two shapes")
    for _ = 1, 5 do -- flickers faster than a second
        b.app.remotes:onAppearance(1, shapeB)
        Builder.step({ a, b }, 20)
        b.app.remotes:onAppearance(1, shapeA)
        Builder.step({ a, b }, 20)
    end
    eq(peer.builds, 1, "flicker absorbed: the copy kept its shape")
    b.app.remotes:onAppearance(1, shapeB) -- now it holds
    Builder.step({ a, b }, 100)
    eq(peer.builds, 2, "rebuilt once the new shape held")
    b.app.remotes:onAppearance(1, shapeA)
    Builder.step({ a, b }, 80) -- held over a second, but within 3 s of the last build
    eq(peer.builds, 2, "not again within 3 s")
    Builder.step({ a, b }, 150)
    eq(peer.builds, 3, "after 3 s it may")
end)

-- 1.2.24: resting in a chair is not a cutscene; a seat shared is hidden while you sit; off-screen copies are hidden.
local CHAIR = "/Game/GameDesign/Level/ZoneEnv/Env_Camp_Chair.Env_Camp_Chair_C"
local function sitDown(client, classPath)
    local class = { IsValid = function() return true end,
        GetFullName = function() return "BlueprintGeneratedClass " .. classPath end }
    local chair = { IsValid = function() return true end, GetClass = function() return class end }
    client.character.IsRunningInteraction = function() return true end
    client.character.InteractionPointComponent = { IsValid = function() return true end, GetOwner = function() return chair end }
    client.character.AttachedToLevelSequenceRefCount = 1 -- the game plays the sit as a level sequence
    client.character.PlayableWhenLevelSequenceRefCount = 0
end
local function standUp(client)
    client.character.IsRunningInteraction = function() return false end
    client.character.InteractionPointComponent = nil
    client.character.AttachedToLevelSequenceRefCount = 0
end
local function viewTarget(client, target)
    client.controller.GetViewTarget = function() return target end
end

test("resting in a chair is not a cutscene: the others stay shown, unless the camera leaves you", function()
    local a, b = setup()
    connectBoth(a, b)
    placeAt(a, 100, 200)
    placeAt(b, 1000, 200) -- B is elsewhere, not in A's seat
    Builder.step({ a, b }, 20)
    local onA, onB = puppetActor(a, 2), puppetActor(b, 1)
    sitDown(a, CHAIR)
    viewTarget(a, a.character)
    Builder.step({ a, b }, 40)
    falsy(a:logText():find("tick failed", 1, true), "the tick runs while seated")
    falsy(onA.hidden, "A still sees B while resting")
    falsy(onB.hidden, "and B sees A sitting")
    falsy(a.app.cutscene:active())
    truthy(a.app.cutscene:seated())
    local said = a:command("coop_cutscene")
    truthy(said:find("seated in a chair -> resting", 1, true), said)
    -- a real cutscene plays while A sits: the camera leaves A's character
    viewTarget(a, { IsValid = function() return true end, GetAddress = function() return 123456 end })
    Builder.step({ a, b }, 30)
    eq(onA.hidden, true, "a cutscene in the chair hides the others")
    viewTarget(a, a.character)
    standUp(a)
    Builder.step({ a, b }, 60)
    falsy(onA.hidden, "over")
    -- a chair of type 3 counts too; something else A interacts with does not
    sitDown(a, "/Game/GameDesign/Level/ZoneEnv/Env_Chair_03.Env_Chair_03_C")
    Builder.step({ a, b }, 30)
    falsy(onA.hidden)
    sitDown(a, "/Game/GameDesign/Level/ZoneEnv/Env_Ladder.Env_Ladder_C")
    Builder.step({ a, b }, 30)
    eq(onA.hidden, true, "another interaction's sequence is a cutscene as before")
end)

test("sitting where another player sits hides them for you until they have left the seat 2 s", function()
    local a, b = setup()
    connectBoth(a, b)
    placeAt(a, 100, 200)
    placeAt(b, 130, 210) -- B sits in the same chair
    Builder.step({ a, b }, 20)
    local copyOfB = puppetActor(a, 2)
    falsy(copyOfB.hidden, "A standing: B shown")
    sitDown(b, CHAIR) -- B sits; its poses say so (1.2.24)
    viewTarget(b, b.character)
    Builder.step({ a, b }, 10)
    falsy(copyOfB.hidden, "B seated, A standing next to it: shown")
    sitDown(a, CHAIR)
    viewTarget(a, a.character)
    Builder.step({ a, b }, 10)
    local pb = a.app.remotes._peers[2]
    eq(copyOfB.hidden, true, "A sits in B's seat: B hidden for A (shared=" .. tostring(pb.seatShared) .. ")")
    eq(puppetActor(b, 1).hidden, true, "and A for B: both sit in the one seat")
    standUp(b) -- B gets up (still next to the chair: standing is not sharing the seat)
    Builder.step({ a, b }, 60) -- 1 s
    eq(copyOfB.hidden, true, "still hidden within the cooldown")
    Builder.step({ a, b }, 80) -- past 2 s
    falsy(copyOfB.hidden, "shown again 2 s after leaving the seat")
    standUp(a)
end)

test("a copy off your screen is hidden and not posed, and shown again before it enters the picture", function()
    local a, b = setup()
    connectBoth(a, b)
    placeAt(a, 0, 0)
    placeAt(b, 2000, 0) -- 20 m ahead of A's camera
    Builder.step({ a, b }, 20)
    local camera = { yaw = 0 }
    a.controller.PlayerCameraManager = { IsValid = function() return true end,
        GetCameraLocation = function() return { X = 0, Y = 0, Z = 150 } end,
        GetCameraRotation = function() return { Pitch = 0, Yaw = camera.yaw, Roll = 0 } end,
        GetFOVAngle = function() return 90 end }
    local copy = puppetActor(a, 2)
    Builder.step({ a, b }, 5)
    falsy(copy.hidden, "in front: shown")
    camera.yaw = 180 -- A turns around
    Builder.step({ a, b }, 5)
    falsy(copy.hidden, "1.2.26: a quick look away does not hide it (each hide and show is a hitch)")
    camera.yaw = 0
    Builder.step({ a, b }, 5)
    camera.yaw = 180
    Builder.step({ a, b }, 40)
    falsy(copy.hidden, "the time off screen starts over when it was seen again")
    Builder.step({ a, b }, 30) -- over 1 s off screen
    eq(copy.hidden, true, "behind A for a second: hidden")
    local moves, posed = copy.moves or 0, #(a.api.delays or {})
    placeAt(b, 2000, 300)
    Builder.step({ a, b }, 20)
    truthy((copy.moves or 0) > moves, "a hidden copy still follows B (its sounds come from where B is)")
    eq(#(a.api.delays or {}), posed, "but is not posed while off screen")
    -- A turns back: at yaw 50 B is 50 degrees off centre, the screen's edge is at 45 and its 10% margin at 49.5 (plus
    -- B's own size): shown before B enters the picture; at yaw 70 still hidden
    camera.yaw = 70
    Builder.step({ a, b }, 2)
    eq(copy.hidden, true, "outside the margin")
    camera.yaw = 50
    Builder.step({ a, b }, 2)
    falsy(copy.hidden, "within the margin: shown before it enters the picture")
    truthy(#(a.api.delays or {}) > posed, "and posed again")
    camera.yaw = 53 -- a little further out again: no flicker (hidden only past twice the margin)
    Builder.step({ a, b }, 2)
    falsy(copy.hidden, "no flicker at the edge")
    placeAt(b, 300, 0) -- close by: always shown, whatever the camera
    camera.yaw = 180
    Builder.step({ a, b }, 20)
    falsy(copy.hidden, "within 4 m: shown")
    a.controller.PlayerCameraManager = nil
end)

-- 1.2.24: sound sharing. The tap (faked: api.soundQueue) notes the sounds the game starts on A; B plays them on A's copy.
local STEP = "/Game/Sound/FootSteps/PC/PC_Foot_Heel/Heel_Step_Walk_01.Heel_Step_Walk_01"
local ATTEN = "/Game/Sound/SoundAsset/Attenuation/ATT_Footstep.ATT_Footstep"
local DIALOGUE = "/Game/Sound/Voice/Dialogue/Story_Eve_0101.Story_Eve_0101"

local function soundSetup()
    local a, b = setup()
    local step, atten, talk = Fake.sound(STEP), Fake.attenuation(ATTEN), Fake.sound(DIALOGUE)
    a.loaded = { SoundCue = { step, talk }, SoundAttenuation = { atten } }
    Fake.nameIndices = { ["FX_Foot_L"] = 77, ["Bip001-Head"] = 78 }
    Fake.soundsPlayed = {}
    connectBoth(a, b)
    placeAt(a, 100, 200)
    placeAt(b, 600, 200)
    Builder.step({ a, b }, 20)
    return a, b, step, atten, talk
end

local function tapped(a, sound, atten, parent, socket, volume)
    a.api.soundQueue = a.api.soundQueue .. string.format("%d:%d:0:%d:%d:%d:0:%.2f:1.00;", sound:GetAddress(),
        atten and atten:GetAddress() or 0, a.character:GetAddress(), parent:GetAddress(), socket, volume or 1)
end

test("a sound the game starts on A plays on A's copy on B's screen, on the same part and bone, with its falloff", function()
    local a, b, step, atten = soundSetup()
    eq(a.api.soundInstalledWith, 4242, "the tap installed with the default AudioComponent's address")
    truthy(a.api.soundMine and a.api.soundMine:find(tostring(a.character:GetAddress()), 1, true), "A's addresses given")
    tapped(a, step, atten, a.parts.body, 77, 0.8)
    Builder.step({ a, b }, 3)
    eq(#Fake.soundsPlayed, 1, "played once")
    local played = Fake.soundsPlayed[1]
    eq(played.sound, step)
    eq(played.attenuation, Fake.assets[ATTEN], "with the same attenuation: it fades with distance")
    eq(played.socket, "FX_Foot_L", "on the same bone")
    truthy(math.abs(played.volume - 0.8) < 0.01)
    local copy = Builder.puppetOf(b, 1)
    eq(played.target, copy:partFor(1), "on the copy's body")
    local said = table.concat(b.app.sounds:describe(), " | ")
    truthy(said:find("received 1, played 1, failed 0", 1, true), said)
end)

test("dialogue and sounds in a cutscene are never sent; the mirror hears your sounds", function()
    local a, b, step, atten, talk = soundSetup()
    tapped(a, talk, nil, a.parts.body, 78, 1) -- story dialogue: not one of Eve's move folders
    Builder.step({ a, b }, 3)
    eq(#Fake.soundsPlayed, 0, "dialogue is not shared")
    a.character.AttachedToLevelSequenceRefCount = 1 -- a cutscene
    a.character.PlayableWhenLevelSequenceRefCount = 0
    Builder.step({ a, b }, 3)
    tapped(a, step, atten, a.parts.body, 77, 1)
    Builder.step({ a, b }, 3)
    eq(#Fake.soundsPlayed, 0, "nothing of a cutscene leaves")
    a.character.AttachedToLevelSequenceRefCount = 0
    Builder.step({ a, b }, 60)
    a:command("coop_mirror")
    Builder.step({ a, b }, 30)
    Fake.soundsPlayed = {}
    tapped(a, step, atten, a.parts.body, 77, 1)
    Builder.step({ a, b }, 3)
    eq(#Fake.soundsPlayed, 2, "B's copy of A, and A's own mirror")
    local dump = table.concat(a.app.sounds:describe(), " | ")
    truthy(dump:find("sound sharing: on (on)", 1, true), dump)
    truthy(dump:find("not shared, e.g.: " .. DIALOGUE, 1, true), dump)
    Fake.nameIndices = {}
end)

-- review wf_387d20ee-835 (1.2.24): no sounds in your own cutscene; a peer's socket text is never added to the name table.
test("in your own cutscene nobody else is heard, and a peer's socket name is only looked up", function()
    local a, b, step, atten = soundSetup()
    b.character.AttachedToLevelSequenceRefCount = 1 -- B is in a cutscene
    b.character.PlayableWhenLevelSequenceRefCount = 0
    Builder.step({ a, b }, 5)
    tapped(a, step, atten, a.parts.body, 77, 1)
    Builder.step({ a, b }, 3)
    eq(#Fake.soundsPlayed, 0, "B hears nothing in its cutscene")
    b.character.AttachedToLevelSequenceRefCount = 0
    Builder.step({ a, b }, 60)
    local adds = Fake.fnameAdds
    b.app.sounds:onSound(1, STEP .. ",Socket_From_A_Peer_" .. "123,1,1,-,1", FakeNet.clock)
    eq(Fake.fnameAdds, adds, "the peer's socket text is looked up, not added")
    truthy(Fake.findLog["Socket_From_A_Peer_123"], "looked up with FNAME_Find")
    eq(#Fake.soundsPlayed, 1, "and the sound still plays")
    Fake.nameIndices = {}
end)

-- 1.2.26: the hub (a dedicated relay everyone reaches with coop_hub) and private rooms on it.
local function hubWorld()
    Builder.defineAssets()
    local hub = FakeNet.relay()
    hub.rooms = true
    local relays = { ["10.0.0.9"] = hub }
    local config = { HubAddress = "10.0.0.9:25560" }
    local a = Builder.client("A", relays, "F02", { config = config })
    local b = Builder.client("B", relays, "F02", { config = config })
    local c = Builder.client("C", relays, "F02", { config = config })
    return a, b, c
end

test("coop_hub joins the hub's public room; coop_join hub and connect hub do the same", function()
    local a, b, c = hubWorld()
    eq(a:command("coop_hub"), "joining the hub (its public room)...")
    truthy(b:command("coop_join hub"):find("joining the hub", 1, true))
    truthy(c:command("connect hub"):find("joining the hub", 1, true))
    Builder.step({ a, b, c }, 30)
    truthy(Builder.puppetOf(a, 2) and Builder.puppetOf(a, 3), "everyone in the public room sees everyone")
    local solo = Builder.client("Solo", {}, "F02", { config = { HubAddress = "" } })
    truthy(solo:command("coop_hub"):find("hub's address is not set", 1, true), "a build without a hub says so")
end)

test("coop_room new makes a private room: only those who join it see each other", function()
    local a, b, c = hubWorld()
    for _, x in ipairs({ a, b, c }) do x:command("coop_hub") end
    Builder.step({ a, b, c }, 30)
    local reply = a:command("coop_room new")
    local code = reply:match("your room: (sbr%-%x+)")
    truthy(code, reply)
    truthy(reply:find("copied: coop_room join " .. code, 1, true), reply)
    eq(a.api.copies[#a.api.copies], "coop_room join " .. code, "the friends' command is on the clipboard")
    b:command("coop_room join " .. code)
    Builder.step({ a, b, c }, 30)
    truthy(a:said("you are in room " .. code), a:consoleText())
    truthy(Builder.puppetOf(a, 2), "A sees B in the room")
    falsy(Builder.puppetOf(a, 3), "not C, in the public room")
    falsy(Builder.puppetOf(c, 1), "and C no longer sees A")
    truthy(a:command("coop_room"):find("you are in room " .. code, 1, true))
    a:command("coop_room leave")
    Builder.step({ a, b, c }, 30)
    truthy(Builder.puppetOf(a, 3), "back in the public room: C again")
    eq(a:command("coop_room join bad!code"), "a room code is letters, digits, - and _ (at most 64)")
end)

test("a room is joined again after a reconnect, and an in-game host says it has no rooms", function()
    local a, b = hubWorld()
    a:command("coop_hub")
    b:command("coop_hub")
    Builder.step({ a, b }, 30)
    local code = a:command("coop_room new"):match("(sbr%-%x+)")
    b:command("coop_room join " .. code)
    Builder.step({ a, b }, 30)
    a.api.kick() -- dropped by the network: reconnects by itself
    Builder.step({ a, b }, 200)
    truthy(Builder.puppetOf(b, a.app.connection:id()), "B sees A again, in the room: " .. a:consoleText())
    -- a relay without rooms (an in-game host's): asked for one, it says nothing; the player is told after 3 s
    local x, y = setup()
    connectBoth(x, y)
    x:command("coop_room join abc")
    Builder.step({ x, y }, 220)
    eq(x:said("has no rooms (an in-game host)"), 1, x:consoleText())
end)

-- 1.2.26: drawing or sheathing the sword (its socket changes) moves the sword on the copy; the copy is not rebuilt (it
-- was every few seconds in combat: a hitch each time, the combat stutter the operator saw).
test("a part moving to another socket is moved on the copy, never a rebuild", function()
    local a, b = setup()
    a.parts.sword.visible = true -- drawn
    connectBoth(a, b)
    Builder.step({ a, b }, 30)
    local peer = b.app.remotes._peers[1]
    local builds = peer.builds
    local function swordOn(socket)
        for _, c in ipairs(Builder.puppetOf(b, 1)._actor.components) do
            local mesh = c.SkeletalMesh
            if mesh and mesh._path == Builder.SWORD and c.socket == socket then return true end
        end
        return false
    end
    for round = 1, 3 do -- ends sheathed: not where the copy was built (review wf_ebd957df-5d3)
        a.parts.sword.socket = round % 2 == 1 and "ear_l" or "weapon_r" -- sheathed on the back, drawn again
        a.app.broadcast:refreshLook()
        Builder.step({ a, b }, 260) -- held 4 s each time: long past the rebuild wait of 1.2.23
        truthy(swordOn(a.parts.sword.socket), "round " .. round .. ": the sword (or its skeleton) on " .. a.parts.sword.socket)
    end
    eq(peer.builds, builds, "never rebuilt for a socket change")
end)

test("a part turned on the same socket is turned on the copy too", function()
    local a, b = setup()
    a.parts.sword.visible = true
    connectBoth(a, b)
    Builder.step({ a, b }, 30)
    local puppet = Builder.puppetOf(b, 1)
    local doc = Appearance.decode(Appearance.encode(puppet._doc))
    local index
    for i, c in ipairs(doc.components) do if c.mesh == Builder.SWORD then index = i end end
    truthy(index, "the sword is a part")
    doc.components[index].rotation = { Pitch = 0, Yaw = 90, Roll = 0 }
    truthy(puppet:update(doc), "an update, not a rebuild")
    local turned = false
    for _, c in ipairs(puppet._actor.components) do
        local mesh = c.SkeletalMesh
        if mesh and mesh._path == Builder.SWORD and c.relRotation and math.abs((c.relRotation.Yaw or 0) - 90) < 0.01 then
            turned = true
        end
    end
    truthy(turned, "the sword (or its skeleton) is turned 90 degrees")
end)

test("coop_hub while connected, or leaving right after asking for a room, gives no false notice", function()
    local a, b = hubWorld()
    a:command("coop_hub")
    b:command("coop_hub")
    Builder.step({ a, b }, 30)
    a:command("coop_room new")
    Builder.step({ a, b }, 30)
    a:command("coop_hub") -- back to the hub's public room, from a private one: a new link
    Builder.step({ a, b }, 250)
    eq(a:said("has no rooms (an in-game host)"), 0, a:consoleText())
    local x, y = setup()
    connectBoth(x, y)
    x:command("coop_room join abc")
    x:command("coop_disconnect") -- before the 3 s are up
    Builder.step({ x, y }, 250)
    eq(x:said("has no rooms (an in-game host)"), 0, x:consoleText())
    falsy(x:logText():find("attempt to index", 1, true), x:logText())
end)


-- 1.2.26 (stutter audit wis235za0): finding a sound's path built the full name of every loaded sound in one frame
-- (thousands of GetFullName calls in combat); now only the sounds asked for get one.
test("finding a shared sound's path builds the full name of that sound only, not of every loaded one", function()
    local a, b, step, atten = soundSetup()
    local named = 0
    for i = 1, 200 do
        local other = Fake.sound("/Game/Sound/Other/S_" .. i .. ".S_" .. i)
        other.GetFullName = function() named = named + 1 return "SoundCue /Game/Sound/Other/S_" .. i .. ".S_" .. i end
        table.insert(a.loaded.SoundCue, other)
    end
    tapped(a, step, atten, a.parts.body, 77, 1)
    Builder.step({ a, b }, 3)
    eq(#Fake.soundsPlayed, 1, "played")
    eq(named, 0, "no other sound's name was built")
    tapped(a, step, atten, a.parts.body, 77, 1) -- known now: no walk at all
    local walks = a.findAllOf.SoundCue
    Builder.step({ a, b }, 3)
    eq(a.findAllOf.SoundCue, walks, "a known sound is not looked for again")
    eq(#Fake.soundsPlayed, 2)
end)

-- 1.2.27: enemy streaming's switch, toggle key and ranges (saved), and coop_enemyprobe (reads only).
test("coop_enemykey binds a key that toggles enemy streaming; a wrong key says so; all of it survives a restart", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    Builder.step({ solo }, 3)
    truthy(solo:command("coop_enemies"):find("enemy streaming: off", 1, true), "off by default")
    eq(solo:command("coop_enemykey num_5"), "successfully bound NUM_FIVE: it toggles enemy streaming (saved)")
    truthy(solo:command("coop_enemykey banana"):find("failed: no key called banana", 1, true))
    eq(solo:command("coop_enemykey numpad5"), "successfully bound NUM_FIVE: it toggles enemy streaming (saved)")
    eq(#solo.keybinds[0x65], 1, "a key is registered with UE4SS once, however often it is bound")
    -- review wf_c9a00376-140: every bindable key is registered at load, never later (UE4SS's key list has no lock)
    local function registered()
        local n = 0
        for _, fns in pairs(solo.keybinds) do n = n + #fns end
        return n
    end
    eq(registered(), 26, "F1-F9, F11, F12, the numpad's 10, PAGE_UP, PAGE_DOWN, HOME, END, INSERT, at load")
    truthy(solo:command("coop_enemykey k"):find("failed: K cannot be bound", 1, true), "a letter is typed in the console")
    truthy(solo:command("coop_enemykey 5"):find("failed: FIVE cannot be bound", 1, true), "so is a top-row digit")
    falsy(solo.keybinds[0x79], "F10 (it opens the console) is not bindable")
    solo:press(0x65) -- UE4SS's thread: only noted; the next tick acts on it
    eq(solo:said("enemy streaming on"), 0, "nothing done on UE4SS's thread")
    Builder.step({ solo }, 2)
    eq(solo:said("enemy streaming on"), 1, solo:consoleText())
    truthy(solo:command("coop_enemies"):find("enemy streaming: on", 1, true))
    eq(solo:command("coop_enemykey f7"), "successfully bound F7: it toggles enemy streaming (saved)")
    solo:press(0x65) -- the old key no longer counts (UE4SS cannot unregister it)
    Builder.step({ solo }, 2)
    eq(solo:said("enemy streaming off"), 0, "the old key does nothing")
    eq(solo:command("coop_enemyrange friend 35"), "friend range: 35 m (saved)")
    eq(solo:command("coop_enemyrange enemy 500"), "a range is 1 to 200 metres")
    eq(solo:command("coop_enemyrange far 5"), "usage: coop_enemyrange friend|enemy <metres>")
    -- a restart: the same settings.txt
    local again = Builder.client("Solo", {}, "F02", { files = solo.files })
    Builder.step({ again }, 3)
    local said = again:command("coop_enemies")
    truthy(said:find("enemy streaming: on", 1, true), said)
    truthy(said:find("toggle key: F7", 1, true), said)
    truthy(said:find("within 35 m of you, for their enemies within 20 m of them", 1, true), said)
    again:press(0x76)
    Builder.step({ again }, 2)
    eq(again:said("enemy streaming off"), 1, "the saved key is bound again at launch: " .. again:consoleText())
    eq(again:command("coop_enemykey none"), "the enemy streaming key is unbound")
    again:press(0x76)
    Builder.step({ again }, 2)
    eq(again:said("enemy streaming on"), 0, "unbound: nothing")
    local before = 0
    for _, fns in pairs(again.keybinds) do before = before + #fns end
    eq(again:command("coop_enemykey num_0"), "successfully bound NUM_ZERO: it toggles enemy streaming (saved)")
    truthy(again.keybinds[0x60], "numpad 0 by its own code (UE4SS 3.0.1's Key.NUM_ZERO is numpad 9's)")
    local after = 0
    for _, fns in pairs(again.keybinds) do after = after + #fns end
    eq(after, before, "binding from the console registers nothing with UE4SS")
    again:press(0x60)
    Builder.step({ again }, 2)
    eq(again:said("enemy streaming on"), 1, "numpad 0 toggles it")
end)

local function reflectedClass(name, parent, fns, props)
    return { IsValid = function() return true end, GetFName = function() return Fake.FName(name) end,
        GetSuperStruct = function() return parent or Fake.invalid end,
        ForEachFunction = function(_, fn)
            for _, n in ipairs(fns) do fn({ GetFName = function() return Fake.FName(n) end }) end
        end,
        ForEachProperty = function(_, fn)
            for _, n in ipairs(props) do fn({ GetFName = function() return Fake.FName(n) end }) end
        end }
end

test("coop_enemyprobe writes the classes, battle and target fields and their values of the characters near you", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    placeAt(solo, 0, 0)
    Builder.step({ solo }, 3)
    local base = reflectedClass("SBCharacter", reflectedClass("Character", nil, {}, {}),
        { "IsBattle", "GetLockOnTargetCharacter", "GetController", "GetSBSkeletalMeshComponent" },
        { "bBattleState", "LockOnCharacter", "Mesh" })
    local aiClass = reflectedClass("SBAIController", nil, { "GetFocusActor", "K2_ClearFocus" }, {})
    local controller = { IsValid = function() return true end, GetFName = function() return Fake.FName("SBAIController_7") end,
        GetClass = function() return aiClass end, GetFocusActor = function() return solo.character end }
    local enemy = { IsValid = function() return true end, GetAddress = function() return 0x7777 end,
        GetFName = function() return Fake.FName("BP_Monster_C_3") end,
        GetClass = function() return reflectedClass("BP_Monster_C", base, {}, {}) end,
        K2_GetActorLocation = function() return { X = 1000, Y = 0, Z = 140 } end,
        IsBattle = function() return true end, bBattleState = true,
        GetController = function() return controller end, K2_GetComponentsByClass = function() return {} end }
    local far = { IsValid = function() return true end, GetAddress = function() return 0x8888 end,
        GetFName = function() return Fake.FName("BP_Far_C_1") end, GetClass = function() return base end,
        K2_GetActorLocation = function() return { X = 9000, Y = 0, Z = 140 } end }
    rawset(solo.character, "GetClass", function() return reflectedClass("CH_P_EVE_01_Blueprint_C", base, {}, {}) end)
    rawset(solo.character, "IsBattle", function() return true end)
    rawset(solo.character, "GetLockOnTargetCharacter", function() return enemy end)
    rawset(solo.character, "GetController", function() return solo.controller end)
    solo.loaded = { Character = { solo.character, enemy, far } }
    eq(solo:command("coop_enemyprobe 1"), "usage: coop_enemyprobe [seconds 5-300]")
    truthy(solo:command("coop_enemyprobe 5"):find("enemy probe on for 5 s", 1, true))
    eq(solo:command("coop_enemyprobe 5"), "the enemy probe is already running")
    Builder.step({ solo }, 330) -- past 5 s
    local file
    for path, data in pairs(solo.files) do if path:match("enemyprobe%.txt$") then file = data end end
    truthy(file, "enemyprobe.txt written")
    truthy(file:find("-- class BP_Monster_C (your lock-on target): BP_Monster_C < SBCharacter < Character", 1, true), file)
    truthy(file:find("fn   SBCharacter:IsBattle", 1, true), file)
    truthy(file:find("prop SBCharacter:LockOnCharacter", 1, true), file)
    falsy(file:find("GetSBSkeletalMeshComponent", 1, true), "only the fields that may tell battle, target or death")
    truthy(file:find("fn   SBAIController:GetFocusActor", 1, true), "its controller too: " .. file)
    truthy(file:find("lock-on target BP_Monster_C BP_Monster_C_3 at 10.0 m", 1, true), file)
    truthy(file:find("1 character(s) within 30 m", 1, true), "the far one is left out: " .. file)
    truthy(file:find("BP_Monster_C BP_Monster_C_3 at 10.0 m: IsBattle=true", 1, true), file)
    truthy(file:find("bBattleState=true LockOnCharacter=nil controller focus=CH_P_EVE_01_Blueprint_C", 1, true), file)
    eq(solo:said("enemy probe done: Mods/SBCoop/enemyprobe.txt"), 1, solo:consoleText())
end)

-- ---- 1.3.0: enemy streaming, end to end -------------------------------------------------------------------------
-- The relay's enemy rules (spec 1.3.0 section 1, as relay/sbcoop_relay.py and RelayRules apply them; the shared fake
-- relay has none): B kept per member; N, O and Z forwarded as <kind>|<sender>|... to the members of the sender's level
-- (and room) whose B is on; D|<0|1>|<largest enemyM> to each member, on change only, recomputed at B, L and a leave.
local function withEnemyRules(relay)
    relay.enemyFrames = {}
    local function demand(self)
        for _, c in pairs(self.clients) do
            if c.name then
                local on, m = false, 0
                for _, o in ipairs(self:_sameLevel(c)) do
                    if o.interest and o.interest.on then on, m = true, math.max(m, o.interest.enemyM) end
                end
                local text = on and ("D|1|" .. m) or "D|0|0"
                if text ~= (c.demand or "D|0|0") then
                    c.demand = text
                    c.inbox[#c.inbox + 1] = text
                end
            end
        end
    end
    local receive, leave = relay.receive, relay.leave
    function relay:receive(c, text)
        local kind, rest = text:sub(1, 1), text:sub(3)
        if c.name and kind == "B" then
            local on, friendM, enemyM = rest:match("^([01])|(%d+)|(%d+)$")
            if on then c.interest = { on = on == "1", friendM = tonumber(friendM), enemyM = tonumber(enemyM) } end
            return demand(self)
        end
        if c.name and (kind == "N" or kind == "O" or kind == "Z") then
            self.enemyFrames[#self.enemyFrames + 1] = kind
            for _, o in ipairs(self:_sameLevel(c)) do
                if o.interest and o.interest.on then o.inbox[#o.inbox + 1] = kind .. "|" .. c.id .. "|" .. rest end
            end
            return
        end
        receive(self, c, text)
        if kind == "L" or kind == "H" then demand(self) end
    end
    function relay:leave(c)
        leave(self, c)
        demand(self)
    end
    return relay
end

-- A fights an enemy 5 m from them (it is in battle and looks at A); B stands where A stands.
local function enemyFight(options)
    options = options or {}
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = withEnemyRules(FakeNet.relay()) }
    local a = Builder.client("A", relays, "F02")
    local b = Builder.client("B", relays, "F02")
    connectBoth(a, b)
    Builder.drawnPoseFound(a)
    local enemy = Builder.enemy(a, options.x or 600, 200)
    Builder.fight(a)
    return a, b, enemy, relays["10.0.0.5"]
end

-- `ticks` frames on both, the enemy's animation moving.
local function fightOn(a, b, enemy, ticks)
    for n = 1, ticks do
        Builder.animate(enemy, n)
        Builder.step({ a, b }, 1)
    end
end

local function count(list, kind)
    local n = 0
    for _, k in ipairs(list) do if k == kind then n = n + 1 end end
    return n
end

test("enemy streaming: B sees a copy of the enemy A fights, moving with A's game's bones; Z and X remove it", function()
    local a, b, enemy, relay = enemyFight()
    fightOn(a, b, enemy, 60)
    eq(#relay.enemyFrames, 0, "nobody wants A's enemies yet: A streams nothing")
    eq(a.app.enemyWatch:stats().demand, false)
    truthy(b:command("coop_enemies on"):find("enemy streaming: on", 1, true))
    fightOn(a, b, enemy, 60)
    eq(a.app.enemyWatch:stats().demand, true, "B's interest reached A as D|1")
    truthy(count(relay.enemyFrames, "O") >= 1, "A sent the enemy's look")
    truthy(count(relay.enemyFrames, "N") >= 10, "and its poses: " .. count(relay.enemyFrames, "N"))
    local puppet, entry = Builder.enemyCopyOf(b, 1, 1)
    truthy(puppet, "B built a copy of A's enemy: " .. table.concat(b.app.enemyStream:stats(), " / "))
    eq(entry.key, -(1 * 256 + 1), "keyed for the decoder apart from the players")
    eq(entry.class, "CH_M_NA_34_Blueprint_C")
    eq(b.app.enemyStream:count(), 1, "one copy")
    local actor = puppet._actor
    truthy(actor and actor:IsValid(), "the copy's actor exists in B's world")
    eq(actor.collision, false, "no collision")
    local shown = false
    for _, c in ipairs(actor.components) do
        if c.SkeletalMesh and c.SkeletalMesh._path == Builder.ENEMY_MESH and c._class.short == "SkeletalMeshComponent" then
            shown = true
        end
    end
    truthy(shown, "the enemy's body is on the copy")
    truthy(math.abs(actor.location.X - 600) < 1, "the copy stands where the enemy stands on A's screen: " .. actor.location.X)
    falsy(puppet:hidden(), "shown")
    truthy(b:logText():find("enemy copy (CH_M_NA_34_Blueprint_C) built", 1, true), b:logText())
    eq(Builder.enemyCopyOf(a, 2, 1), nil, "A's own world gets no copy")
    -- the enemy dies on A's side: out of battle, it lingers 3 s, then Z
    enemy.battle = false
    fightOn(a, b, enemy, 260)
    eq(count(relay.enemyFrames, "Z"), 1, "one Z")
    eq(b.app.enemyStream:count(), 0, "the copy is gone")
    falsy(actor:IsValid(), "its actor destroyed")
    -- a new fight, then A leaves: X takes A's enemies with A
    enemy.battle = true
    fightOn(a, b, enemy, 60)
    truthy(Builder.enemyCopyOf(b, 1, 2), "copied again, under the next eid (round robin: a freed eid is not reused at once)")
    a:command("coop_disconnect")
    Builder.step({ a, b }, 5)
    eq(b.app.enemyStream:count(), 0, "A left: the copy went with them")
    falsy(b:logText():find("tick failed", 1, true), b:logText())
    falsy(a:logText():find("tick failed", 1, true), a:logText())
end)

test("enemy streaming: no copy while B's streaming is off, A is out of B's friend range, or the enemy out of B's enemy range", function()
    local a, b, enemy, relay = enemyFight({ x = 3100 }) -- 30 m from A
    b:command("coop_enemies on")
    fightOn(a, b, enemy, 120)
    eq(a.app.enemyWatch:stats().active, 0, "30 m from A, past B's enemy range (20 m): not streamed")
    eq(#relay.enemyFrames, 0)
    eq(b:command("coop_enemyrange enemy 50"), "enemy range: 50 m (saved)")
    fightOn(a, b, enemy, 60)
    eq(a.app.enemyWatch:stats().enemyM, 50, "B's new range reached A (B, then D)")
    truthy(Builder.enemyCopyOf(b, 1, 1), "within 50 m of A now: copied")
    -- B walks 40 m away from A: A's enemies are not shown (B's friend range, 20 m)
    placeAt(b, 4100, 200)
    fightOn(a, b, enemy, 30)
    local puppet, entry = Builder.enemyCopyOf(b, 1, 1)
    truthy(puppet:hidden(), "hidden while A is out of B's friend range")
    eq(entry.why, "your friend is not near")
    placeAt(b, 100, 200)
    fightOn(a, b, enemy, 30)
    falsy(Builder.enemyCopyOf(b, 1, 1):hidden(), "shown again once B is back")
    -- B switches streaming off (the key or the command): D|0 reaches A, which sends Z and stops; B drops its copies
    b:command("coop_enemies off")
    fightOn(a, b, enemy, 30)
    eq(b.app.enemyStream:count(), 0, "no copy while streaming is off")
    eq(a.app.enemyWatch:stats().demand, false, "A stopped streaming")
    local sent = #relay.enemyFrames
    fightOn(a, b, enemy, 60)
    eq(#relay.enemyFrames, sent, "and sends nothing more")
    falsy(b:logText():find("tick failed", 1, true), b:logText())
end)

test("enemy streaming: one of B's own enemies of the same class within 4 m hides the copy (the same placed enemy)", function()
    local a, b, enemy = enemyFight()
    b:command("coop_enemies on")
    fightOn(a, b, enemy, 60)
    truthy(Builder.enemyCopyOf(b, 1, 1), "copied")
    Builder.enemy(b, 650, 200) -- B's world has that enemy too, half a metre from the streamed one
    fightOn(a, b, enemy, 200)
    local puppet, entry = Builder.enemyCopyOf(b, 1, 1)
    truthy(puppet:hidden(), "hidden: B sees its own")
    eq(entry.why, "one of yours is there")
end)

test("coop_enemyopacity: 0 hides the copies but keeps them updated, 100 shows them; saved; 1-99 needs the material read", function()
    local a, b, enemy = enemyFight()
    b:command("coop_enemies on")
    fightOn(a, b, enemy, 60)
    local puppet = Builder.enemyCopyOf(b, 1, 1)
    truthy(puppet, "copied")
    local part
    for _, c in ipairs(puppet._actor.components) do
        if c.SkeletalMesh and c._class.short == "SkeletalMeshComponent" then part = c end
    end
    truthy(part, "the copy's drawn body")
    eq(b:command("coop_enemyopacity 0"), "enemy copies: opacity 0 (not drawn, no shadow; saved)")
    Builder.step({ a, b }, 2)
    eq(part.mainPass, false, "not drawn")
    eq(part.CastShadow, false, "no shadow")
    falsy(puppet._actor.hidden, "the actor is not hidden: its bones keep updating")
    eq(b:command("coop_enemyopacity 100"), "enemy copies: opacity 100 (drawn as they are; saved)")
    Builder.step({ a, b }, 2)
    eq(part.mainPass, true, "drawn again at once")
    eq(part.CastShadow, true, "with its shadow")
    truthy(b:settingsText():find("enemy_opacity=100", 1, true), b:settingsText())
    local said = b:command("coop_enemyopacity 40")
    truthy(said:find("opacity 40", 1, true), said)
    truthy(said:find("partial transparency needs the enemy material read: run coop_enemyprobe 60 during a fight and "
        .. "send enemyprobe.txt; 0 hides, 100 shows", 1, true), said)
    falsy(b:command("coop_enemyopacity 60"):find("partial transparency", 1, true), "said once")
    Builder.step({ a, b }, 2)
    eq(part.mainPass, true, "without the fade parameter a partial opacity draws the copy fully")
    eq(b:command("coop_enemyopacity 101"), "usage: coop_enemyopacity <0-100>  (0 hides friends' enemies, 100 shows them)")
    eq(b:command("coop_enemyopacity x"), "usage: coop_enemyopacity <0-100>  (0 hides friends' enemies, 100 shows them)")
    truthy(b:command("coop_enemyopacity"):find("opacity 60", 1, true), "no number: says it")
    local described = b:command("coop_enemies")
    truthy(described:find("friends' enemies drawn at 60% opacity", 1, true), described)
    falsy(described:find("later version", 1, true), "no 'comes in a later version' any more")
    -- a restart keeps it
    local again = Builder.client("B", {}, "F02", { files = b.files })
    truthy(again:command("coop_enemyopacity"):find("opacity 60", 1, true))
end)

test("coop_dump shows enemy streaming (scan, your enemies sent, friends' copies) and the perf log", function()
    local a, b, enemy = enemyFight()
    b:command("coop_enemies on")
    fightOn(a, b, enemy, 60)
    local function dump(client)
        local path = os.tmpname()
        truthy(client.app.dump:write(path))
        local f = assert(io.open(path, "r"))
        local text = f:read("a")
        f:close()
        os.remove(path)
        return text
    end
    local textA, textB = dump(a), dump(b)
    truthy(textA:find("enemy scan: on (last ", 1, true), textA)
    truthy(textA:find("your enemies streamed: someone near you wants them (enemy range 20 m), 1 active", 1, true), textA)
    truthy(textA:find("enemy capture: 1 slot(s) in use, 1 prepared, 0 refused", 1, true), textA)
    truthy(textB:find("enemy copies: 1 shown, 0 hidden, 0 waiting (streaming on, opacity 100)", 1, true), textB)
    truthy(textB:find("#1/1 CH_M_NA_34_Blueprint_C: shown", 1, true), textB)
    truthy(textB:find("perf log: off (coop_perflog starts it)", 1, true), textB)
    b:command("coop_perflog 60")
    truthy(dump(b):find("perf log: on, writing Mods/SBCoop/perflog.txt", 1, true))
    falsy(textA:find("C:/fake", 1, true), "no user path")
end)

test("coop_perflog records each frame's sections through the DLL, notes copy builds and look reads, and stops by itself", function()
    Builder.defineAssets()
    local relays = { ["10.0.0.5"] = FakeNet.relay() }
    local a = Builder.client("A", relays, "F02")
    local b = Builder.client("B", relays, "F02")
    eq(b:command("coop_perflog 5"), "usage: coop_perflog [seconds 10-3600 | off]  (default 600: record frame times to "
        .. "Mods/SBCoop/perflog.txt)")
    local said = b:command("coop_perflog 30")
    truthy(said:find("perf log on for 30 s: writing Mods/SBCoop/perflog.txt", 1, true), said)
    truthy(b.api.perf.path:find("perflog%.txt$"), "the DLL writes Mods/SBCoop/perflog.txt")
    truthy(b.api.perf.header:find(Builder.MOD_VERSION, 1, true), "the header names the mod's version")
    a:command("coop_perflog 30")
    connectBoth(a, b)
    local calls = table.concat(b.api.perf.calls, ";")
    truthy(calls:find("Frame;Begin 1;", 1, true), "each frame starts the frame, then the tick: " .. calls:sub(1, 200))
    for _, s in ipairs({ "Begin 2", "End 2", "Begin 3", "End 3", "Begin 4", "End 4", "End 1", "LuaKB" }) do
        truthy(calls:find(s, 1, true), s .. " in " .. calls:sub(1, 300))
    end
    truthy(calls:find("Begin 5", 1, true), "A's copy built inside the build section")
    truthy(calls:find("Note copy built", 1, true), "a copy build is noted")
    truthy(table.concat(a.api.perf.calls, ";"):find("Note look read", 1, true), "a look read is noted")
    eq(b:command("coop_perflog 30"):sub(1, 32), "the perf log is already running ")
    Builder.step({ a, b }, 1900) -- past 30 s
    eq(b:said("perf log done: Mods/SBCoop/perflog.txt is written (send it)"), 1, b:consoleText())
    eq(b.api.perf.on, false, "stopped")
    local n = #b.api.perf.calls
    Builder.step({ a, b }, 10)
    eq(#b.api.perf.calls, n, "off: nothing reaches the DLL")
    eq(a:command("coop_perflog off"), "the perf log is not running")
    -- an older DLL
    local old = Builder.client("Old", {}, "F02", { prepare = function(api) api.makeNoPerf() end })
    eq(old:command("coop_perflog"), "the perf log needs the SBCoopNet.dll of SBCoop 1.3.0: this one is too old "
        .. "(reinstall SBCoop)")
    Builder.step({ old }, 5)
    falsy(old:logText():find("tick failed", 1, true), old:logText())
end)

test("coop_help lists the 1.3.0 commands", function()
    Builder.defineAssets()
    local solo = Builder.client("Solo", {}, "F02")
    local help = solo:command("coop_help")
    truthy(help:find("  coop_enemyopacity <0-100>", 1, true), help)
    truthy(help:find("  coop_perflog [seconds|off]", 1, true), help)
    falsy(help:find("shown in a later version", 1, true), help)
end)
