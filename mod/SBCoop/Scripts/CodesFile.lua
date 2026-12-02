-- Mods/SBCoop/codes.txt: the latest invite and reply codes, to copy by hand (spec 1.2.0 section 7).
-- It is git-ignored and never packaged; codes are keys. Each write keeps the other code's line.
local CodeText = require("CodeText")

local CodesFile = {}
CodesFile.__index = CodesFile

local HEADER = "# SBCoop codes. They are keys: give your invite code only to the friends you want in "
    .. "(coop_invite new makes a new one)."

---@param path string
---@param fs table  { open = io.open } (tests pass a fake)
---@param log table Log
function CodesFile.new(path, fs, log)
    return setmetatable({ _path = path, _fs = fs, _log = log, _codes = nil }, CodesFile)
end

function CodesFile:_load()
    if self._codes then return self._codes end
    self._codes = {}
    local ok, file = pcall(self._fs.open, self._path, "r")
    if not ok or not file then return self._codes end
    pcall(function()
        local n = 0
        for line in file:lines() do
            n = n + 1
            if n > 16 then break end
            local key, code = line:match("^(%a+)=(%S*)$")
            if (key == "invite" or key == "reply") and CodeText.usable(code) then self._codes[key] = code end
        end
    end)
    pcall(file.close, file)
    return self._codes
end

-- kind: "invite" or "reply". Written only when it changed. -> written
function CodesFile:set(kind, code)
    local codes = self:_load()
    if codes[kind] == code then return true end
    codes[kind] = code
    local ok, file = pcall(self._fs.open, self._path, "w")
    if not ok or not file then
        self._log:warnOnce("codes.txt", "cannot write Mods/SBCoop/codes.txt; the codes are on the console only")
        return false
    end
    local wrote = pcall(function()
        assert(file:write(HEADER, "\n", "invite=", codes.invite or "", "\n", "reply=", codes.reply or "", "\n"))
    end)
    pcall(file.close, file)
    return wrote
end

function CodesFile:get(kind) return self:_load()[kind] end

return CodesFile
