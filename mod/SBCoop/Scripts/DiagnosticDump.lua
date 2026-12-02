-- `coop_dump`: writes what the mod sees on your character to Mods/SBCoop/coop_dump.txt, so a
-- problem with an outfit, accessory or weapon can be diagnosed from one file.
local Appearance = require("Appearance")
local EquippedItems = require("EquippedItems")
local GameItemTables = require("GameItemTables")
local SaveFileEquipment = require("SaveFileEquipment")
local UObjects = require("UObjects")

local DiagnosticDump = {}
DiagnosticDump.__index = DiagnosticDump

function DiagnosticDump.new(deps)
    return setmetatable({ _d = deps }, DiagnosticDump)
end

-- The frame pacer (made after the dump in Bootstrap).
function DiagnosticDump:setWatchdog(watchdog) self._d.watchdog = watchdog end

-- How your pose is captured: from the pose the game draws, from your parts' local arrays, or copied by the engine.
function DiagnosticDump:_captureMode()
    local d = self._d
    if not d.capture:direct() then return "copied through the engine (no part array found yet)" end
    local finished = d.finished and d.finished:offsets()
    if finished and (d.capture.finishedTracks or 0) > 0 then
        return string.format("sent as the game draws it (%d track(s); finished pose at 0x%X, read index at 0x%X)",
            d.capture.finishedTracks, finished.cs, finished.index)
    end
    return string.format("read from your parts' local arrays (at 0x%X)", d.sourceLocator:offset() or 0)
end

local function try(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return "<error: " .. tostring(v) .. ">"
end

local function show(v)
    if type(v) == "string" or type(v) == "number" or type(v) == "boolean" or v == nil then return tostring(v) end
    if UObjects.valid(v) then return try(function() return v:GetFullName() end) end
    return UObjects.text(v)
end

-- "110" for lighting channels 0 and 1 (? where a channel cannot be read).
local function channels(component)
    local ch = try(function() return component.LightingChannels end)
    if ch == nil or type(ch) == "string" then return "???" end -- not readable (try gives "<error: ...>")
    local function bit(name)
        local v = try(function() return ch[name] end)
        return v == true and "1" or (v == false and "0" or "?")
    end
    return bit("bChannel0") .. bit("bChannel1") .. bit("bChannel2")
end

local function color(c)
    local ok, text = pcall(function() return string.format("%d,%d,%d,%d", c.R, c.G, c.B, c.A) end)
    return ok and text or show(c)
end

local LIGHT_CLASS = "/Script/Engine.LightComponent"

-- Console variables that decide where animation runs: the three AnimationThreading holds at 0, two more stock
-- ones, and Stellar Blade's own (names as the game's executable spells them).
local ANIMATION_SWITCHES = { "a.ParallelAnimEvaluation", "a.ParallelAnimUpdate", "a.ForceParallelAnimUpdate",
    "a.ParallelAnimInterpolation", "a.ParallelBlendPhysics", "SB.Optimize.TickAnimationAsnycTask",
    "SB.Optimize.AnimBlueprintUpdateWithParallelAnimationEvaluation", "SB.Optimize.MultithreadAnimCompletionTask" }

-- Every light component on `actor`: what lights the character might come from.
local function addLights(add, lightClass, actor, where)
    local count = 0
    UObjects.each(try(function() return actor:K2_GetComponentsByClass(lightClass) end), function(l)
        count = count + 1
        add("light on %s: %s", where, show(l))
        add("    class=%s visible=%s intensity=%s color=%s radius=%s castShadows=%s lightingChannels=%s",
            UObjects.className(l), show(try(function() return l:IsVisible() end)), show(try(function() return l.Intensity end)),
            color(try(function() return l.LightColor end)), show(try(function() return l.AttenuationRadius end)),
            show(try(function() return l.CastShadows end)), channels(l))
        add("    attachParent=%s socket=%s", show(try(function() return l:GetAttachParent() end)),
            show(try(function() return l:GetAttachSocketName() end)))
    end)
    return count
end

function DiagnosticDump:write(path)
    local d = self._d
    local lines = {}
    local function add(fmt, ...) lines[#lines + 1] = string.format(fmt, ...) end
    add("SBCoop diagnostic dump, %s", os.date("%Y-%m-%d %H:%M:%S"))
    add("native: %s", show(try(function() return d.native:version() end)))
    add("pose array offset: %s", tostring(d.locator:offset()))
    if d.sourceLocator and d.capture then
        add("your pose: %s", self:_captureMode())
        local skipped = {}
        for t, n in pairs(d.capture.skippedByTrack or {}) do skipped[#skipped + 1] = string.format("track %d: %d", t, n) end
        table.sort(skipped)
        add("  reads skipped because a part's array did not hold its bones: %d%s", d.capture.skipped or 0,
            #skipped > 0 and (" (" .. table.concat(skipped, ", ") .. ")") or "")
        if d.finished then
            local probes, slow = d.finished:probes()
            add("  finished pose: %s after %d probe(s) that could tell; sends refused and sent from the local array "
                .. "instead: %d", d.finished:offsets() and "found"
                or (slow and "not confirmed (looked for every few seconds)" or "not confirmed yet"), probes,
                d.capture.refused or 0)
            -- why a part's drawn pose was not taken at its last check (1.2.17: the 1.2.16 dump could not say)
            local why = {}
            for t, text in pairs(d.capture.refusedWhy or {}) do why[#why + 1] = { t = t, text = text } end
            table.sort(why, function(a, b) return a.t < b.t end)
            for _, w in ipairs(why) do add("  track %d's drawn pose not taken: %s", w.t, w.text) end
        end
        if d.chain then
            for _, line in ipairs(d.chain:describe()) do add("%s", line) end
        end
    end
    add("ticks that came on another thread and were skipped: %d (background ticks), %d (calls of the game's functions)",
        d.ticks and d.ticks.offThread or 0, d.frames and d.frames.offThread or 0)
    if d.console then
        -- the engine's animation threading switches, stock and Stellar Blade's own, as the engine has them now
        local values = {}
        for _, name in ipairs(ANIMATION_SWITCHES) do values[#values + 1] = name .. "=" .. tostring(d.console:get(name)) end
        add("animation threading: %s", table.concat(values, " "))
        add("held on the game thread by SBCoop: %s", tostring(d.animation and d.animation:held()))
    end
    if d.frames then
        -- what runs the mod (1.2.17): the game's own per-frame functions on its game thread, else the background tick
        local paths = d.frames:paths()
        local names = {}
        for _, path in ipairs(paths) do names[#names + 1] = require("FrameHook").label(path) end
        local now = d.clock and d.clock() or 0
        local source
        if d.frames:active(now) then
            source = "the game's own " .. table.concat(names, ", ") .. " (its game thread)"
        elseif #paths > 0 then
            source = "the background tick for now (hooked but not running: " .. table.concat(names, ", ") .. ")"
        else
            source = d.frames:registered() and "the background tick (none of the game's per-frame functions found yet)"
                or "the background tick (no hooks)"
        end
        add("what runs SBCoop: %s, %.0f frames per second; level starts seen: %d", source, d.frames:rate(), d.frames.restarts)
        if d.watchdog then
            local w = d.watchdog
            add("background tick (from UE4SS's async thread, which UE4SS 3.0.1 can crash on): %s",
                w.fast and "on, every tick (none of the game's per-frame functions)"
                or (w.running and (w.quiet >= 1000 and "on, a few a second (the game's functions are not running)"
                    or "off (the watchdog only looks)") or "off"))
        end
    end
    local character = d.avatar:refresh()
    if not character then
        add("no player character right now (menu or loading)")
    else
        add("character: %s", show(character))
        add("level: %s", d.avatar:levelName())
        add("body: %s", show(d.avatar:body()))
        local list = d.reader:components(character)
        add("mesh components: %d", #list)
        for i, c in ipairs(list) do
            add("[%d] %s", i, show(c))
            add("    class=%s visible=%s hiddenInGame=%s", UObjects.className(c), show(try(function() return c:IsVisible() end)),
                show(try(function() return c.bHiddenInGame end)))
            add("    skeletalMesh=%s staticMesh=%s", show(try(function() return c.SkeletalMesh end)),
                show(try(function() return c.StaticMesh end)))
            add("    attachParent=%s socket=%s", show(try(function() return c:GetAttachParent() end)),
                show(try(function() return c:GetAttachSocketName() end)))
            add("    masterPose=%s animInstance=%s animClass=%s", show(UObjects.weak(try(function() return c.MasterPoseComponent end))),
                show(try(function() return c:GetAnimInstance() end)), show(try(function() return c.AnimClass end)))
            add("    bones=%s physicsOverride=%s", show(try(function() return c:GetNumBones() end)),
                show(try(function() return c.PhysicsAssetOverride end)))
            add("    lightingChannels=%s customDepth=%s stencil=%s", channels(c),
                show(try(function() return c.bRenderCustomDepth end)), show(try(function() return c.CustomDepthStencilValue end)))
            if d.reader:_kind(c) == "SK" then
                local hidden = {}
                local slots = try(function() return c:GetNumMaterials() end)
                for slot = 0, (type(slots) == "number" and math.min(slots, Appearance.MAX_SLOTS) or 0) - 1 do
                    if try(function() return c:IsMaterialSectionShown(slot, 0) end) == false then hidden[#hidden + 1] = slot end
                end
                local clothing = 0
                UObjects.each(try(function() return c.SkeletalMesh.MeshClothingAssets end), function() clothing = clothing + 1 end)
                add("    hiddenSections=%s disableCloth=%s clothBlend=%s clothingAssets=%d postProcess=%s",
                    #hidden > 0 and table.concat(hidden, ",") or "none", show(try(function() return c.bDisableClothSimulation end)),
                    show(try(function() return c.ClothBlendWeight end)), clothing,
                    show(try(function() return c:GetPostProcessInstance() end)))
            end
            local n = try(function() return c:GetNumMaterials() end)
            if type(n) == "number" then
                for slot = 0, math.min(n, Appearance.MAX_SLOTS) - 1 do
                    add("    material[%d]=%s", slot, show(try(function() return c:GetMaterial(slot) end)))
                end
            end
        end
        -- lights: on her, on the actors attached to her, and on the camera manager
        local lightClass = d.objects and d.objects:class(LIGHT_CLASS)
        if lightClass then
            local lights = addLights(add, lightClass, character, "the character")
            local params = {}
            if pcall(function() character:GetAttachedActors(params, true) end) then
                UObjects.each(params.OutActors, function(actor)
                    if UObjects.valid(actor) then lights = lights + addLights(add, lightClass, actor, show(actor)) end
                end)
            end
            local controller = d.controller and d.controller()
            local camera = UObjects.valid(controller) and try(function() return controller.PlayerCameraManager end)
            if UObjects.valid(camera) then lights = lights + addLights(add, lightClass, camera, "the camera manager") end
            add("light components found: %d", lights)
        else
            add("light components: the LightComponent class was not found")
        end
        local doc = d.reader:read(character, d.avatar:body())
        add("")
        add("appearance blob as sent:")
        lines[#lines + 1] = doc and Appearance.encode(doc) or "<could not read appearance>"
    end
    if d.cutscene then
        add("")
        add("cutscenes:")
        for _, line in ipairs(d.cutscene:describe(character, d.controller and d.controller())) do add("%s", line) end
    end
    if d.sounds then
        add("")
        for _, line in ipairs(d.sounds:describe()) do add("%s", line) end
    end
    if d.enemies then
        add("")
        self:_enemyLines(add)
    end
    if d.perf then
        add("")
        self:_perfLine(add)
    end
    local file, err = io.open(path, "w")
    if not file then return false, tostring(err) end
    file:write(table.concat(lines, "\n"), "\n")
    file:close()
    pcall(self._writeEquipment, self, path, character)
    return true, path
end

-- (1.3.0) Enemy streaming: your settings, the world look's state, the enemies you send and the friends' copies you
-- show (by class, sender and eid: never an object's name or address).
function DiagnosticDump:_enemyLines(add)
    local d = self._d
    for _, line in ipairs(d.enemies:describe()) do add("%s", line) end
    if d.enemyFinder then add("%s", d.enemyFinder:describe()) end
    if d.enemyWatch then
        local w = d.enemyWatch:stats()
        add("your enemies streamed: %s, %d active; sent %d poses, %d looks, %d gone; %d refused, %d poses over the cap (%s)",
            w.demand and string.format("someone near you wants them (enemy range %g m)", w.enemyM or 0)
                or "nobody near you wants them", w.active, w.sentN, w.sentO, w.sentZ, w.refused, w.droppedN, tostring(w.why))
    end
    if d.enemyCapture then
        local c = d.enemyCapture:stats()
        add("enemy capture: %d slot(s) in use, %d prepared, %d refused, %d drawn-pose reads refused, %d waits", c.slots,
            c.prepared, c.refused, c.refusedEncodes, c.waiting)
    end
    if d.enemyStream then
        for _, line in ipairs(d.enemyStream:stats()) do add("%s", line) end
    end
end

-- (1.3.0) Whether coop_perflog is recording (the file named as the mod's folder has it, never the full path).
function DiagnosticDump:_perfLine(add)
    local d = self._d
    if d.native.hasPerf and not d.native:hasPerf() then
        add("perf log: this SBCoopNet.dll has none (older than 1.3.0)")
    elseif d.perf:active() then
        add("perf log: on, writing %s", require("PerfLog").SHOWN_PATH)
    elseif d.native.perfActive and d.native:perfActive() then
        -- (1.3.0 review) the DLL's own state: a recording left running by the Lua state before a mod reload
        add("perf log: on, writing %s (left running by a mod reload; coop_perflog off stops it)",
            require("PerfLog").SHOWN_PATH)
    else
        add("perf log: off (coop_perflog starts it)")
    end
end

local ITEM_COLUMNS = { "Category", "EquipmentAlias", "EquipmentAlias2", "ApplyEquipType" }
local EQUIPMENT_COLUMNS = { "Type", "MountingResourcePath", "AnimAssetPath", "MaterialGroup", "HideMeshSlot",
    "HideMeshSlot2", "bUseHidePonytail", "AttachType", "AttachSocket", "MountingSocketName", "bLongHair",
    "MountingResourcePathWhenLongHair" }
local LAST_MESH_SLOT = 15 -- ESBSkelMeshSlot: Body, Face, Hair1, Ponytail, PonytailShort, Weapon1-4, Accessory1-5, Etc1-2

local function sortedKeys(t)
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys)
    return keys
end

-- What the game's own equipment menu has on, from every place the mod can find it, and what the game's item
-- tables say those items are made of. Appended line by line after the rest is on disk: if a step took the game
-- down, the line before it is the last one in the file.
function DiagnosticDump:_writeEquipment(path, character)
    local d = self._d
    local file = io.open(path, "a")
    if not file then return end
    local function add(fmt, ...)
        file:write(string.format(fmt, ...), "\n")
        file:flush()
    end
    add("")
    add("game equipment (the game's equipment menu, whatever outfit mods show):")
    if d.catalog then add("  item catalog (the game's own meshes per item): %d items", d.catalog:load()) end
    if d.outfit then
        for _, line in ipairs(d.outfit:describe()) do add("%s", line) end
    end
    if d.watch then
        add("  the game dressing you (its NotifyBP_SetMesh): %s, %d mesh(es) seen since the mod started",
            d.watch:registered() and "watched" or "not watched", d.watch.seen or 0)
        local meshes = character and d.watch:meshes(character) or {}
        for _, slot in ipairs(sortedKeys(meshes)) do
            add("    mesh slot %d: %s%s", slot, meshes[slot].mesh,
                meshes[slot].animClass and ("  anim " .. meshes[slot].animClass) or "")
        end
    end
    if d.equipped then
        local saved, from = d.equipped:saved(d.clock and d.clock() or 0)
        add("  the save being played: %s", saved and (tostring(from) .. ": " .. SaveFileEquipment.describe(saved))
            or ("<" .. tostring(from) .. ">"))
    end
    if d.equipped then
        local sources = d.equipped:sources()
        if #sources == 0 then add("  no save object found") end
        for _, source in ipairs(sources) do
            local slots, why = EquippedItems.slotsOf(source.saveGame)
            add("  %s: %s", source.name, slots and EquippedItems.describe(slots) or ("<" .. tostring(why) .. ">"))
        end
    end
    if character then
        add("  GetBodyMeshName=%s GetPonytailMeshName=%s IsShortPonyTail=%s IsHidePonyTail=%s",
            show(try(function() return character:GetBodyMeshName() end)), show(try(function() return character:GetPonytailMeshName() end)),
            show(try(function() return character:IsShortPonyTail() end)), show(try(function() return character:IsHidePonyTail() end)))
        local list = {}
        UObjects.each(try(function() return character.EquipmentDataList end), function(n) list[#list + 1] = UObjects.text(n) end)
        add("  EquipmentDataList=%s", #list > 0 and table.concat(list, ",") or "(empty)")
        for slot = 0, LAST_MESH_SLOT do
            local c = try(function() return character:GetSBSkeletalMeshComponent(slot) end)
            if UObjects.valid(c) then
                add("  mesh slot %d: %s mesh=%s visible=%s", slot, show(c), show(try(function() return c.SkeletalMesh end)),
                    show(try(function() return c:IsVisible() end)))
            end
        end
    end
    local slots = d.equipped and d.equipped:read()
    if slots and d.tables then
        add("  reading the game's item tables...")
        local items, count = d.tables:rows(GameItemTables.ITEMS, ITEM_COLUMNS)
        add("  %s: %s", GameItemTables.ITEMS, items and (count .. " rows") or ("<" .. tostring(count) .. ">"))
        local wanted = {}
        for _, slot in ipairs(sortedKeys(slots)) do
            local alias = slots[slot].alias
            local row = items and items[alias]
            add("    %s: %s", alias, row and GameItemTables.describe(row, ITEM_COLUMNS) or "(no row)")
            for _, key in ipairs({ row and row.EquipmentAlias or "", row and row.EquipmentAlias2 or "" }) do
                if key ~= "" and key ~= "None" then wanted[#wanted + 1] = key end
            end
        end
        if #wanted > 0 then
            local rows, n = d.tables:rows(GameItemTables.EQUIPMENT, EQUIPMENT_COLUMNS)
            add("  %s: %s", GameItemTables.EQUIPMENT, rows and (n .. " rows") or ("<" .. tostring(n) .. ">"))
            for _, key in ipairs(wanted) do
                local row = rows and rows[key]
                add("    %s: %s", key, row and GameItemTables.describe(row, EQUIPMENT_COLUMNS) or "(no row)")
            end
        end
    end
    file:close()
end

return DiagnosticDump
