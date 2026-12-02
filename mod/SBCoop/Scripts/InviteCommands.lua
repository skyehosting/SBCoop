-- The invite-joining console commands (spec 1.2.0 section 10), registered by ConsoleCommands:
--   coop_invite [new], coop_join <code>|paste (and connect <invite code>), coop_accept <reply>|paste,
--   coop_code, coop_netcheck, coop_forget <name>|all, coop_admission [invite|open].
-- A code is every parameter joined with no separator (UE4SS splits console input on spaces); "paste"
-- reads the clipboard once, on the typed command.
local CodeText = require("CodeText")
local HostInvites = require("HostInvites")
local Protocol = require("Protocol")

local InviteCommands = {}
InviteCommands.__index = InviteCommands

---@param deps { session, invites, join, netCheck, net, peers, connection, clipboard, native }
function InviteCommands.new(deps)
    return setmetatable({ _d = deps }, InviteCommands)
end

-- Whether connect's parameters hold a code (an invite, or a reply typed there by mistake).
function InviteCommands.isCode(params)
    return CodeText.kind(CodeText.join(params)) ~= nil
end

-- Whether connect's parameters are the word paste (connect paste = coop_join paste).
function InviteCommands.isPaste(params)
    return CodeText.join(params):lower() == "paste"
end

function InviteCommands:_hosting()
    local running, _, _, closing = self._d.native:hostInfo()
    return running == true and not closing
end

-- The typed code, or the clipboard's text for "paste". -> code | nil, the reply
function InviteCommands:_codeFrom(params)
    local text = CodeText.join(params)
    if text == "" then return nil end
    if text:lower() ~= "paste" then return text end
    if not self._d.native:hasInvites() then return nil, self._d.native.MISSING end
    local pasted = CodeText.withoutCommand(self._d.clipboard:paste())
    if not pasted or CodeText.join({ pasted }) == "" then return nil, "the clipboard holds no text: copy the code first" end
    return CodeText.join({ pasted })
end

-- coop_join <code>|paste, and connect <invite code>.
function InviteCommands:join(params)
    if CodeText.join(params):lower() == "hub" then -- coop_join hub: the mod's public hub (1.2.26)
        local _, message = self._d.session:hub()
        return message
    end
    local code, problem = self:_codeFrom(params)
    if not code then return problem or "usage: coop_join <invite code>  (or: coop_join paste)" end
    local _, message = self._d.session:joinCode(code, false, nil, true)
    return message
end

function InviteCommands:invite(params)
    local word = params[1] and params[1]:lower()
    if word and word ~= "new" then return "usage: coop_invite [new]" end
    return self._d.invites:invite(word == "new", self:_hosting())
end

function InviteCommands:accept(params)
    if not params[1] then return "usage: coop_accept <reply code>  (or: coop_accept paste)" end
    if not self:_hosting() then return self._d.invites:accept(nil, false) end
    local code, problem = self:_codeFrom(params)
    if not code then return problem end
    return self._d.invites:accept(code, true)
end

-- coop_code: copies the code that matters now (the reply code while joining, else the invite).
function InviteCommands:code()
    local d = self._d
    if not d.native:hasInvites() then return d.native.MISSING end
    local code, what = d.join:replyCode(), "reply code"
    if not code then code, what = d.invites:currentCode(), "invite code" end
    if not code then return "no code yet: host makes your invite code, coop_join makes your reply code" end
    -- an invite goes out as the friend's whole command line (1.2.18); a reply code stays bare for auto-accept
    local copied = d.clipboard:copy(what == "invite code" and HostInvites.joinLine(code) or code)
    return string.format("your %s: %s %s", what, code, copied and "(copied)" or "(not copied: type it from this line)")
end

function InviteCommands:netcheck()
    return self._d.netCheck:start(self._d.native:now())
end

-- coop_forget <name>|all: remembered friends (and their knocks) and the last host.
function InviteCommands:forget(params)
    if not params[1] then return "usage: coop_forget <name>|all" end
    local d = self._d
    local name = table.concat(params, " ")
    local lines = {}
    local gone = d.invites:forget(name)
    if #gone > 0 then
        local names = {}
        for i, f in ipairs(gone) do names[i] = f.name end
        lines[#lines + 1] = string.format("forgot %d friend(s): %s", #gone, table.concat(names, ", "))
    end
    local host
    if name:lower() == "all" then
        local last = d.peers:lastHost()
        host = last and d.peers:clearLastHost() and last
    else
        host = d.peers:forgetNamed(name)
    end
    if host then
        lines[#lines + 1] = "forgot your last host: auto-connect has nobody to join until you join someone"
        local target = d.connection:target()
        if target and target.auto and not d.connection:id() then d.connection:forget() end
    end
    if #lines == 0 then return "nobody called '" .. Protocol.cleanName(name) .. "' is remembered (coop_status lists them)" end
    return lines
end

function InviteCommands:admission(params)
    local d = self._d
    if not d.native:hasInvites() then return d.native.MISSING end
    local word = params[1] and params[1]:lower()
    if not word then
        if d.net:admission() == "open" then
            return "admission: open (anyone who knows your address joins; coop_admission invite turns codes on)"
        end
        return "admission: invite (players need your invite code; remembered friends and your own network get in)"
    end
    if word ~= "invite" and word ~= "open" then return "usage: coop_admission [invite|open]" end
    local ok, err = d.net:setAdmission(word)
    local reply = word == "open" and "admission: open (saved): anyone who knows your address can join, as in 1.1.0"
        or "admission: invite (saved): players need your invite code"
    if not ok then reply = reply .. " (the DLL did not take it now: " .. tostring(err) .. "; it applies when you host)" end
    return reply
end

-- name -> handler(params) for ConsoleCommands.
function InviteCommands:handlers()
    return {
        coop_invite = function(p) return self:invite(p) end,
        coop_join = function(p) return self:join(p) end,
        coop_accept = function(p) return self:accept(p) end,
        coop_code = function() return self:code() end,
        coop_netcheck = function() return self:netcheck() end,
        coop_forget = function(p) return self:forget(p) end,
        coop_admission = function(p) return self:admission(p) end,
    }
end

return InviteCommands
