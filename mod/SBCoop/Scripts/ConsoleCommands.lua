-- The console commands (type them in the in-game console, opened with F10 or ~). Replies go to the
-- in-game console in full and to UE4SS.log through Log's filter (codes redacted, IPs masked); every
-- reply line is at most 200 characters. The invite commands live in InviteCommands.
local GameConsole = require("GameConsole")
local InviteCommands = require("InviteCommands")
local Protocol = require("Protocol")
local KeyBinds = require("KeyBinds")

local ConsoleCommands = {}
ConsoleCommands.__index = ConsoleCommands

local HELP = {
    "SBCoop commands:",
    "  host [port]                  host a session here (default port %d); friends join with your invite code",
    "  coop_hub                     join the mod's public hub (also: coop_join hub, connect hub)",
    "  coop_room [new|join <code>|leave]  a private room on the hub or a dedicated relay: only its members see you",
    "  coop_invite [new]            show and copy your invite code; new makes a new one (the old one stops working)",
    "  coop_join <code>|paste       join a host with their invite code (paste: take it from the clipboard)",
    "  connect <ip>[:port]|<code>   join a host by address (LAN, VPN, a dedicated relay) or by invite code",
    "  connect paste                join with the invite code you copied (same as coop_join paste)",
    "  coop_accept <reply>|paste    as the host: let in the friend who sent you this reply code",
    "  coop_autoaccept [on|off]     as the host: copying a friend's reply code lets them in (on by default)",
    "  coop_code                    copy your current code (the reply code while joining, else your invite)",
    "  coop_netcheck                check what your router does with direct links",
    "  coop_disconnect              leave the session (also: leave); the host ends it for everyone",
    "  coop_stophost                end your session: every player is told to leave, nobody retries",
    "  coop_reconnect               join your last host again",
    "  coop_autoconnect [on|off]    join your last host at launch (on by default; no word: show it)",
    "  coop_forget <name>|all       forget a remembered friend or your last host (all: everyone)",
    "  coop_admission [invite|open] who may join your host: invite codes (the default) or anyone",
    "  coop_status                  connection, invite, friends, level, traffic and who is visible",
    "  coop_name <name>             the name others see (saved)",
    "  coop_mirror                  show a copy of yourself next to you (test without a friend)",
    "  coop_outfit [game|worn]      what others see: the game's equipped outfit (default) or what you wear (mods)",
    "  coop_cutscene [hide|show]    in your cutscenes the other players are hidden (default) or stay shown",
    "  tp [<number>|<name>|back|cancel]  jump to a player (also coop_tp; tp alone lists them, 0 = the host); back undoes",
    "  tp check [<number>|<name>]   dry run: what a travel to that player's level would do (nothing travels)",
    "  coop_soundprobe [seconds]    record how the game plays Eve's sounds to Mods/SBCoop/soundprobe.txt (reads only)",
    "  coop_enemies [on|off]        see the enemies a nearby friend fights, as copies (off by default; saved)",
    "  coop_enemykey <key>|none|list  a key that toggles enemy streaming: num_0 to num_9, F1-F12, PAGE_UP... (saved)",
    "  coop_enemyrange friend|enemy <metres>  how near a friend must be, and their enemies to them (20 m; saved)",
    "  coop_enemyopacity <0-100>    how friends' enemies are drawn: 100 as they are (default), 0 hidden (saved)",
    "  coop_enemyprobe [seconds]    record how the game marks enemies fighting you to Mods/SBCoop/enemyprobe.txt (reads only)",
    "  coop_perflog [seconds|off]   record frame times (the mod's share and the system's) to Mods/SBCoop/perflog.txt",
    "  coop_dump                    write what the mod sees on your character to Mods/SBCoop/coop_dump.txt",
    "  coop_debug                   toggle extra logging",
    "  coop_help                    this list",
}

-- (1.3.0) deps.interest(): after any change of enemy streaming's switch or ranges, tells the relay at once (B, through
-- EnemyStream:syncInterest; Bootstrap's closure does nothing while offline). deps.perf: PerfLog (coop_perflog).
---@param deps { session, autoConnect, autoAccept, invite: table, dump, log, config, dumpPath: string, outfit: table|nil, broadcast: table|nil, cutscene: table|nil, avatar: table|nil, controller: (fun(): any)|nil, teleport: table|nil, soundProbe: table|nil, copy: (fun(text: string): boolean)|nil, enemies: table|nil, keyBinds: table|nil, enemyProbe: table|nil, interest: (fun())|nil, perf: table|nil }
function ConsoleCommands.new(deps)
    return setmetatable({ _d = deps }, ConsoleCommands)
end

local function reply(ar, log, lines)
    if type(lines) == "string" then lines = { lines } end
    for _, text in ipairs(lines) do
        for _, line in ipairs(GameConsole.split(text, GameConsole.MAX_LINE)) do
            log:info("%s", line)
            if ar then pcall(function() ar:Log(line) end) end
        end
    end
end

ConsoleCommands.OPACITY_USAGE = "usage: coop_enemyopacity <0-100>  (0 hides friends' enemies, 100 shows them)"
-- (1.3.0) said once a session, at the first partial opacity while the enemies' fade parameter is unknown
ConsoleCommands.FADE_UNKNOWN = "partial transparency needs the enemy material read: run coop_enemyprobe 60 during a "
    .. "fight and send enemyprobe.txt; 0 hides, 100 shows"

function ConsoleCommands:_handlers()
    local d = self._d
    local s = d.session
    -- (1.3.0) enemy streaming's switch or a range changed: the relay hears it now (B), not at the next compare
    local function interestChanged()
        if d.interest then pcall(d.interest) end
    end
    local h = d.invite:handlers()
    h.host = function(params)
        local port = d.config.DefaultPort
        if params[1] then
            port = tonumber(params[1])
            if not port or port < 1 or port > 65535 or port % 1 ~= 0 then return "usage: host [port 1-65535]" end
        end
        local _, message = s:host(math.floor(port))
        return message
    end
    h.connect = function(params)
        if params[1] and params[1]:lower() == "hub" and not params[2] then
            local _, message = s:hub()
            return message
        end
        if InviteCommands.isCode(params) or InviteCommands.isPaste(params) then return d.invite:join(params) end
        local text = params[1]
        if params[2] and text and not text:find(":", 1, true) then text = text .. ":" .. params[2] end
        local host, port = Protocol.parseAddress(text, d.config.DefaultPort)
        if not host then return "usage: connect <ip>[:port] or connect <invite code>  (" .. tostring(port) .. ")" end
        local _, message = s:connect(host, port)
        return message
    end
    h.coop_disconnect = function()
        local _, message = s:disconnect()
        return message
    end
    h.coop_stophost = function()
        local _, message = s:stopHost()
        return message
    end
    h.coop_reconnect = function()
        local _, message = d.autoConnect:reconnect()
        return message
    end
    h.coop_autoconnect = function(params)
        local choice = params[1] and params[1]:lower()
        if not choice then return d.autoConnect:describe() end
        if choice ~= "on" and choice ~= "off" then return "usage: coop_autoconnect [on|off]" end
        return d.autoConnect:set(choice == "on")
    end
    h.coop_autoaccept = function(params)
        local choice = params[1] and params[1]:lower()
        if not choice then return d.autoAccept:describe() end
        if choice ~= "on" and choice ~= "off" then return "usage: coop_autoaccept [on|off]" end
        return d.autoAccept:set(choice == "on")
    end
    h.coop_status = function() return s:status() end
    h.coop_name = function(params)
        if not params[1] then return "usage: coop_name <name>" end
        return "your name is now '" .. s:setName(table.concat(params, " ")) .. "'"
    end
    h.coop_mirror = function()
        return s:toggleMirror() and "mirror on: a copy of you appears to your right" or "mirror off"
    end
    h.coop_outfit = function(params)
        if not d.outfit then return "the outfit choice is not available" end
        local choice = params[1] and params[1]:lower()
        if choice ~= nil and choice ~= "game" and choice ~= "worn" then return "usage: coop_outfit [game|worn]" end
        if choice then
            d.outfit:setEnabled(choice == "game")
            if d.broadcast then d.broadcast:refreshLook() end
        end
        return d.outfit:describe()
    end
    h.coop_cutscene = function(params)
        if not d.cutscene then return "cutscene hiding is not available" end
        local choice = params[1] and params[1]:lower()
        if choice ~= nil and choice ~= "hide" and choice ~= "show" then return "usage: coop_cutscene [hide|show]" end
        if choice then d.cutscene:setEnabled(choice == "hide") end
        return d.cutscene:describe(d.avatar and d.avatar:character(), d.controller and d.controller())
    end
    h.tp = function(params)
        if not d.teleport then return "tp is not available" end
        return d.teleport:command(params)
    end
    h.coop_tp = h.tp
    h.coop_hub = function()
        local _, message = s:hub()
        return message
    end
    h.coop_room = function(params)
        return s:room(params, d.copy)
    end
    h.coop_soundprobe = function(params)
        if not d.soundProbe then return "the sound probe is not available" end
        return d.soundProbe:start(params[1])
    end
    h.coop_enemies = function(params)
        if not d.enemies then return "enemy streaming is not available" end
        local choice = params[1] and params[1]:lower()
        if choice ~= nil and choice ~= "on" and choice ~= "off" then return "usage: coop_enemies [on|off]" end
        if choice then
            d.enemies:setEnabled(choice == "on")
            interestChanged()
        end
        return d.enemies:describe()
    end
    h.coop_enemykey = function(params)
        if not (d.enemies and d.keyBinds) then return "key binds are not available" end
        local text = params[1]
        if not text then return "usage: coop_enemykey <key>|none|list  (now: " .. (d.enemies:key() or "none") .. ")" end
        if text:lower() == "none" then
            d.keyBinds:unbind()
            d.enemies:setKey(nil)
            return "the enemy streaming key is unbound"
        end
        if text:lower() == "list" then
            return "keys you can bind: " .. table.concat(d.keyBinds:names(), " ")
        end
        local name, why = d.keyBinds:bind(text)
        if not name then return "failed: " .. why .. " (use " .. KeyBinds.HINT .. ")" end
        d.enemies:setKey(name)
        return "successfully bound " .. name .. ": it toggles enemy streaming (saved)"
    end
    h.coop_enemyrange = function(params)
        if not d.enemies then return "enemy streaming is not available" end
        if not params[1] then return d.enemies:describe() end
        local which = params[1]:lower()
        local metres, why = d.enemies:setRange(which, params[2])
        if not metres then return why end
        interestChanged()
        return string.format("%s range: %g m (saved)", which, metres)
    end
    -- (1.3.0) how friends' enemy copies are drawn (spec 1.3.0 section 2); the copies take it at their next tick
    h.coop_enemyopacity = function(params)
        if not d.enemies then return "enemy streaming is not available" end
        local text = params[1]
        local function describe(v)
            if v == 0 then return "enemy copies: opacity 0 (not drawn, no shadow; saved)" end
            if v == 100 then return "enemy copies: opacity 100 (drawn as they are; saved)" end
            return string.format("enemy copies: opacity %d (saved)", v)
        end
        if not text then return describe(d.enemies:opacity()) end
        if not text:match("^%d+$") then return ConsoleCommands.OPACITY_USAGE end
        local v = d.enemies:setOpacity(text)
        if not v then return ConsoleCommands.OPACITY_USAGE end
        local param = d.config.EnemyFadeParameter
        if v > 0 and v < 100 and (type(param) ~= "string" or param == "") and not self._fadeSaid then
            self._fadeSaid = true
            return { describe(v), ConsoleCommands.FADE_UNKNOWN }
        end
        return describe(v)
    end
    h.coop_enemyprobe = function(params)
        if not d.enemyProbe then return "the enemy probe is not available" end
        return d.enemyProbe:start(params[1])
    end
    h.coop_perflog = function(params)
        if not d.perf then return "the perf log is not available" end
        return d.perf:command(params)
    end
    h.coop_dump = function()
        local ok, result = d.dump:write(d.dumpPath)
        return ok and ("wrote " .. result) or ("could not write the dump: " .. tostring(result))
    end
    h.coop_debug = function()
        d.config.Debug = not d.config.Debug
        d.log:setDebug(d.config.Debug)
        return "debug logging " .. (d.config.Debug and "on" or "off")
    end
    h.coop_help = function()
        local lines = {}
        for i, line in ipairs(HELP) do lines[i] = i == 2 and string.format(line, d.config.DefaultPort) or line end
        return lines
    end
    h.coop_host, h.coop_connect, h.leave = h.host, h.connect, h.coop_disconnect
    return h
end

-- Registers every command through `register` (RegisterConsoleCommandGlobalHandler).
function ConsoleCommands:register(register)
    for name, handler in pairs(self:_handlers()) do
        register(name, function(_, parameters, ar)
            local params = {}
            for i, p in ipairs(parameters or {}) do params[i] = tostring(p) end
            local ok, result = pcall(handler, params)
            reply(ar, self._d.log, ok and result or ("error: " .. tostring(result)))
            return true -- handled: nothing else should run this command
        end)
    end
end

return ConsoleCommands
