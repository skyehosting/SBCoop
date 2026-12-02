-- The Windows clipboard, under the rule of spec 1.2.0 section 7: a code is copied only in direct
-- response to a typed command (host, coop_invite, coop_join, coop_code), within 10 s of it; texts
-- from background events say "coop_code copies it" instead. Paste reads the clipboard once, on the
-- typed command (coop_join paste, coop_accept paste). The DLL does the copying off the game thread.
local Clipboard = {}
Clipboard.__index = Clipboard

local WINDOW_MS = 10000

---@param native table  NetLink (copyText, pasteText)
function Clipboard.new(native)
    return setmetatable({ _native = native, _purpose = nil, _typedAt = nil }, Clipboard)
end

-- A command was typed whose code ("invite" or "reply") may arrive in the next 10 s.
function Clipboard:typed(purpose, now)
    self._purpose, self._typedAt = purpose, now
end

-- Copies `code` when a command typed for `purpose` is at most 10 s old. -> copied
function Clipboard:offer(purpose, code, now)
    if self._purpose ~= purpose or not self._typedAt or now - self._typedAt > WINDOW_MS then return false end
    return self:copy(code)
end

-- Copies at once (the command itself was typed). -> copied
function Clipboard:copy(code)
    return self._native:copyText(code) == true
end

-- The clipboard's text, read once, or nil.
function Clipboard:paste()
    return self._native:pasteText()
end

return Clipboard
