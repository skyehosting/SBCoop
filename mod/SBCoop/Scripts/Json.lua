-- A small JSON decoder (RFC 8259) for the item catalogs other mods keep on disk. Objects become Lua tables keyed
-- by string, arrays become sequences, null becomes Json.null. Returns value, or nil and the reason; never raises.
local Json = {}

Json.null = setmetatable({}, { __tostring = function() return "null" end })

local MAX_DEPTH = 64

local escapes = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }

local function utf8(code)
    if code < 0x80 then return string.char(code) end
    if code < 0x800 then return string.char(0xC0 | (code >> 6), 0x80 | (code & 0x3F)) end
    if code < 0x10000 then
        return string.char(0xE0 | (code >> 12), 0x80 | ((code >> 6) & 0x3F), 0x80 | (code & 0x3F))
    end
    return string.char(0xF0 | (code >> 18), 0x80 | ((code >> 12) & 0x3F), 0x80 | ((code >> 6) & 0x3F), 0x80 | (code & 0x3F))
end

local Parser = {}
Parser.__index = Parser

function Parser:fail(what) error({ json = what .. " at byte " .. self.pos }, 0) end

function Parser:space()
    self.pos = self.text:find("[^ \t\r\n]", self.pos) or (#self.text + 1)
end

function Parser:string()
    local text, pos, parts = self.text, self.pos + 1, {}
    while true do
        local stop = text:find('["\\%c]', pos)
        if not stop then self:fail("unterminated string") end
        parts[#parts + 1] = text:sub(pos, stop - 1)
        local c = text:sub(stop, stop)
        if c == '"' then
            self.pos = stop + 1
            return table.concat(parts)
        elseif c == "\\" then
            local e = text:sub(stop + 1, stop + 1)
            if e == "u" then
                local hex = text:sub(stop + 2, stop + 5)
                if not hex:match("^%x%x%x%x$") then self.pos = stop; self:fail("bad \\u escape") end
                local code = tonumber(hex, 16)
                pos = stop + 6
                if code >= 0xD800 and code <= 0xDBFF and text:sub(pos, pos + 1) == "\\u" then
                    local low = tonumber(text:sub(pos + 2, pos + 5), 16)
                    if low and low >= 0xDC00 and low <= 0xDFFF then
                        code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                        pos = pos + 6
                    end
                end
                parts[#parts + 1] = utf8(code)
            elseif escapes[e] then
                parts[#parts + 1] = escapes[e]
                pos = stop + 2
            else
                self.pos = stop
                self:fail("bad escape")
            end
        else
            self.pos = stop
            self:fail("control character in string")
        end
    end
end

function Parser:value(depth)
    if depth > MAX_DEPTH then self:fail("nested too deep") end
    self:space()
    local c = self.text:sub(self.pos, self.pos)
    if c == "{" then
        local out = {}
        self.pos = self.pos + 1
        self:space()
        if self.text:sub(self.pos, self.pos) == "}" then self.pos = self.pos + 1 return out end
        while true do
            self:space()
            if self.text:sub(self.pos, self.pos) ~= '"' then self:fail("expected a key") end
            local key = self:string()
            self:space()
            if self.text:sub(self.pos, self.pos) ~= ":" then self:fail("expected ':'") end
            self.pos = self.pos + 1
            out[key] = self:value(depth + 1)
            self:space()
            local sep = self.text:sub(self.pos, self.pos)
            self.pos = self.pos + 1
            if sep == "}" then return out end
            if sep ~= "," then self.pos = self.pos - 1; self:fail("expected ',' or '}'") end
        end
    elseif c == "[" then
        local out = {}
        self.pos = self.pos + 1
        self:space()
        if self.text:sub(self.pos, self.pos) == "]" then self.pos = self.pos + 1 return out end
        while true do
            out[#out + 1] = self:value(depth + 1)
            self:space()
            local sep = self.text:sub(self.pos, self.pos)
            self.pos = self.pos + 1
            if sep == "]" then return out end
            if sep ~= "," then self.pos = self.pos - 1; self:fail("expected ',' or ']'") end
        end
    elseif c == '"' then
        return self:string()
    elseif self.text:sub(self.pos, self.pos + 3) == "true" then
        self.pos = self.pos + 4
        return true
    elseif self.text:sub(self.pos, self.pos + 4) == "false" then
        self.pos = self.pos + 5
        return false
    elseif self.text:sub(self.pos, self.pos + 3) == "null" then
        self.pos = self.pos + 4
        return Json.null
    end
    local number = self.text:match("^-?%d+%.?%d*[eE]?[-+]?%d*", self.pos)
    if number and number ~= "" and number ~= "-" then
        local n = tonumber(number)
        if n then
            self.pos = self.pos + #number
            return n
        end
    end
    self:fail("unexpected character")
end

---@return any|nil value, string|nil reason
function Json.decode(text)
    if type(text) ~= "string" then return nil, "not text" end
    if text:sub(1, 3) == "\239\187\191" then text = text:sub(4) end -- a UTF-8 byte order mark
    local parser = setmetatable({ text = text, pos = 1 }, Parser)
    local ok, result = pcall(function()
        local value = parser:value(1)
        parser:space()
        if parser.pos <= #text then parser:fail("trailing characters") end
        return value
    end)
    if ok then return result end
    if type(result) == "table" and result.json then return nil, result.json end
    return nil, tostring(result)
end

return Json
