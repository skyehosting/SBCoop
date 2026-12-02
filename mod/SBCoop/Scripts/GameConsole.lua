-- Messages for the player that no command asked for ("automatic texts"), shown in the in-game console
-- and logged. Writes through PlayerController:ClientMessage, which UE4 prints to the viewport console.
--   * IP addresses are masked (a.b.x.x) on the console, except the host's own public address (sayUnmasked);
--     UE4SS.log always gets them masked and codes redacted (Log's filter).
--   * Every console line is at most 200 characters, the prefix included: longer texts are split.
--   * Lines said before the in-game console exists (the first ticks after launch) wait, at most 32,
--     and are shown once it does; the log has them at once.
local CodeText = require("CodeText")

local GameConsole = {}
GameConsole.__index = GameConsole

local PREFIX = "[SBCoop] "
GameConsole.MAX_LINE = 200
local MAX_TEXT = GameConsole.MAX_LINE - #PREFIX
local MAX_WAITING = 32
local RETRY_MS = 500

---@param getController fun(): any  returns the local PlayerController (PlayerLookup:controller)
---@param objects table             UObjects (for the FName parameter)
---@param log table                 Log
function GameConsole.new(getController, objects, log)
    return setmetatable({ _getController = getController, _objects = objects, _log = log, _waiting = {},
        _triedAt = nil }, GameConsole)
end

local function format(fmt, ...)
    if select("#", ...) == 0 then return tostring(fmt) end
    local ok, text = pcall(string.format, fmt, ...)
    return ok and text or tostring(fmt)
end

-- Splits text into lines of at most `limit` characters, at a space where there is one; the
-- continuation lines start with two spaces.
function GameConsole.split(text, limit)
    text = tostring(text or ""):gsub("[\r\n]", " ")
    local lines = {}
    while #text > limit do
        local cut = limit
        local space = text:sub(1, limit + 1):match(".*() ")
        if space and space > limit // 2 then cut = space - 1 end
        lines[#lines + 1] = text:sub(1, cut)
        text = "  " .. text:sub(cut + 1):gsub("^%s+", "")
    end
    lines[#lines + 1] = text
    return lines
end

local function valid(object)
    if object == nil then return nil end -- unknown: not a reason to wait
    local ok, result = pcall(function() return object:IsValid() end)
    if not ok then return nil end
    return result == true
end

-- The controller when the in-game console exists, else nil. A link of Player -> ViewportClient ->
-- ViewportConsole (made by ConsoleEnablerMod) that is there but not valid means "not yet"; one that
-- cannot be read does not hold the messages back.
function GameConsole:_console()
    local ok, controller = pcall(self._getController)
    if not ok or controller == nil or valid(controller) ~= true then return nil end
    local object = controller
    for _, field in ipairs({ "Player", "ViewportClient", "ViewportConsole" }) do
        local read, nextObject = pcall(function() return object[field] end)
        if not read or nextObject == nil then return controller end
        local state = valid(nextObject)
        if state == false then return nil end
        if state == nil then return controller end
        object = nextObject
    end
    return controller
end

function GameConsole:_write(controller, line)
    local shown = pcall(function() controller:ClientMessage(PREFIX .. line, self._objects:name("None"), 0.0) end)
    if not shown then self._log:warnOnce("console", "cannot write to the in-game console; messages go to UE4SS.log only") end
end

function GameConsole:say(fmt, ...)
    self:_show(CodeText.maskIps(format(fmt, ...)))
end

-- A line whose addresses the player asked to see whole (the host's own public address, 1.2.18): the in-game
-- console shows it as it is; UE4SS.log still gets it masked (the log's own filter).
function GameConsole:sayUnmasked(fmt, ...)
    self:_show(format(fmt, ...))
end

function GameConsole:_show(text)
    local controller = nil
    for _, line in ipairs(GameConsole.split(text, MAX_TEXT)) do
        self._log:info("%s", line)
        if #self._waiting == 0 and controller == nil then controller = self:_console() end
        if controller and #self._waiting == 0 then
            self:_write(controller, line)
        else
            if #self._waiting >= MAX_WAITING then table.remove(self._waiting, 1) end
            self._waiting[#self._waiting + 1] = line
        end
    end
end

-- Runs every tick: shows the waiting lines once the console exists (checked every 0.5 s).
function GameConsole:flush(now)
    if #self._waiting == 0 or (self._triedAt and now - self._triedAt < RETRY_MS) then return end
    self._triedAt = now
    local controller = self:_console()
    if not controller then return end
    local waiting = self._waiting
    self._waiting = {}
    for _, line in ipairs(waiting) do self:_write(controller, line) end
end

function GameConsole:waiting() return #self._waiting end

return GameConsole
