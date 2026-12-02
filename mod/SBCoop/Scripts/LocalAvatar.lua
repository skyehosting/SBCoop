-- The local player's character (Eve): where she is, which level she is on, her body mesh.
local UObjects = require("UObjects")

local LocalAvatar = {}
LocalAvatar.__index = LocalAvatar

---@param getPlayer fun(): any        returns the controlled pawn (PlayerLookup:pawn)
---@param getStatics fun(): any       returns the GameplayStatics default object
---@param objects table               UObjects (hold/live): the character is kept between calls only as a held object
function LocalAvatar.new(getPlayer, getStatics, objects)
    return setmetatable({ _getPlayer = getPlayer, _getStatics = getStatics, _objects = objects, _held = nil,
        _heldBody = nil }, LocalAvatar)
end

-- Re-resolves the character; returns it, or nil while there is none (menus, loading).
function LocalAvatar:refresh()
    local ok, pawn = pcall(self._getPlayer)
    local held = (ok and UObjects.valid(pawn)) and self._objects:hold(pawn) or nil
    -- (1.2.28) the body held for bodyTransform stays only while this is the same character (same address and print)
    local was = self._held
    if not (held and was and held.address == was.address and held.print == was.print) then self._heldBody = nil end
    self._held = held
    return held and held.object or nil
end

-- The character from the last refresh while it is still the same live object (a level change frees it: it is
-- then let go of untouched), else nil.
function LocalAvatar:character()
    local character = self._objects:live(self._held)
    if not character then self._held, self._heldBody = nil, nil end
    return character
end

-- The character's main skeletal mesh (ACharacter::Mesh, "CharacterMesh0"), which runs the AnimBP.
function LocalAvatar:body()
    local character = self:character()
    if not character then return nil end
    local ok, mesh = pcall(function() return character.Mesh end)
    return (ok and UObjects.valid(mesh)) and mesh or nil
end

function LocalAvatar:world()
    local character = self:character()
    if not character then return nil end
    local ok, world = pcall(function() return character:GetWorld() end)
    return (ok and UObjects.valid(world)) and world or nil
end

-- Persistent map name (e.g. "F02"), "" when unknown.
function LocalAvatar:levelName()
    local character = self:character()
    if not character then return "" end
    local ok, name = pcall(function()
        return UObjects.text(self._getStatics():GetCurrentLevelName(character, true))
    end)
    return ok and name or ""
end

-- The body for the pose path (1.2.28: once per sent pose, ~60 a second): held (UObjects:hold) after the first
-- body() for this character and then only checked by its print and IsValid, instead of the character's print and
-- IsValid, its Mesh read and the mesh's IsValid each time. The same component: ACharacter::Mesh is the character's own
-- default subobject, destroyed and freed with it (a destroyed character's components are no longer valid, a freed
-- one's print is gone), and a new character (refresh) or a lost one (character()) lets the held body go.
function LocalAvatar:_poseBody()
    if self._held and self._heldBody then
        local body = self._objects:live(self._heldBody)
        if body then return body end
    end
    local body = self:body()
    self._heldBody = body and self._objects:hold(body) or nil
    return body
end

-- World transform of the body mesh as {location, rotation (quat), scale}, or nil.
function LocalAvatar:bodyTransform()
    local body = self:_poseBody()
    if not body then return nil end
    local ok, t = pcall(function() return body:K2_GetComponentToWorld() end)
    if not ok or type(t) ~= "table" or not t.Translation or not t.Rotation then return nil end
    return { location = t.Translation, rotation = t.Rotation, scale = t.Scale3D or { X = 1, Y = 1, Z = 1 } }
end

return LocalAvatar
