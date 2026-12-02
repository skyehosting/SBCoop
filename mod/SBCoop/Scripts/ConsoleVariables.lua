-- The engine's console variables, through KismetSystemLibrary: read one as an integer
-- (GetConsoleVariableIntValue) and set one (ExecuteConsoleCommand "name value", run by the local
-- player controller, so it applies like a line typed in the console). Game thread only.
local UObjects = require("UObjects")

local ConsoleVariables = {}
ConsoleVariables.__index = ConsoleVariables

local LIBRARY = "/Script/Engine.Default__KismetSystemLibrary"

---@param env { StaticFindObject: fun(path: string): any, GetPlayerController: fun(): any }
function ConsoleVariables.new(env)
    return setmetatable({ _env = env, _library = nil }, ConsoleVariables)
end

-- (1.2.28) Kept once found valid: a native class's default object lives as long as the game, so it is not asked
-- IsValid twice at every get (AnimationThreading reads 3 variables before every capture). Until it is found, every
-- call looks again, as before.
function ConsoleVariables:_lib()
    if self._library then return self._library end
    local lib = self._env.StaticFindObject(LIBRARY)
    if UObjects.valid(lib) then self._library = lib end
    return self._library
end

-- The same UFunction call as before, without a new closure at each get (1.2.28).
local function readInt(lib, name) return lib:GetConsoleVariableIntValue(name) end

-- The variable's value as an integer, or nil when it cannot be read.
function ConsoleVariables:get(name)
    local lib = self:_lib()
    if not lib then return nil end
    local ok, value = pcall(readInt, lib, name)
    if not ok then return nil end
    return math.tointeger(tonumber(value))
end

-- Hands "name value" to the engine; false when there is no library or player controller yet.
function ConsoleVariables:set(name, value)
    local lib = self:_lib()
    local controller = self._env.GetPlayerController and self._env.GetPlayerController()
    if not lib or not UObjects.valid(controller) then return false end
    local command = string.format("%s %d", name, value)
    return (pcall(function() lib:ExecuteConsoleCommand(controller, command, controller) end))
end

return ConsoleVariables
