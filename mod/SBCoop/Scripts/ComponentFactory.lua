-- Spawns helper actors and adds components to them through UFunctions that work in UE4SS v3.0.1.
-- v3.0.1 cannot pass nested structs such as FTransform from Lua (RE-UE4SS issue #774), so every
-- transform is set afterwards through flat FVector/FRotator setters, and each call that has more
-- than one usable form tries them in order and remembers the one that worked.
local UObjects = require("UObjects")

local ComponentFactory = {}
ComponentFactory.__index = ComponentFactory

local CLASS = {
    Actor = "/Script/Engine.Actor",
    PoseableMesh = "/Script/Engine.PoseableMeshComponent",
    SkeletalMesh = "/Script/Engine.SkeletalMeshComponent",
    StaticMesh = "/Script/Engine.StaticMeshComponent",
}
ComponentFactory.CLASS = CLASS

local KEEP_RELATIVE = 0
local SNAP_TO_TARGET = 2
local NO_COLLISION = 0
local ALWAYS_TICK_POSE_AND_REFRESH_BONES = 0

local function noBeat() end

---@param beat fun(step: string)|nil  the freeze recorder's breadcrumb before each engine call (Bootstrap)
function ComponentFactory.new(objects, log, beat)
    return setmetatable({ _objects = objects, _log = log, _beat = beat or noBeat, _mover = nil, _relativeSetter = nil },
        ComponentFactory)
end

-- Spawns a bare actor with collision off. Returns it, or nil.
function ComponentFactory:spawnActor(world, location, rotator)
    local class = self._objects:class(CLASS.Actor)
    if not UObjects.valid(world) or not class then return nil end
    self._beat("SpawnActor")
    local ok, actor = pcall(function()
        return world:SpawnActor(class, location or {}, rotator or {})
    end)
    if not ok or not UObjects.valid(actor) then
        self._log:warnOnce("spawn", "could not spawn a helper actor: %s", tostring(actor))
        return nil
    end
    pcall(function() actor:SetActorEnableCollision(false) end)
    return actor
end

-- Adds a component of `classKey` (a CLASS key). The first one becomes the actor's root; later
-- ones are created unattached (attach them with attach()). Returns the component, or nil.
function ComponentFactory:add(actor, classKey, asRoot)
    local class = self._objects:class(CLASS[classKey])
    if not class or not UObjects.valid(actor) then return nil end
    self._beat("AddComponentByClass")
    local ok, component = pcall(function()
        -- AddComponentByClass(Class, bManualAttachment, RelativeTransform, bDeferredFinish)
        return actor:AddComponentByClass(class, not asRoot, {}, false)
    end)
    if not ok or not UObjects.valid(component) then
        self._log:warnOnce("add:" .. classKey, "AddComponentByClass(%s) failed: %s", classKey, tostring(component))
        return nil
    end
    -- {} reaches the engine as a zero transform: give the component a real scale back.
    pcall(function() component:SetRelativeScale3D({ X = 1, Y = 1, Z = 1 }) end)
    pcall(function() component:SetCollisionEnabled(NO_COLLISION) end)
    pcall(function() component:SetGenerateOverlapEvents(false) end)
    return component
end

-- Skinned meshes keep refreshing bones even when not recently rendered (followers of a hidden
-- driver would otherwise freeze).
function ComponentFactory.alwaysRefreshBones(component)
    pcall(function() component.VisibilityBasedAnimTickOption = ALWAYS_TICK_POSE_AND_REFRESH_BONES end)
end

-- Keeps a driver skeleton alive but invisible: it is not drawn and casts no shadow.
function ComponentFactory.hideButKeepUpdating(component)
    pcall(function() component:SetRenderInMainPass(false) end)
    pcall(function() component:SetCastShadow(false) end)
    pcall(function() component.bRenderInDepthPass = false end)
    ComponentFactory.alwaysRefreshBones(component)
end

function ComponentFactory.setVisible(component, visible)
    local done = pcall(function() component:SetVisibility(visible, false) end)
    if not done then done = pcall(function() component:SetVisibility(visible, 0) end) end
    if not done then pcall(function() component:SetHiddenInGame(not visible, false) end) end
end

-- Attaches child to parent at `socket` keeping `location`/`rotator`/`scale` relative to it.
function ComponentFactory:attach(child, parent, socket, location, rotator, scale)
    local socketName = (socket and socket ~= "") and self._objects:peerName(socket) or self._objects:name("None")
    self._beat("attach")
    local attached = pcall(function()
        child:K2_AttachToComponent(parent, socketName, KEEP_RELATIVE, KEEP_RELATIVE, KEEP_RELATIVE, false)
    end)
    if not attached then
        self._log:warnOnce("attach", "K2_AttachToComponent failed; parts may float")
        return false
    end
    pcall(function() child:SetRelativeScale3D(scale or { X = 1, Y = 1, Z = 1 }) end)
    if not self:_setRelative(child, location or { X = 0, Y = 0, Z = 0 }, rotator or { Pitch = 0, Yaw = 0, Roll = 0 }) then
        -- Could not offset it: at least sit exactly on the socket.
        pcall(function()
            child:K2_AttachToComponent(parent, socketName, SNAP_TO_TARGET, SNAP_TO_TARGET, KEEP_RELATIVE, false)
        end)
    end
    return true
end

function ComponentFactory:_setRelative(component, location, rotator)
    local forms = {
        function() component:K2_SetRelativeLocationAndRotation(location, rotator, false, {}, true) end,
        function()
            component:K2_SetRelativeLocation(location, false, {}, true)
            component:K2_SetRelativeRotation(rotator, false, {}, true)
        end,
    }
    if self._relativeSetter then
        return pcall(forms[self._relativeSetter])
    end
    for i, form in ipairs(forms) do
        if pcall(form) then
            self._relativeSetter = i
            return true
        end
    end
    self._log:warnOnce("relative", "no relative-transform setter works; attached parts keep their socket offset")
    return false
end

-- The two forms of move(), in the order they are tried (1.2.28: module-level, called as pcall(form, actor, ...), so a
-- move makes no table or closure every frame; the calls and their arguments are the same, with a fresh hit result).
local MOVERS = {
    function(actor, location, rotator, teleport)
        actor:K2_SetActorLocationAndRotation(location, rotator, false, {}, teleport == true)
    end,
    function(actor, location, rotator) actor:K2_TeleportTo(location, rotator) end,
}

-- Moves an actor. Gliding (bTeleport=false) lets cloth feel the motion; long jumps teleport.
function ComponentFactory:move(actor, location, rotator, teleport)
    self._beat("move actor")
    if self._mover then
        return pcall(MOVERS[self._mover], actor, location, rotator, teleport)
    end
    for i, form in ipairs(MOVERS) do
        if pcall(form, actor, location, rotator, teleport) then
            self._mover = i
            if i > 1 then self._log:info("moving remote players by teleport (cloth inertia is reduced)") end
            return true
        end
    end
    self._log:warnOnce("move", "cannot move remote players: no actor transform setter works")
    return false
end

-- Hides or shows a whole actor (every component's rendering; each part keeps its own visibility). True when the call
-- went through.
function ComponentFactory.setActorHidden(actor, hidden)
    return (pcall(function() actor:SetActorHiddenInGame(hidden == true) end))
end

function ComponentFactory.destroy(actor)
    if UObjects.valid(actor) then pcall(function() actor:K2_DestroyActor() end) end
end

return ComponentFactory
