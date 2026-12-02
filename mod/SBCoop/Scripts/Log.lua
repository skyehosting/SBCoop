-- Prefixed logging to the UE4SS console/log, with once-only warnings for per-frame code paths.
-- An optional filter rewrites every line before it is printed (the mod passes CodeText.forLog, so
-- UE4SS.log never holds a full invite or reply code, nor a full IP address).
local Log = {}
Log.__index = Log

local MAX_ONCE_KEYS = 256 -- keys can come from network data: never let the set grow without bound

---@param prefix string
---@param printer fun(text: string)|nil
---@param debugEnabled boolean|nil
---@param filter (fun(text: string): string)|nil
function Log.new(prefix, printer, debugEnabled, filter)
    return setmetatable({
        _prefix = prefix,
        _print = printer or print,
        _debug = debugEnabled == true,
        _filter = filter,
        _once = {},
        _onceCount = 0,
    }, Log)
end

local function format(fmt, ...)
    if select("#", ...) == 0 then return tostring(fmt) end
    local ok, text = pcall(string.format, fmt, ...)
    return ok and text or tostring(fmt)
end

function Log:_emit(text)
    if self._filter then
        local ok, filtered = pcall(self._filter, text)
        text = ok and tostring(filtered) or "(a line that could not be made safe to log)"
    end
    self._print(self._prefix .. text .. "\n")
end

function Log:info(fmt, ...)
    self:_emit(format(fmt, ...))
end

function Log:warn(fmt, ...)
    self:_emit("WARNING: " .. format(fmt, ...))
end

function Log:debug(fmt, ...)
    if self._debug then self:_emit("[debug] " .. format(fmt, ...)) end
end

-- Logs a warning the first time `key` is seen; later calls with the same key are silent.
-- After MAX_ONCE_KEYS distinct keys, further new keys stay silent.
function Log:warnOnce(key, fmt, ...)
    if self._once[key] or self._onceCount >= MAX_ONCE_KEYS then return end
    self._once[key] = true
    self._onceCount = self._onceCount + 1
    self:warn(fmt, ...)
end

function Log:onceKeys()
    return self._onceCount
end

function Log:setDebug(enabled)
    self._debug = enabled == true
end

return Log
