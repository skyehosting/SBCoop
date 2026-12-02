-- The appearance blob carried by A messages (docs/BLOBS.md): what a player looks like, as data.
-- Pure Lua: AppearanceReader builds the document from the game, Puppet builds a body from it.
--
-- One record per line, fields separated by ';':
--   v1
--   B;<track>;<meshPath>;<numBones>;<bone>,<bone>,...      skeleton streamed as pose track <track>
--   C;<idx>;<SK|SM>;<parent>;<socket>;<meshPath>;<visible>;<x,y,z>;<pitch,yaw,roll>;<sx,sy,sz>;<follow>;<physicsAsset>;<shadow>
--   M;<idx>;<slot>;<materialPath>;<dynamic>
--   S;<idx>;<slot>;<param>;<value>          scalar parameter of a dynamic material
--   V;<idx>;<slot>;<param>;<r>,<g>,<b>,<a>   vector parameter
--   T;<idx>;<slot>;<param>;<texturePath>     texture parameter
--   R;<idx>;<c0><c1><c2>;<customDepth>;<stencil>   (1.2.5) how the part is lit and marked: lighting channels
--                                            as three 0/1 digits, custom depth 0/1, stencil 0-255. Only when
--                                            not the engine default (channel 0 only, no custom depth, 0).
--   H;<idx>;<slot>,<slot>,...                (1.2.6) material sections hidden at LOD 0 (ShowMaterialSection: outfit
--                                            mods hide pieces of one mesh this way). Only when some are hidden.
--   Q;<idx>;1                                (1.2.6) the part's cloth simulation is switched off on the sender.
--   N;<idx>;<animClassPath>                  (1.2.6) the part runs its own animation blueprint (hair physics):
--                                            receivers may run it on their copy instead of replaying the track.
-- R, H, Q and N are optional: a malformed one is skipped (the part keeps the default), never the whole blob.
-- <parent> is a component index, or -1 for the body frame (the sender's body mesh transform).
-- <follow> is the pose track whose skeleton drives the component (-1 = none, e.g. static meshes).
-- Receivers skip record kinds they do not know, so a 1.2.4 game reads a 1.2.5 blob (without R).
local Appearance = {
    MAX_COMPONENTS = 64,
    MAX_SLOTS = 64,           -- material slots per part (the Floria dress has more than 40; 1.2.5 and older: 24)
    MAX_PARAMS = 96,
    MAX_TRACKS = 8,
    MAX_BONES = 4095,
    MAX_BYTES = 128 * 1024,   -- the relays' appearance limit
    MAX_OFFSET = 1e5,         -- cm between a part and its socket
    MAX_ANGLE = 1e4,          -- degrees
    MAX_VALUE = 1e6,          -- material parameter magnitude
}

-- A plain decimal ("-12.5"), as encode() writes: no exponents, hex, inf or nan.
local function decimal(text)
    if type(text) ~= "string" or not text:match("^%-?%d+%.?%d*$") then return nil end
    return tonumber(text)
end

local function field(text)
    return (tostring(text == nil and "" or text):gsub("[;\r\n|,]", "_"))
end

local function num(v, places)
    local s = string.format("%." .. (places or 3) .. "f", tonumber(v) or 0)
    s = s:gsub("(%..-)0+$", "%1"):gsub("%.$", "")
    if s == "-0" then s = "0" end
    return s
end

local function vec(v, keys)
    return num(v[keys[1]]) .. "," .. num(v[keys[2]]) .. "," .. num(v[keys[3]])
end

local function split(text, sep)
    local out = {}
    for piece in (text .. sep):gmatch("(.-)" .. sep:gsub("%p", "%%%0")) do out[#out + 1] = piece end
    return out
end

-- Three decimals within [-limit, limit] (and at least `floor` in magnitude when given).
local function parseVec(text, keys, limit, floor)
    local a, b, c = text:match("^([^,]+),([^,]+),([^,]+)$")
    a, b, c = decimal(a), decimal(b), decimal(c)
    if not (a and b and c) then return nil end
    for _, v in ipairs({ a, b, c }) do
        if math.abs(v) > limit or (floor and math.abs(v) < floor) then return nil end
    end
    return { [keys[1]] = a, [keys[2]] = b, [keys[3]] = c }
end

local XYZ = { "X", "Y", "Z" }
local PYR = { "Pitch", "Yaw", "Roll" }

function Appearance.newDocument()
    return { components = {}, tracks = {} }
end

-- A part's lighting as the engine makes it: lit by channel 0 only, no custom depth, stencil 0.
Appearance.DEFAULT_RENDER = { channels = { true, false, false }, customDepth = false, stencil = 0 }

-- The render settings of a component, the default when it has none.
function Appearance.renderOf(c)
    return c.render or Appearance.DEFAULT_RENDER
end

function Appearance.sameRender(a, b)
    return a.channels[1] == b.channels[1] and a.channels[2] == b.channels[2] and a.channels[3] == b.channels[3]
        and a.customDepth == b.customDepth and a.stencil == b.stencil
end

local function bits(channels)
    return (channels[1] and "1" or "0") .. (channels[2] and "1" or "0") .. (channels[3] and "1" or "0")
end

-- doc.tracks[t] = { mesh = path, bones = { names } }
-- doc.components[i] = { kind, parent, socket, mesh, visible, location, rotation, scale, follow,
--                       physics, shadow, materials = { [slot] = { path, dynamic, scalars, vectors, textures } },
--                       render = nil | { channels = { c0, c1, c2 }, customDepth, stencil },
--                       hiddenSections = nil | { slot, ... }, clothOff = nil | true, animClass = nil | path }
local PARAM_MARGIN = 1024 -- bytes kept free below MAX_BYTES

function Appearance.encode(doc)
    local lines, params = { "v1" }, {}
    local trackIds = {}
    for t in pairs(doc.tracks) do trackIds[#trackIds + 1] = t end
    table.sort(trackIds)
    for _, t in ipairs(trackIds) do
        local track = doc.tracks[t]
        local names = {}
        for i, b in ipairs(track.bones) do names[i] = field(b) end
        lines[#lines + 1] = table.concat({ "B", t, field(track.mesh), #track.bones, table.concat(names, ",") }, ";")
    end
    for i, c in ipairs(doc.components) do
        lines[#lines + 1] = table.concat({
            "C", i, c.kind, c.parent or -1, field(c.socket), field(c.mesh), c.visible and 1 or 0,
            vec(c.location, XYZ), vec(c.rotation, PYR), vec(c.scale, XYZ), c.follow or -1,
            field(c.physics), c.shadow == false and 0 or 1,
        }, ";")
        if c.render and not Appearance.sameRender(c.render, Appearance.DEFAULT_RENDER) then
            lines[#lines + 1] = table.concat({ "R", i, bits(c.render.channels), c.render.customDepth and 1 or 0,
                math.max(0, math.min(255, math.floor(tonumber(c.render.stencil) or 0))) }, ";")
        end
        if c.hiddenSections and #c.hiddenSections > 0 then
            local slots = {}
            for n, slot in ipairs(c.hiddenSections) do
                if n > Appearance.MAX_SLOTS then break end
                slots[#slots + 1] = tostring(math.floor(slot))
            end
            lines[#lines + 1] = table.concat({ "H", i, table.concat(slots, ",") }, ";")
        end
        if c.clothOff then lines[#lines + 1] = table.concat({ "Q", i, 1 }, ";") end
        if c.animClass and c.animClass ~= "" then lines[#lines + 1] = table.concat({ "N", i, field(c.animClass) }, ";") end
        local slots = {}
        for slot in pairs(c.materials or {}) do
            if slot < Appearance.MAX_SLOTS then slots[#slots + 1] = slot end
        end
        table.sort(slots)
        for _, slot in ipairs(slots) do
            local m = c.materials[slot]
            lines[#lines + 1] = table.concat({ "M", i, slot, field(m.path), m.dynamic and 1 or 0 }, ";")
            for _, p in ipairs(m.scalars or {}) do
                params[#params + 1] = table.concat({ "S", i, slot, field(p.name), num(p.value, 4) }, ";")
            end
            for _, p in ipairs(m.vectors or {}) do
                params[#params + 1] = table.concat({ "V", i, slot, field(p.name),
                    num(p.R, 4) .. "," .. num(p.G, 4) .. "," .. num(p.B, 4) .. "," .. num(p.A, 4) }, ";")
            end
            for _, p in ipairs(m.textures or {}) do
                params[#params + 1] = table.concat({ "T", i, slot, field(p.name), field(p.path) }, ";")
            end
        end
    end
    -- Material parameters come last (after every M line, which is all a decoder needs), and only while the blob
    -- stays under the relays' limit: a very rich outfit then loses some parameter values (the defaults show)
    -- instead of its whole appearance being refused.
    local size = 0
    for _, line in ipairs(lines) do size = size + #line + 1 end
    for _, line in ipairs(params) do
        if size + #line + 1 > Appearance.MAX_BYTES - PARAM_MARGIN then break end
        lines[#lines + 1] = line
        size = size + #line + 1
    end
    return table.concat(lines, "\n")
end

local function int(text, lo, hi)
    local v = tonumber(text)
    if not v or v % 1 ~= 0 or v < lo or v > hi then return nil end
    return math.floor(v)
end

-- R, H, Q and N records: what is valid is applied to its part, the rest is ignored.
local function optional(doc, kind, f)
    local c = doc.components[int(f[2], 1, #doc.components) or 0]
    if not c then return end
    if kind == "R" then
        local c0, c1, c2 = (f[3] or ""):match("^([01])([01])([01])$")
        local stencil = int(f[5], 0, 255)
        if c0 and (f[4] == "0" or f[4] == "1") and stencil then
            c.render = { channels = { c0 == "1", c1 == "1", c2 == "1" }, customDepth = f[4] == "1", stencil = stencil }
        end
    elseif kind == "H" then
        local slots, seen = {}, {}
        for _, text in ipairs(split(f[3] or "", ",")) do
            local slot = int(text, 0, Appearance.MAX_SLOTS - 1)
            if not slot or #slots >= Appearance.MAX_SLOTS then return end
            if not seen[slot] then
                seen[slot] = true
                slots[#slots + 1] = slot
            end
        end
        if #slots > 0 then c.hiddenSections = slots end
    elseif kind == "Q" then
        if f[3] == "1" then c.clothOff = true end
    elseif kind == "N" then
        if f[3] and f[3] ~= "" then c.animClass = f[3] end
    end
end

function Appearance.decode(text)
    if type(text) ~= "string" then return nil, "not a string" end
    if #text > Appearance.MAX_BYTES then return nil, "too large" end
    local lines = split(text, "\n")
    if lines[1] ~= "v1" then return nil, "unknown appearance version" end
    local doc = Appearance.newDocument()
    local params = 0
    for n = 2, #lines do
        local f = split(lines[n], ";")
        local kind = f[1]
        if kind == "B" then
            local t = int(f[2], 0, Appearance.MAX_TRACKS - 1)
            local count = int(f[4], 1, Appearance.MAX_BONES)
            if not (t and count and f[3] and f[5]) then return nil, "bad track line " .. n end
            local bones = split(f[5], ",")
            if #bones ~= count then return nil, "bone count mismatch on line " .. n end
            doc.tracks[t] = { mesh = f[3], bones = bones }
        elseif kind == "C" then
            local i = int(f[2], 1, Appearance.MAX_COMPONENTS)
            if not i or i ~= #doc.components + 1 or #f < 13 then return nil, "bad component line " .. n end
            local parent = int(f[4], -1, Appearance.MAX_COMPONENTS)
            local location = parseVec(f[8], XYZ, Appearance.MAX_OFFSET)
            local rotation = parseVec(f[9], PYR, Appearance.MAX_ANGLE)
            local scale = parseVec(f[10], XYZ, 100, 0.001)
            local follow = int(f[11], -1, Appearance.MAX_TRACKS - 1)
            if (f[3] ~= "SK" and f[3] ~= "SM") or not (parent and location and rotation and scale and follow) then
                return nil, "bad component fields on line " .. n
            end
            if parent >= i then return nil, "component " .. i .. " has a later parent" end
            doc.components[i] = {
                kind = f[3], parent = parent, socket = f[5], mesh = f[6], visible = f[7] == "1",
                location = location, rotation = rotation, scale = scale, follow = follow,
                physics = f[12], shadow = f[13] ~= "0", materials = {},
            }
        elseif kind == "R" or kind == "H" or kind == "Q" or kind == "N" then
            -- optional looks of a part: a malformed one is skipped, so a sender newer than us stays visible
            optional(doc, kind, f)
        elseif kind == "M" or kind == "S" or kind == "V" or kind == "T" then
            local i = int(f[2], 1, #doc.components)
            local slot = int(f[3], 0, Appearance.MAX_SLOTS - 1)
            if not (i and slot and f[4]) then return nil, "bad material line " .. n end
            local mats = doc.components[i].materials
            if kind == "M" then
                mats[slot] = { path = f[4], dynamic = f[5] == "1", scalars = {}, vectors = {}, textures = {} }
            else
                local m = mats[slot]
                params = params + 1
                if not m or not f[5] or params > Appearance.MAX_PARAMS * Appearance.MAX_COMPONENTS then
                    return nil, "parameter without material on line " .. n
                end
                if kind == "S" then
                    local v = decimal(f[5])
                    if not v or math.abs(v) > Appearance.MAX_VALUE then return nil, "bad scalar on line " .. n end
                    m.scalars[#m.scalars + 1] = { name = f[4], value = v }
                elseif kind == "V" then
                    local r, g, b, a = f[5]:match("^([^,]+),([^,]+),([^,]+),([^,]+)$")
                    r, g, b, a = decimal(r), decimal(g), decimal(b), decimal(a)
                    if not (r and g and b and a) then return nil, "bad vector on line " .. n end
                    for _, v in ipairs({ r, g, b, a }) do
                        if math.abs(v) > Appearance.MAX_VALUE then return nil, "bad vector on line " .. n end
                    end
                    m.vectors[#m.vectors + 1] = { name = f[4], R = r, G = g, B = b, A = a }
                else
                    m.textures[#m.textures + 1] = { name = f[4], path = f[5] }
                end
            end
        elseif kind ~= "" then
            -- unknown record kinds are skipped so newer senders stay readable
        end
    end
    if not doc.tracks[0] then return nil, "no body track" end
    for i, c in ipairs(doc.components) do
        if c.follow >= 0 and not doc.tracks[c.follow] then return nil, "component " .. i .. " follows a missing track" end
    end
    return doc
end

-- Two documents need different component sets (rebuild) unless only visibility/materials differ.
-- What makes `b` another shape than `a` (the first difference, for the log; 1.2.24), or nil when the shape is the same.
function Appearance.shapeDiff(a, b)
    if not a or not b then return "first look" end
    if #a.components ~= #b.components then return string.format("%d parts -> %d", #a.components, #b.components) end
    for i, ca in ipairs(a.components) do
        local cb = b.components[i]
        for _, f in ipairs({ "kind", "mesh", "parent", "follow", "physics" }) do
            if ca[f] ~= cb[f] then
                local function short(v) return tostring(v):match("([^/%.]+)$") or tostring(v) end
                return string.format("part %d %s: %s -> %s", i, f, short(ca[f]), short(cb[f]))
            end
        end
    end
    for t, ta in pairs(a.tracks) do
        local tb = b.tracks[t]
        if not tb then return "skeleton " .. t .. " gone" end
        if tb.mesh ~= ta.mesh then return "skeleton " .. t .. " mesh changed" end
        if #tb.bones ~= #ta.bones then return "skeleton " .. t .. " bones changed" end
    end
    for t in pairs(b.tracks) do
        if not a.tracks[t] then return "skeleton " .. t .. " added" end
    end
    return nil
end

function Appearance.sameStructure(a, b)
    if not a or not b or #a.components ~= #b.components then return false end
    for i, ca in ipairs(a.components) do
        local cb = b.components[i]
        -- the socket is not structure (1.2.26): a sword drawn or sheathed moves between the back and the hand, and the
        -- copy moves the part there (Puppet:update) instead of being rebuilt (it was, every few seconds in combat)
        if ca.kind ~= cb.kind or ca.mesh ~= cb.mesh or ca.parent ~= cb.parent
            or ca.follow ~= cb.follow or ca.physics ~= cb.physics then
            return false
        end
    end
    for t, ta in pairs(a.tracks) do
        local tb = b.tracks[t]
        if not tb or tb.mesh ~= ta.mesh or #tb.bones ~= #ta.bones then return false end
    end
    for t in pairs(b.tracks) do
        if not a.tracks[t] then return false end
    end
    return true
end

return Appearance
