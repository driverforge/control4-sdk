-- Carries binary strings through JSON.
--
-- JSON strings are text. The controller's encoder does not reject bytes that
-- are not UTF-8, it changes them, and a NUL cannot be stored at all. So a
-- string that is not text goes on the wire as
--
--   { encoding = "hex", value = "22c90000f2b0ffff" }
--
-- and is turned back into the same bytes when a call is replayed. Fields that
-- have to stay strings show the bytes as \xNN instead, which is readable but
-- not reversible.
--
-- Tables are walked with raw `next` and copied only where something changed:
-- the driver's own tables are never modified and its metamethods never run.
local Diagnostics = require "diagnostics"

local Binary = {}

function Binary.isBinary(value)
    -- Plain ASCII is nearly everything a driver handles, so rule it out
    -- without a byte-by-byte check.
    return value:find("[^\1-\127]") ~= nil and Diagnostics.utf8Prefix(value) == nil
end

local function toHex(value)
    return {
        encoding = "hex",
        value = (value:gsub(".", function(c) return string.format("%02x", c:byte()) end)),
    }
end

-- Keeps the valid UTF-8 characters and spells out every other byte.
local function toText(value)
    local out, i = {}, 1
    while i <= #value do
        local first = value:byte(i)
        local width = first < 0x80 and 1 or first < 0xE0 and 2 or first < 0xF0 and 3 or 4
        local char = value:sub(i, i + width - 1)
        if Diagnostics.utf8Prefix(char) then
            out[#out + 1] = char
            i = i + width
        else
            out[#out + 1] = string.format("\\x%02X", first)
            i = i + 1
        end
    end
    return table.concat(out)
end

local function walk(value, convert, onPath)
    if type(value) == "string" then
        return Binary.isBinary(value) and convert(value) or value
    end
    if type(value) ~= "table" or onPath[value] then return value end

    onPath[value] = true
    local copy
    for key, item in next, value do
        local newKey = type(key) == "string" and Binary.isBinary(key) and toText(key) or key
        local newItem = walk(item, convert, onPath)
        if not copy and (newKey ~= key or not rawequal(newItem, item)) then
            copy = {}
            for k, v in next, value do copy[k] = v end
        end
        if copy then
            if newKey ~= key then copy[key] = nil end
            copy[newKey] = newItem
        end
    end
    onPath[value] = nil
    return copy or value
end

-- `value` with every binary string in it as hex.
function Binary.encode(value)
    return walk(value, toHex, {})
end

-- `value` with every binary string in it as readable text.
function Binary.escape(value)
    return walk(value, toText, {})
end

-- The bytes an encoded string stands for, or nil when `value` is not one.
-- Only binary strings are ever encoded, so hex that spells out text is the
-- driver's own table.
local function fromHex(value)
    local hex = value.value
    if value.encoding ~= "hex" or type(hex) ~= "string" or #hex % 2 ~= 0 or hex:find("%X") then return nil end
    for key in next, value do
        if key ~= "encoding" and key ~= "value" then return nil end
    end
    local bytes = hex:gsub("%x%x", function(pair) return string.char(tonumber(pair, 16)) end)
    return Binary.isBinary(bytes) and bytes or nil
end

-- Reverses encode, on a value decoded from JSON.
function Binary.decode(value)
    if type(value) ~= "table" then return value end
    local bytes = fromHex(value)
    if bytes then return bytes end
    local out = {}
    for key, item in next, value do out[key] = Binary.decode(item) end
    return out
end

return Binary
