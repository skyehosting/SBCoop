-- The text side of invite and reply codes (spec 1.2.0 sections 1, 7 and 10), for the console and
-- the log: a typed code (UE4SS splits console input on spaces, so every parameter is joined with no
-- separator), its kind from the prefix, the redaction UE4SS.log gets (SBJ1-...-XXXX: the last 4
-- characters only) and IP masking (a.b.x.x) for automatic texts and the log. Pure Lua.
local CodeText = { MAX_CODE = 96 }

-- The text of a typed code: all console parameters joined with no separator, spaces dropped.
function CodeText.join(params)
    local parts = {}
    for i, p in ipairs(params or {}) do parts[i] = tostring(p) end
    return (table.concat(parts):gsub("%s+", ""))
end

-- Pasted text without a leading console command: "coop_join SBJ1-..." (what the host copies since 1.2.18, or a
-- line copied from chat) -> "SBJ1-...". Other text is returned as it is (nil stays nil).
local COMMANDS = { coop_join = true, connect = true, coop_accept = true }
function CodeText.withoutCommand(text)
    if type(text) ~= "string" then return text end
    local word, rest = text:match("^%s*(%S+)%s+(.-)%s*$")
    if word and COMMANDS[word:lower()] then return rest end
    return text
end

-- "invite" or "reply" from the prefix (SBJ<n> / SBA<n>, any case, O/I/L read as 0/1 like the DLL's
-- decoder), and the version digit; nil for anything else.
function CodeText.kind(text)
    local head = tostring(text or ""):upper():gsub("[%s%-]", ""):sub(1, 4):gsub("O", "0"):gsub("[IL]", "1")
    local letter, version = head:match("^SB([JA])(%d)$")
    if not letter then return nil end
    return letter == "J" and "invite" or "reply", tonumber(version)
end

-- Whether the text can be handed to the DLL as a code: a known prefix, code characters, bounded.
function CodeText.usable(text)
    return type(text) == "string" and #text >= 10 and #text <= CodeText.MAX_CODE and text:match("^[%w%-]+$") ~= nil
        and CodeText.kind(text) ~= nil
end

-- "SBJ1-ABCDEF-...-XYZ" -> "SBJ1-...-" .. the last 4 code characters. Any case, dashes optional.
function CodeText.redactCodes(text)
    return (tostring(text or ""):gsub("([Ss][Bb][JjAa]%d)([%w%-]*)", function(prefix, rest)
        local chars = rest:gsub("%-", "")
        if #chars < 8 then return nil end -- too short for a code: kept
        return prefix:upper() .. "-...-" .. chars:sub(-4):upper()
    end))
end

-- "203.0.113.7" -> "203.0.x.x" (a trailing sentence dot is kept; version numbers are left alone).
local function maskV4(run)
    local body, tail = run:match("^(.-)(%.*)$")
    local a, b, c, d = body:match("^(%d%d?%d?)%.(%d%d?%d?)%.(%d%d?%d?)%.(%d%d?%d?)$")
    if not a then return nil end
    for _, part in ipairs({ a, b, c, d }) do
        if tonumber(part) > 255 then return nil end
    end
    return a .. "." .. b .. ".x.x" .. tail
end

-- "2001:db8::1" -> "2001:x:x". Needs "::" or at least three colons, so times (10:30) stay.
local function maskV6(run)
    local colons = select(2, run:gsub(":", ""))
    if colons < 2 or (colons < 3 and not run:find("::", 1, true)) or not run:find("%x") then return nil end
    return (run:match("^(%x*)")) .. ":x:x"
end

function CodeText.maskIps(text)
    local masked = tostring(text or ""):gsub("%d[%d%.]*", maskV4)
    masked = masked:gsub("[%x:]*:[%x:]*", maskV6)
    return masked
end

-- 1.2.26: room codes (sbr-0123456789ab, or a name given to coop_room join) are the only key to a private room:
-- "...-" plus their last 4 characters, wherever the mod's messages name a room.
local function redactRoom(lead, name)
    return lead .. "...-" .. name:sub(-4)
end

function CodeText.redactRooms(text)
    local out = tostring(text or ""):gsub("([Ss][Bb][Rr]%-)(%x+)", function(_, hex) return "sbr-...-" .. hex:sub(-4) end)
    for _, lead in ipairs({ "in room ", "your room: ", "coop_room join " }) do
        out = out:gsub("(" .. lead:gsub("%p", "%%%0") .. ")([%w%-_]+)", function(l, name)
            if name:sub(1, 4) == "sbr-" or name == "<code>" then return nil end
            return redactRoom(l, name)
        end)
    end
    return out
end

-- What UE4SS.log gets: codes and room codes redacted, addresses masked.
function CodeText.forLog(text)
    return CodeText.maskIps(CodeText.redactRooms(CodeText.redactCodes(text)))
end

-- The DLL's typed decode errors (section 1) for the player. side: "join" (coop_join, connect) or
-- "accept" (coop_accept).
local EXPLAIN = {
    { "mistyped", "that code has a typo: check it letter by letter, or copy it and type paste instead" },
    { "newer_version", "that code comes from a newer SBCoop: update the mod" },
    { "tag_mismatch", "that reply code was made for another invite: they coop_join your current invite "
        .. "(coop_invite shows it) and send you the new reply code" },
    { "bad_address", "that code holds an address that cannot be used: ask for a new one" },
    { "own_endpoint", "that reply code names your own address: the reply code to accept is the one your friend sends you" },
    { "unreachable", "that reply code holds no address you can reach: they check their internet connection and "
        .. "coop_join again" },
    { "busy", "8 friends are being let in at once already: try again in a minute" },
}

function CodeText.explain(err, side)
    err = tostring(err or "")
    if err:find("wrong_kind", 1, true) then
        if side == "accept" then
            return "that is an invite code: your friend types coop_join with it and sends you their reply code"
        end
        return "that is a reply code: send it to the host, who types coop_accept with it"
    end
    for _, entry in ipairs(EXPLAIN) do
        if err:find(entry[1], 1, true) then return entry[2] end
    end
    return nil
end

return CodeText
