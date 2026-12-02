-- What the NAT flags of a code or a network check mean for the player (spec 1.2.0 sections 1 and 5).
-- flags byte: bits 0-1 mapping (0 unknown, 1 endpoint-independent, 2 endpoint-dependent, 3 no NAT);
-- bit 2 port kept; bit 3 LAN only (no STUN answer); bits 4-5 filtering (0 unknown, 1 independent,
-- 2 address, 3 address and port). Pure Lua.
local NatVerdict = {}

NatVerdict.PAIR_FAILS = "a direct link will not work for this pair: try another network, let the other one host, "
    .. "or use a VPN"
NatVerdict.RECONNECT_WORKS = "next session you reconnect by yourselves (no codes needed)"
NatVerdict.RECONNECT_CODES = "each session needs a reply code (your routers change ports)"

local MAPPING = {
    [1] = "one public port for every destination",
    [2] = "a new public port for each destination (symmetric NAT)",
    [3] = "no NAT (this PC has a public address)",
}
local FILTERING = {
    [1] = "lets anyone answer",
    [2] = "lets in the addresses you contacted",
    [3] = "lets in only the exact address and port you contacted",
}

-- A flags value (number, or text "53" / "0x35") -> its parts; anything else reads as all unknown.
function NatVerdict.read(flags)
    local n = math.tointeger(tonumber(flags))
    if not n or n < 0 or n > 255 then n = 0 end
    local mapping = n & 3
    return { mapping = mapping, portKept = (n & 4) ~= 0 or mapping == 3, lanOnly = (n & 8) ~= 0,
        filtering = (n >> 4) & 3, known = n ~= 0 }
end

-- "your router: ..." for the console.
function NatVerdict.router(flags)
    local f = NatVerdict.read(flags)
    if f.lanOnly then return "no STUN server answered: codes work on your own network only (is the internet up?)" end
    local parts = { MAPPING[f.mapping] or "mapping not measured yet" }
    if f.mapping == 1 or f.mapping == 2 then parts[#parts + 1] = f.portKept and "keeps your port" or "changes your port" end
    parts[#parts + 1] = FILTERING[f.filtering] or "filtering not measured (coop_netcheck)"
    return "your router: " .. table.concat(parts, ", ")
end

-- The host filters by address and port and the joiner's mapping depends on the destination.
function NatVerdict.pairFails(hostFlags, ownFlags)
    local host, own = NatVerdict.read(hostFlags), NatVerdict.read(ownFlags)
    return host.filtering == 3 and own.mapping == 2
end

-- Whether remembered friends reconnect next session by themselves: "works", "codes", or nil when
-- a side is not measured. Works when both sides keep ports, or the host filters by address or less.
function NatVerdict.reconnect(hostFlags, ownFlags)
    local host, own = NatVerdict.read(hostFlags), NatVerdict.read(ownFlags)
    if host.lanOnly or own.lanOnly or host.mapping == 0 or own.mapping == 0 then return nil end
    if (host.portKept and own.portKept) or host.filtering == 1 or host.filtering == 2 then return "works" end
    return "codes"
end

function NatVerdict.reconnectText(hostFlags, ownFlags)
    local verdict = NatVerdict.reconnect(hostFlags, ownFlags)
    if verdict == "works" then return NatVerdict.RECONNECT_WORKS end
    if verdict == "codes" then return NatVerdict.RECONNECT_CODES end
    return nil
end

return NatVerdict
