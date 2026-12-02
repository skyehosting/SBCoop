-- The engine's current frame, as a value that changes once per rendered frame: KismetSystemLibrary:GetFrameCount
-- (GFrameCounter), or else the world's real time (GameplayStatics:GetRealTimeSeconds, which the engine advances once
-- per frame). FrameHook runs the frame work once per value, however many of the game's functions it hooked run in it.
local UObjects = require("UObjects")

local EngineFrame = {}
EngineFrame.__index = EngineFrame

---@param deps { kismet: fun(): any, statics: fun(): any, controller: fun(): any }
function EngineFrame.new(deps)
    return setmetatable({ _d = deps, _counter = nil }, EngineFrame)
end

-- The current frame; nil when unknown.
function EngineFrame:current()
    if self._counter ~= false then
        local lib = self._d.kismet()
        local ok, count = pcall(function() return lib:GetFrameCount() end)
        if ok and type(count) == "number" then
            self._counter = true
            return count
        end
        if self._counter == nil then self._counter = false end -- no GetFrameCount in this game: the world's time
    end
    local statics, controller = self._d.statics(), self._d.controller()
    if not UObjects.valid(controller) then return nil end
    local ok, seconds = pcall(function() return statics:GetRealTimeSeconds(controller) end)
    return ok and type(seconds) == "number" and seconds or nil
end

return EngineFrame
