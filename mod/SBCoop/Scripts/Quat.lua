-- Quaternion and rotator math in Unreal's conventions (degrees; Pitch around Y, Yaw around Z, Roll around X).
local Quat = {}

-- FQuat -> FRotator, same formula as FQuat::Rotator() in UE4.
function Quat.toRotator(q)
    local x, y, z, w = q.X, q.Y, q.Z, q.W
    local singularity = z * x - w * y
    local yawY = 2 * (w * z + x * y)
    local yawX = 1 - 2 * (y * y + z * z)
    local toDeg = 180 / math.pi
    local threshold = 0.4999995
    local pitch, yaw, roll
    yaw = math.atan(yawY, yawX) * toDeg
    if singularity < -threshold then
        pitch = -90
        roll = -yaw - 2 * math.atan(x, w) * toDeg
    elseif singularity > threshold then
        pitch = 90
        roll = yaw - 2 * math.atan(x, w) * toDeg
    else
        pitch = math.asin(2 * singularity) * toDeg
        roll = math.atan(-2 * (w * x + y * z), 1 - 2 * (x * x + y * y)) * toDeg
    end
    local function norm(a)
        a = a % 360
        if a > 180 then a = a - 360 end
        return a
    end
    return { Pitch = norm(pitch), Yaw = norm(yaw), Roll = norm(roll) }
end

function Quat.normalize(q)
    local len = math.sqrt(q.X * q.X + q.Y * q.Y + q.Z * q.Z + q.W * q.W)
    if len < 1e-8 then return { X = 0, Y = 0, Z = 0, W = 1 } end
    return { X = q.X / len, Y = q.Y / len, Z = q.Z / len, W = q.W / len }
end

-- Normalized linear blend along the shortest arc.
function Quat.nlerp(a, b, t)
    local dot = a.X * b.X + a.Y * b.Y + a.Z * b.Z + a.W * b.W
    local s = dot < 0 and -1 or 1
    return Quat.normalize({
        X = a.X + (b.X * s - a.X) * t,
        Y = a.Y + (b.Y * s - a.Y) * t,
        Z = a.Z + (b.Z * s - a.Z) * t,
        W = a.W + (b.W * s - a.W) * t,
    })
end

-- Rotates vector v by quaternion q.
function Quat.rotate(q, v)
    local x, y, z, w = q.X, q.Y, q.Z, q.W
    local tx = 2 * (y * v.Z - z * v.Y)
    local ty = 2 * (z * v.X - x * v.Z)
    local tz = 2 * (x * v.Y - y * v.X)
    return {
        X = v.X + w * tx + (y * tz - z * ty),
        Y = v.Y + w * ty + (z * tx - x * tz),
        Z = v.Z + w * tz + (x * ty - y * tx),
    }
end

function Quat.conjugate(q)
    return { X = -q.X, Y = -q.Y, Z = -q.Z, W = q.W }
end

-- Hamilton product a*b (apply b, then a).
function Quat.multiply(a, b)
    return {
        X = a.W * b.X + a.X * b.W + a.Y * b.Z - a.Z * b.Y,
        Y = a.W * b.Y - a.X * b.Z + a.Y * b.W + a.Z * b.X,
        Z = a.W * b.Z + a.X * b.Y - a.Y * b.X + a.Z * b.W,
        W = a.W * b.W - a.X * b.X - a.Y * b.Y - a.Z * b.Z,
    }
end

-- `world` (an FTransform table) expressed relative to `frame`: location, rotation (quat), scale.
function Quat.relativeTransform(frame, world)
    local inv = Quat.conjugate(Quat.normalize(frame.Rotation))
    local d = {
        X = world.Translation.X - frame.Translation.X,
        Y = world.Translation.Y - frame.Translation.Y,
        Z = world.Translation.Z - frame.Translation.Z,
    }
    local local_ = Quat.rotate(inv, d)
    local fs = frame.Scale3D or { X = 1, Y = 1, Z = 1 }
    local ws = world.Scale3D or { X = 1, Y = 1, Z = 1 }
    local function div(a, b) return (math.abs(b) > 1e-6) and a / b or a end
    return {
        location = { X = div(local_.X, fs.X), Y = div(local_.Y, fs.Y), Z = div(local_.Z, fs.Z) },
        rotation = Quat.normalize(Quat.multiply(inv, world.Rotation)),
        scale = { X = div(ws.X, fs.X), Y = div(ws.Y, fs.Y), Z = div(ws.Z, fs.Z) },
    }
end

function Quat.lerpVector(a, b, t)
    return { X = a.X + (b.X - a.X) * t, Y = a.Y + (b.Y - a.Y) * t, Z = a.Z + (b.Z - a.Z) * t }
end

function Quat.distance(a, b)
    local dx, dy, dz = a.X - b.X, a.Y - b.Y, a.Z - b.Z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

return Quat
