-- A key you bind with a command (1.2.27: coop_enemykey <key> toggles enemy streaming). UE4SS 3.0.1's RegisterKeyBind
-- runs its callback on UE4SS's own update thread while holding the lock its ProcessEvent hook takes (research
-- wf_17c20a76-777), so the callback only notes the press; the mod's game-thread tick takes it (take()).
-- A bind cannot be removed in 3.0.1, and RegisterKeyBind changes UE4SS's key list with no lock while UE4SS's thread
-- reads it (review wf_c9a00376-140): so every bindable key is registered once, at load (registerAll, from main.lua's
-- start, on that same thread), and binding a key later only picks which one counts. Binds fire whenever the game
-- window has focus, the console included, so letters and the top-row digits (typed there) cannot be bound.
local KeyBinds = {}
KeyBinds.__index = KeyBinds

local DIGITS = { "ZERO", "ONE", "TWO", "THREE", "FOUR", "FIVE", "SIX", "SEVEN", "EIGHT", "NINE" }
-- UE4SS 3.0.1's Key.NUM_ZERO is 0x69, the code of numpad 9: numpad 0 is bound by its own code
KeyBinds.NUMPAD_ZERO = 0x60

-- The keys that can be bound: none of them is typed in the console (F10 opens it).
KeyBinds.BINDABLE = { "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F11", "F12", "NUM_ZERO", "NUM_ONE",
    "NUM_TWO", "NUM_THREE", "NUM_FOUR", "NUM_FIVE", "NUM_SIX", "NUM_SEVEN", "NUM_EIGHT", "NUM_NINE", "PAGE_UP",
    "PAGE_DOWN", "HOME", "END", "INSERT" }
KeyBinds.HINT = "F1-F9, F11, F12, num_0 to num_9, PAGE_UP, PAGE_DOWN, HOME, END, INSERT"

---@param deps { register: function|nil, keys: table|nil, log: table }   RegisterKeyBind and the Key table
function KeyBinds.new(deps)
    return setmetatable({ _d = deps, _registered = {}, _code = nil, _name = nil, _pressed = false }, KeyBinds)
end

-- At load only (UE4SS's update thread, where it reads its key list): registers every bindable key once.
function KeyBinds:registerAll()
    if not self:available() then return 0 end
    local n = 0
    for _, name in ipairs(KeyBinds.BINDABLE) do
        local _, code = self:resolve(name)
        if code and not self._registered[code] then
            local ok = pcall(self._d.register, code, function() self:_onKey(code) end)
            if ok then
                self._registered[code] = name
                n = n + 1
            end
        end
    end
    return n
end

function KeyBinds:available()
    return type(self._d.register) == "function" and type(self._d.keys) == "table"
end

-- "num_5", "numpad5", "NUM_FIVE" -> "NUM_FIVE", its code; "f7" -> "F7"; "k" -> "K"; "5" -> "FIVE". Nil: no such key.
function KeyBinds:resolve(text)
    if not self:available() or type(text) ~= "string" or #text == 0 or #text > 32 then return nil end
    local t = text:upper():gsub("[%s%-]", "_")
    local num = t:match("^NUM_?PAD_?(%d)$") or t:match("^NUM_?(%d)$") or t:match("^KP_?(%d)$")
    if num then t = "NUM_" .. DIGITS[tonumber(num) + 1] end
    local digit = t:match("^(%d)$")
    if digit then t = DIGITS[tonumber(digit) + 1] end
    if t == "NUM_ZERO" or t == "NUMPAD_ZERO" then return "NUM_ZERO", KeyBinds.NUMPAD_ZERO end
    local code = self._d.keys[t]
    if math.type(code) == "integer" and code > 0 and code <= 255 then return t, code end
    return nil
end

-- Binds `text`, one of the keys registered at load (nothing is registered now). -> the key's name, or nil and why.
function KeyBinds:bind(text)
    if not self:available() then return nil, "key binds are not available in this UE4SS" end
    local name, code = self:resolve(text)
    if not name then return nil, "no key called " .. tostring(text):sub(1, 32) end
    if not self._registered[code] then
        return nil, name .. " cannot be bound (it is typed in the console, or UE4SS refused it)"
    end
    self._code, self._name, self._pressed = code, name, false
    return name
end

function KeyBinds:unbind()
    self._code, self._name, self._pressed = nil, nil, false
end

function KeyBinds:bound() return self._name end

-- UE4SS's update thread: a note only, nothing of the game's is touched here.
function KeyBinds:_onKey(code)
    if code == self._code then self._pressed = true end
end

-- The game-thread tick: whether the bound key was pressed since the last call.
function KeyBinds:take()
    local pressed = self._pressed
    self._pressed = false
    return pressed
end

-- The keys that can be bound here, in order (coop_enemykey list).
function KeyBinds:names()
    local out = {}
    for _, name in ipairs(KeyBinds.BINDABLE) do
        local _, code = self:resolve(name)
        if code and self._registered[code] then out[#out + 1] = name end
    end
    return out
end

return KeyBinds
