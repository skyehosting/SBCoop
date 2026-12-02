-- What your camera sees, for hiding other players off screen (1.2.24): the camera's location, its forward direction and
-- half its horizontal field of view, read once per tick from your PlayerCameraManager. Pure geometry otherwise.
local UObjects = require("UObjects")

local ViewCone = {}

local function vec(v)
    if type(v) ~= "table" then return nil end
    local x, y, z = tonumber(v.X), tonumber(v.Y), tonumber(v.Z)
    if not (x and y and z) then return nil end
    return { X = x, Y = y, Z = z }
end

-- { location, forward (unit), halfFov (degrees) } from the controller's camera, or nil when it cannot be read.
function ViewCone.read(controller)
    if not UObjects.valid(controller) then return nil end
    local camera = select(2, pcall(function() return controller.PlayerCameraManager end))
    if not UObjects.valid(camera) then return nil end
    local location = vec(select(2, pcall(function() return camera:GetCameraLocation() end)))
    local ok, rotation = pcall(function() return camera:GetCameraRotation() end)
    local fovOk, fov = pcall(function() return camera:GetFOVAngle() end)
    if not location or not ok or type(rotation) ~= "table" then return nil end
    local pitch, yaw = math.rad(tonumber(rotation.Pitch) or 0), math.rad(tonumber(rotation.Yaw) or 0)
    fov = (fovOk and tonumber(fov)) or 90
    if fov < 10 or fov > 170 then fov = 90 end
    return { location = location, halfFov = fov / 2,
        forward = { X = math.cos(pitch) * math.cos(yaw), Y = math.cos(pitch) * math.sin(yaw), Z = math.sin(pitch) } }
end

-- The angle (degrees) between the camera's forward direction and `point`, and the distance to it (cm).
function ViewCone.angleTo(view, point)
    local dx, dy, dz = point.X - view.location.X, point.Y - view.location.Y, point.Z - view.location.Z
    local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
    if dist < 1 then return 0, dist end
    local dot = (dx * view.forward.X + dy * view.forward.Y + dz * view.forward.Z) / dist
    return math.deg(math.acos(math.max(-1, math.min(1, dot)))), dist
end

-- Whether a player at `point` (their feet) is in view: within the horizontal half field of view widened by `margin`
-- (0.1 = 10% of the screen's width further out) plus the player's own size seen from here, or close by.
function ViewCone.sees(view, point, margin)
    local centre = { X = point.X, Y = point.Y, Z = point.Z + 90 } -- the middle of a standing Eve
    local angle, dist = ViewCone.angleTo(view, centre)
    if dist < ViewCone.NEAR_CM then return true end
    local size = math.deg(math.atan(ViewCone.RADIUS_CM, dist)) -- half her height seen from here
    return angle <= view.halfFov * (1 + margin) + size
end

ViewCone.NEAR_CM = 400  -- always shown this close (she can fill the screen's edge)
ViewCone.RADIUS_CM = 100

return ViewCone
