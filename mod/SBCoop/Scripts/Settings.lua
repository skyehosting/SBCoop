-- Small key=value settings file the mod writes itself (Mods/SBCoop/settings.txt): your player name,
-- the auto-connect and auto-accept toggles (AutoConnect, AutoAccept), the last host (PeerBook),
-- remembered friends (FriendBook) and the network settings and identity (NetSettings). They survive
-- updates; Config.lua holds defaults only.
-- save() is atomic: settings.txt.tmp is written first, the previous file is kept as settings.txt.bak,
-- then the new one is renamed into place. load() falls back to the .bak when settings.txt is missing,
-- empty or has no name. set(key, nil) removes a key.
local Settings = {}
Settings.__index = Settings

local MAX_KEYS = 256 -- a damaged or hand-edited file cannot grow the table without bound

---@param path string
---@param fs table   { open = io.open, rename = os.rename, remove = os.remove } (tests pass fakes)
---@param log table|nil  Log, for the restored-from-backup warning
function Settings.new(path, fs, log)
    return setmetatable({ _path = path, _fs = fs, _log = log, _values = {}, _mainGood = false }, Settings)
end

local function attempt(fn, ...)
    if type(fn) ~= "function" then return false end
    local ok, result = pcall(fn, ...)
    return ok and result ~= nil and result ~= false, result
end

-- -> the values of a file, or nil when it cannot be opened.
local function readValues(fs, path)
    local opened, file = attempt(fs.open, path, "r")
    if not opened then return nil end
    local values, count = {}, 0
    pcall(function()
        for line in file:lines() do
            local key, value = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
            if key and count < MAX_KEYS then
                if values[key] == nil then count = count + 1 end
                values[key] = value
            end
        end
    end)
    pcall(file.close, file)
    return values
end

local function named(values) return values ~= nil and values.name ~= nil and values.name ~= "" end

function Settings:load()
    local main = readValues(self._fs, self._path)
    if named(main) then
        self._values, self._mainGood = main, true
        return true
    end
    local backup = readValues(self._fs, self._path .. ".bak")
    if named(backup) then
        self._values, self._mainGood = backup, false -- the damaged file is replaced, the .bak kept, at the next save
        if self._log then self._log:warn("settings.txt was missing, empty or had no name: restored from settings.txt.bak") end
        return true
    end
    self._values, self._mainGood = main or {}, main ~= nil
    return main ~= nil
end

function Settings:_text()
    local keys = {}
    for k in pairs(self._values) do keys[#keys + 1] = k end
    table.sort(keys)
    local lines = {}
    for i, k in ipairs(keys) do lines[i] = k .. "=" .. (tostring(self._values[k]):gsub("[\r\n]", " ")) .. "\n" end
    return table.concat(lines)
end

-- Writes settings.txt.tmp, keeps the last good file as settings.txt.bak, renames. -> saved
function Settings:save()
    local fs, path = self._fs, self._path
    local tmp, bak = path .. ".tmp", path .. ".bak"
    local opened, file = attempt(fs.open, tmp, "w")
    if not opened then return false end
    local text = self:_text()
    local wrote = pcall(function() assert(file:write(text)) end)
    local closedOk, closeResult, closeError = pcall(file.close, file)
    if not closedOk or (closeResult == nil and closeError ~= nil) then wrote = false end -- a failed flush
    if not wrote then
        attempt(fs.remove, tmp)
        return false
    end
    if self._mainGood then
        attempt(fs.remove, bak)       -- Windows cannot rename onto an existing file
        attempt(fs.rename, path, bak) -- the last good file becomes the backup
    else
        attempt(fs.remove, path)      -- missing or damaged: the backup stays as it is
    end
    if not attempt(fs.rename, tmp, path) then
        if self._mainGood then attempt(fs.rename, bak, path) end -- put the last good file back
        attempt(fs.remove, tmp)
        return false
    end
    self._mainGood = true
    return true
end

function Settings:get(key) return self._values[key] end
function Settings:set(key, value) self._values[key] = value end

-- The keys that start with `prefix`, sorted (friend_1, friend_2, ...).
function Settings:keys(prefix)
    local out = {}
    for k in pairs(self._values) do
        if k:sub(1, #prefix) == prefix then out[#out + 1] = k end
    end
    table.sort(out)
    return out
end

return Settings
