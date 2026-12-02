-- Redaction for production (Fleet) telemetry, applied before anything leaves
-- the driver.
--
-- This layer works by NAME: a table key or handler parameter that looks like
-- it holds a secret has its value replaced. Values hiding under an innocent
-- name are caught later, at ingestion, which scans every value by shape. The
-- two layers are complementary; neither is enough alone.
--
-- Pure functions over copies: the driver's own tables are never modified, and
-- nothing here touches C4.

local M = {}

M.REDACTED = "[redacted]"

-- Bounds on what one value may carry onto the wire. Telemetry is diagnostic,
-- not a data channel, and every byte comes from a customer's home.
M.MAX_STRING = 1024
M.MAX_KEYS = 50
M.MAX_DEPTH = 6

-- Names that are secret whatever surrounds them. Compared after normalising
-- (lowercase, with `_`, `-`, `.` and spaces removed), so `api_key`, `apiKey`
-- and `API-Key` are one name.
local EXACT = {
    auth = true, authorization = true, cookie = true, setcookie = true,
    pin = true, passcode = true, pwd = true, passwd = true, sessionid = true,
    otp = true, cvv = true, cvc = true, ssn = true,
}

-- Fragments that make a name secret wherever they appear in it:
-- `wifiPassword`, `x_api_key`, `refreshToken`, `clientSecret`.
local CONTAINS = {
    "password", "passphrase", "secret", "token", "apikey", "privatekey",
    "credential", "accesskey", "bearer",
}

local function normalise(name)
    return (tostring(name):lower():gsub("[%s_%-%.]", ""))
end

-- Build the extra-name set a driver configured through `fleet.redact`. Those
-- names are matched exactly (after normalising): a driver that lists "code"
-- means its `code` field, not every name containing the letters.
function M.extraNames(list)
    local set = {}
    if type(list) ~= "table" then return set end
    for _, name in ipairs(list) do
        if type(name) == "string" and name ~= "" then
            set[normalise(name)] = true
        end
    end
    return set
end

function M.isSecretName(name, extra)
    if type(name) ~= "string" then return false end
    local n = normalise(name)
    if n == "" then return false end
    if EXACT[n] or (extra and extra[n]) then return true end
    for _, fragment in ipairs(CONTAINS) do
        if n:find(fragment, 1, true) then return true end
    end
    return false
end

local function capString(value)
    if #value > M.MAX_STRING then
        return value:sub(1, M.MAX_STRING) .. "…[truncated]"
    end
    return value
end

local function walk(value, extra, depth, seen, names)
    local kind = type(value)
    if kind == "string" then return capString(value) end
    if kind ~= "table" then
        if kind == "number" or kind == "boolean" or kind == "nil" then return value end
        -- Functions, userdata and threads carry nothing a reader can use, and
        -- tostring on them may run a metamethod.
        return "<" .. kind .. ">"
    end
    if seen[value] then return "[cycle]" end
    if depth >= M.MAX_DEPTH then return "[depth]" end
    seen[value] = true

    local out, count, dropped = {}, 0, 0
    -- next(), not pairs(): pairs honours __pairs on 5.2+, and a driver's
    -- metamethod is not ours to run.
    local key, item = next(value)
    while key ~= nil do
        count = count + 1
        if count > M.MAX_KEYS then
            dropped = dropped + 1
        elseif names and M.isSecretName(key, extra) then
            out[key] = M.REDACTED
        else
            out[key] = walk(item, extra, depth + 1, seen, names)
        end
        key, item = next(value, key)
    end
    if dropped > 0 then out["…"] = dropped .. " more" end

    seen[value] = nil
    return out
end

-- A redacted, size-capped copy of `value`. `extra` is a set from extraNames.
function M.value(value, extra)
    return walk(value, extra, 0, {}, true)
end

-- The same copy and size caps, with no redaction: for development
-- telemetry, which shows the developer exactly what their driver did.
function M.copy(value)
    return walk(value, nil, 0, {}, false)
end

return M
