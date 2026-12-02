-- In-memory aggregation for custom metrics and handler timing.
--
-- A driver can record a metric thousands of times a minute. Sending each one
-- would cost the controller more than the information is worth, so values are
-- folded into one summary per series per window — count, sum, min, max and a
-- fixed histogram — and only the summaries leave the driver.
--
-- Bounded: at most MAX_SERIES series per window. A series past the cap is
-- counted, not stored, and the count travels with the next flush so the loss
-- is visible. Nothing here arms a timer or touches C4; the caller owns the
-- window clock.

local M = {}

M.MAX_SERIES = 100
M.MAX_BREAKDOWN_KEYS = 5
M.MAX_NAME = 100

-- Upper bounds of the histogram buckets, shared by every series so summaries
-- from different drivers and windows can be merged by adding counts. The last
-- bucket is open-ended.
M.BUCKETS = { 1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000, 10000 }

local KINDS = { counter = true, gauge = true, distribution = true }

local function bucketIndex(value)
    for i, bound in ipairs(M.BUCKETS) do
        if value <= bound then return i end
    end
    return #M.BUCKETS + 1
end

-- Breakdown values are what a series is split by ("zone" = "kitchen"). Only
-- scalar values, a handful of keys, and in a stable order so the same
-- breakdown always lands in the same series.
local function normaliseBreakdown(breakdown)
    if type(breakdown) ~= "table" then return nil, "" end
    local keys = {}
    local key = next(breakdown)
    while key ~= nil do
        if type(key) == "string" then keys[#keys + 1] = key end
        key = next(breakdown, key)
    end
    table.sort(keys)
    local out, parts = {}, {}
    for i = 1, math.min(#keys, M.MAX_BREAKDOWN_KEYS) do
        local k = keys[i]
        local v = breakdown[k]
        local kind = type(v)
        if kind == "string" or kind == "number" or kind == "boolean" then
            v = tostring(v):sub(1, M.MAX_NAME)
            out[k] = v
            parts[#parts + 1] = k .. "=" .. v
        end
    end
    if #parts == 0 then return nil, "" end
    return out, table.concat(parts, ",")
end

function M.new()
    return { series = {}, order = {}, dropped = 0 }
end

function M.isEmpty(window)
    return #window.order == 0 and window.dropped == 0
end

-- Fold one observation in. Returns false when it was rejected (bad input) or
-- dropped (series cap), true otherwise.
function M.record(window, kind, name, value, breakdown)
    if not KINDS[kind] then return false end
    if type(name) ~= "string" or name == "" then return false end
    if type(value) ~= "number" or value ~= value or value == math.huge
        or value == -math.huge then
        return false
    end
    name = name:sub(1, M.MAX_NAME)

    local dims, dimsKey = normaliseBreakdown(breakdown)
    local key = kind .. "|" .. name .. "|" .. dimsKey
    local series = window.series[key]
    if not series then
        if #window.order >= M.MAX_SERIES then
            window.dropped = window.dropped + 1
            return false
        end
        series = {
            kind = kind, name = name, breakdown = dims,
            count = 0, sum = 0, min = value, max = value,
            buckets = {},
        }
        window.series[key] = series
        window.order[#window.order + 1] = key
    end

    series.count = series.count + 1
    series.sum = series.sum + value
    if value < series.min then series.min = value end
    if value > series.max then series.max = value end
    if kind == "gauge" then series.last = value end
    if kind == "distribution" then
        local i = bucketIndex(value)
        series.buckets[i] = (series.buckets[i] or 0) + 1
    end
    return true
end

-- The window's summaries as a plain array, in first-seen order. Histogram
-- buckets go on the wire as a dense array (index i counts values up to
-- BUCKETS[i]; the extra last entry counts the rest).
function M.summaries(window)
    local out = {}
    for _, key in ipairs(window.order) do
        local s = window.series[key]
        local entry = {
            kind = s.kind, name = s.name, breakdown = s.breakdown,
            count = s.count, sum = s.sum, min = s.min, max = s.max,
            last = s.last,
        }
        if s.kind == "distribution" then
            local buckets = {}
            for i = 1, #M.BUCKETS + 1 do buckets[i] = s.buckets[i] or 0 end
            entry.buckets = buckets
        end
        out[#out + 1] = entry
    end
    return out
end

-- Handler timing, for Insights health: one series per handler, recording how
-- long each call took and whether it raised.
function M.newTiming()
    return { handlers = {}, order = {} }
end

function M.isTimingEmpty(timing)
    return #timing.order == 0
end

function M.recordTiming(timing, handler, durationMs, failed)
    if type(handler) ~= "string" or type(durationMs) ~= "number" then return end
    local h = timing.handlers[handler]
    if not h then
        if #timing.order >= M.MAX_SERIES then return end
        h = { calls = 0, errors = 0, sum = 0, min = durationMs, max = durationMs, buckets = {} }
        timing.handlers[handler] = h
        timing.order[#timing.order + 1] = handler
    end
    h.calls = h.calls + 1
    if failed then h.errors = h.errors + 1 end
    h.sum = h.sum + durationMs
    if durationMs < h.min then h.min = durationMs end
    if durationMs > h.max then h.max = durationMs end
    local i = bucketIndex(durationMs)
    h.buckets[i] = (h.buckets[i] or 0) + 1
end

function M.timingSummaries(timing)
    local out = {}
    for _, name in ipairs(timing.order) do
        local h = timing.handlers[name]
        local buckets = {}
        for i = 1, #M.BUCKETS + 1 do buckets[i] = h.buckets[i] or 0 end
        out[#out + 1] = {
            handler = name, calls = h.calls, errors = h.errors,
            sum = h.sum, min = h.min, max = h.max, buckets = buckets,
        }
    end
    return out
end

return M
