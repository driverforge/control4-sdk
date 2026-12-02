-- The parts of the SDK that need an agent, and the loop that looks for one.
--
-- A surface is anything that only works with an agent on the controller. Each
-- declares, for itself:
--
--   name                  for diagnostics, and the key the surface's own
--                         options take in Driverforge:Init's opts table
--   supported()           whether this runtime meets the surface's OS floor
--   optedIn()             whether the driver asked for it; only opted-in
--                         surfaces keep the SDK looking for an agent that was
--                         missing at load
--   accepts(kind)         which agent kinds it can work with
--   isBound()             whether it currently has an agent
--   onBind(id, kind)      take the agent the SDK found
--   onUnbind()            give it back (the agent went away)
--   commands              optional: { [command] = function(params) }, the
--                         protocol commands an agent sends to this surface.
--                         While the surface is bound the SDK intercepts them
--                         on ExecuteCommand and never passes them to the
--                         driver: they would not exist without the SDK.
--   configure(options, token)
--                         optional: receives opts[name] from Driverforge:Init
--                         (nil when the driver passed none) and the driver's
--                         token. Called once Init has run, whichever of the
--                         two happens first, so a driver can require a module
--                         that registers a surface before or after Init.
--
-- The registry holds no timers and calls nothing on C4: discovery and the
-- schedule's clock belong to the caller. Every callback runs in pcall, so a
-- surface that throws cannot take discovery, or the driver, down with it.

local M = {}

-- Delay before each discovery attempt while an opted-in surface has no agent.
-- Dense at first, for a dealer installing the agent straight after the
-- driver, then stepping out: 11 checks in the first two minutes, gaps of a
-- minute or less until about eight minutes in, and the ceiling about 22
-- minutes after load.
local function steps()
    local out = {}
    local function rep(ms, n) for _ = 1, n do out[#out + 1] = ms end end
    rep(5000, 5)
    rep(10000, 4)
    rep(20000, 3)
    rep(30000, 2)
    rep(60000, 5)
    rep(120000, 1)
    rep(240000, 1)
    rep(480000, 1)
    return out
end

M.SCHEDULE_MS = steps()
M.CEILING_MS = 600000
-- Each wait is stretched by up to this fraction, so drivers on one controller
-- that loaded together do not all check in the same instant.
M.JITTER_FRACTION = 0.1

-- The wait before attempt `step` (1-based), before jitter.
function M.delayFor(step)
    return M.SCHEDULE_MS[step] or M.CEILING_MS
end

-- Jitter derived from a per-driver seed (its device id), never from
-- math.random: the global random sequence belongs to the driver, and drawing
-- from it would change what the driver's own math.random returns.
function M.jitter(delayMs, seed)
    local n = tonumber(seed) or 0
    local fraction = ((n * 7919) % 1000) / 1000
    return math.floor(delayMs * M.JITTER_FRACTION * fraction)
end

local function safe(fn, ...)
    if type(fn) ~= "function" then return false, nil end
    return pcall(fn, ...)
end

local function truthy(fn)
    local ok, value = safe(fn)
    return ok and value == true
end

function M.new()
    return { list = {} }
end

local REQUIRED = { "supported", "optedIn", "accepts", "isBound", "onBind", "onUnbind" }

-- Init options the SDK reads itself. A surface named after one of these would
-- receive options meant for the SDK.
local RESERVED = {
    agentDriverName = true, driverforgeAgentDriverName = true,
    fleet = true, logger = true, logMap = true,
}

-- Add a surface. Returns nil + reason for a spec missing a callback, so a
-- malformed registration fails at the call that made it.
function M.register(registry, spec)
    if type(spec) ~= "table" or type(spec.name) ~= "string" then
        return nil, "a surface needs a name"
    end
    for _, field in ipairs(REQUIRED) do
        if type(spec[field]) ~= "function" then
            return nil, "surface " .. spec.name .. " is missing " .. field
        end
    end
    if RESERVED[spec.name] then
        return nil, "surface name " .. spec.name .. " is an SDK option"
    end
    if spec.configure ~= nil and type(spec.configure) ~= "function" then
        return nil, "surface " .. spec.name .. " has a configure that is not a function"
    end
    if spec.commands ~= nil and type(spec.commands) ~= "table" then
        return nil, "surface " .. spec.name .. " has commands that are not a table"
    end
    for _, existing in ipairs(registry.list) do
        if existing.name == spec.name then
            return nil, "surface " .. spec.name .. " is already registered"
        end
    end
    registry.list[#registry.list + 1] = spec
    return spec
end

-- Whether any surface can run on this runtime. When none can, the SDK has no
-- reason to look for an agent at all.
function M.anySupported(registry)
    for _, s in ipairs(registry.list) do
        if truthy(s.supported) then return true end
    end
    return false
end

-- Whether an opted-in surface is still waiting for an agent.
function M.needsAgent(registry)
    for _, s in ipairs(registry.list) do
        if truthy(s.supported) and truthy(s.optedIn) and not truthy(s.isBound) then
            return true
        end
    end
    return false
end

-- Offer the agent the SDK found to every surface that can use it. Returns
-- the names of the surfaces that took it.
function M.bind(registry, deviceId, kind)
    local bound = {}
    for _, s in ipairs(registry.list) do
        if truthy(s.supported) and not truthy(s.isBound) then
            local accepted = select(2, safe(s.accepts, kind))
            if accepted == true then
                safe(s.onBind, deviceId, kind)
                if truthy(s.isBound) then bound[#bound + 1] = s.name end
            end
        end
    end
    return bound
end

-- The handler a bound surface declared for `command`, or nil.
function M.commandHandler(registry, command)
    for _, s in ipairs(registry.list) do
        local handler = type(s.commands) == "table" and s.commands[command] or nil
        if type(handler) == "function" and truthy(s.isBound) then return handler end
    end
    return nil
end

-- Whether any bound surface expects protocol commands.
function M.needsCommands(registry)
    for _, s in ipairs(registry.list) do
        if type(s.commands) == "table" and next(s.commands) ~= nil and truthy(s.isBound) then
            return true
        end
    end
    return false
end

-- Hand a surface its Init options. Returns false if configure threw.
function M.configureOne(spec, opts, token)
    if type(spec.configure) ~= "function" then return true end
    local options = type(opts) == "table" and opts[spec.name] or nil
    return (safe(spec.configure, options, token))
end

-- Hand every registered surface its Init options.
function M.configure(registry, opts, token)
    for _, s in ipairs(registry.list) do M.configureOne(s, opts, token) end
end

-- The agent went away: every surface gives it back.
function M.unbind(registry)
    for _, s in ipairs(registry.list) do
        if truthy(s.isBound) then safe(s.onUnbind) end
    end
end

return M
