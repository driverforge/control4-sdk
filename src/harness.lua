local anvil = require 'client'
local Diagnostics = require 'diagnostics'
local unpack = table.unpack or unpack
local function pack(...) return { n = select('#', ...), ... } end
-- Module return, kept out of the host driver's _G. pcall so an odd
-- embedding without the version module degrades to "unknown" instead of
-- failing the whole harness load.
local versionOk, SDK_VERSION = pcall(require, 'version')
if not versionOk then SDK_VERSION = nil end

-- Two namespaces, split by product rather than by kind of call.
--
--   Driverforge:  the driver's relationship to the platform.
--   Anvil:        the instrumentation verbs, which produce telemetry for the
--                 Anvil agent and are inert without one.
--
-- A driver calls Driverforge:Init once and then uses whichever surface it
-- needs. Neither namespace is required for the other to work.
Driverforge = Driverforge or {
    -- Initialise the SDK.
    -- @param token: the project's driver token (`drv_` prefix). An identifier,
    --   not a credential — it names the driver, it does not authenticate it,
    --   so shipping it inside a driver is expected.
    -- @param opts: optional configuration:
    --   logger, logMap           the driver's logger, wrapped so its calls
    --                            are forwarded (both agents)
    --   agentDriverName          dev builds: the Anvil Agent's filename
    --   driverforgeAgentDriverName
    --                            dev builds: the Driverforge Agent's filename
    --   forwardInvocation,       set only by `driverforge run`'s stand-in
    --   forwardedHandlers        driver: hands each verified call, set or
    --                            property change, and each call to one of the
    --                            forwarded handler globals, to the driver
    --                            running on the developer's machine
    --   fleet                    opt into Fleet: production telemetry through
    --                            the Driverforge Agent. Omit it and a driver
    --                            bound to that agent sends no telemetry at all.
    --                            { logLevel = "warn", redact = { "pin" } }:
    --                            the lowest level forwarded, and extra
    --                            argument/property names to redact
    --
    --   <surface name>           options for a module that registered a
    --                            surface under that name (see surfaces.lua);
    --                            the SDK passes them through unread
    --
    -- The driver's filename is NOT a parameter: the SDK reads it from
    -- C4:GetDriverFileName() when it first needs it. A caller-supplied name
    -- could disagree with the file actually running and mis-attribute usage.
    Init = function(self, token, opts)
        anvil._token = token

        -- Capture the driver version from driver.xml's spec-defined
        -- `version` field, falling back to "unknown".
        if C4 and C4.GetDriverConfigInfo then
            anvil._driverVersion = C4:GetDriverConfigInfo("version") or "unknown"
        else
            anvil._driverVersion = "unknown"
        end
        anvil:debug("Driver version: ", anvil._driverVersion)

        -- Capture SDK version baked at build time. Surfaced to
        -- the agent in every event/log/error envelope so Anvil can
        -- track which SDK versions are running across the deployed
        -- fleet. Returned by src/version.lua (required above).
        anvil._sdkVersion = SDK_VERSION or "unknown"
        anvil:debug("SDK version: ", anvil._sdkVersion)

        anvil:initDebugCache()

        if opts then
            anvil._clientOptions = opts
            -- Which agent device to discover. Set this from the driver's own
            -- (build-time) env config to point a dev build at a dev agent
            -- (e.g. "anvil-agent-dev.c4z"); leave unset in prod to use the
            -- default. SDK-internal — only affects this driver's own
            -- discovery, never forwarded to the agent.
            anvil._agentDriverName = opts.agentDriverName
            anvil._driverforgeAgentDriverName = opts.driverforgeAgentDriverName
            if type(opts.forwardInvocation) == "function" then
                anvil._forwardInvocation = opts.forwardInvocation
                if type(opts.forwardedHandlers) == "table" then
                    local set = {}
                    for _, handlerName in ipairs(opts.forwardedHandlers) do set[handlerName] = true end
                    anvil._forwardedHandlers = set
                end
            end
            anvil:configureFleet(opts.fleet)
            if opts.logger then
                -- Install the forwarding proxy directly on the
                -- caller's logger so existing call sites in their
                -- driver (Log:Info, Log:Error, ...) auto-forward to
                -- Anvil without any code change. Pre-fix this assigned
                -- a new proxy to a never-read Anvil.logger field, so
                -- the only way to get forwarding was to call
                -- Anvil:ForwardLog manually from inside the driver's
                -- own log methods.
                anvil:installLoggerProxy(opts.logger, opts.logMap)
            end
        end

        anvil._initialised = true
        require('surfaces').configure(anvil._surfaces, opts, token)
    end,
}

Anvil = Anvil or {
    OnDriverInit = function(self, func, strDIR)
        anvil:debug("Anvil:OnDriverInit has been called, instrumenting")
        return anvil:instrument('OnDriverInit', func, strDIR)
    end,

    -- Forward a log line from a driver whose logger the SDK does not wrap.
    -- Takes the same arguments as a log call: tables are sent as structured
    -- data alongside the message.
    ForwardLog = function(self, logLevel, ...)
        anvil:forwardLogArgs(logLevel, { n = select('#', ...), ... })
    end,

    -- Manual error capture for non-instrumented contexts (timers, URL callbacks, etc.)
    -- @param errorMessage: string - the error message
    -- @param stacktrace: structured trace or nil - if nil, capture at call site
    -- @param context: table|nil - optional {eventName, args, traceId, spanId} for grouping
    CaptureError = function(self, errorMessage, stacktrace, context)
        anvil:captureError(errorMessage, stacktrace, context)
    end,

    -- Wrapper for C4:SetTimer that automatically captures errors in timer callbacks
    -- Use this instead of C4:SetTimer when you want automatic error reporting
    -- @param duration: number - timer duration in milliseconds
    -- @param callback: function - the callback function to execute
    -- @param ...: any additional arguments to pass to C4:SetTimer
    SetTimer = function(self, duration, callback, ...)
        return anvil:setTimer(duration, callback, ...)
    end,

    -- Whether this driver's telemetry is actually going anywhere, so a driver
    -- that believes it is instrumented can say otherwise instead of silently
    -- sending into a void. Returns { enabled, state, reason } where state is
    -- one of "initialising", "ready", "verifying", "no-agent" or "disabled",
    -- and reason carries the verification failure when state is "disabled".
    -- A pure read: it never triggers discovery or verification.
    TelemetryStatus = function(self)
        return anvil:telemetryStatus()
    end,

    -- Record a business event: something that happened in the driver worth
    -- counting, such as a scene recalled or a firmware update applied.
    -- @param name: string - the event's name
    -- @param properties: table|nil - flat details (redacted in production)
    Track = function(self, name, properties)
        anvil:track(name, properties)
    end,

    -- Custom metrics, summarised in memory and sent once a minute.
    -- `breakdown` is an optional flat table of values to split a series by,
    -- e.g. { zone = "kitchen" }.
    metrics = {
        -- Add to a count (default 1).
        Increment = function(self, name, value, breakdown)
            anvil:recordMetric("counter", name, value or 1, breakdown)
        end,
        -- Record the current value of something that goes up and down.
        Gauge = function(self, name, value, breakdown)
            anvil:recordMetric("gauge", name, value, breakdown)
        end,
        -- Record one measurement (a duration, a size) into a histogram.
        Record = function(self, name, value, breakdown)
            anvil:recordMetric("distribution", name, value, breakdown)
        end,
    },
}

-- Extension surfaces: first-party modules that need an agent register here,
-- declaring their own OS floor and which agents they work with (see
-- surfaces.lua for the contract). Returns a handle, or nil + reason.
--   handle:Wake()      look for an agent now, restarting the schedule
--   handle:AgentLost() a send to the agent failed; rebind
function Driverforge:RegisterSurface(spec)
    local Surfaces = require 'surfaces'
    local registered, reason = Surfaces.register(anvil._surfaces, spec)
    if not registered then return nil, reason end
    if anvil._initialised then
        Surfaces.configureOne(spec, anvil._clientOptions, anvil._token)
    end
    if anvil._hasLateInited then
        anvil:connectAgent()
        anvil:startDiscoveryLoop()
    end
    return {
        Wake = function() anvil:wakeDiscovery() end,
        AgentLost = function() anvil:agentLost() end,
    }
end

local function harnessOnDriverLateInit(...)
    anvil._hasLateInited = true
    -- Director has filled Properties by now, and runs late init again after
    -- a driver update, so this is where the SDK learns the starting values.
    anvil:runSdkWork("property-snapshot", function() anvil:snapshotProperties() end)

    -- Driverforge Agent first, then the Anvil Agent; every surface that can
    -- use what was found takes it.
    local _, agentKind = anvil:connectAgent()

    if anvil:isAgentInstalled() then
        -- The boundary self-test runs only where instrumentation will: with
        -- no agent there is nothing to protect, so it is not worth the cost.
        -- With the agent installed, instrument() takes the full xpcall path
        -- the test needs. A failure disables instrumentation, gives every
        -- global back and fails open.
        if anvil:runBoundarySelfTest() then
            -- With an attestation root embedded this challenges the discovered
            -- device and starts only on a valid proof; without one it starts
            -- immediately (verification disabled).
            anvil:verifyAndStart()
        end
    else
        -- Production contract: the same build ships everywhere and agent
        -- absence is the gate, so an agent-less controller must carry zero
        -- steady-state footprint. Discovery came up empty — nothing will
        -- ever drain the pre-late-init buffer; holding it would buy only
        -- backfill for an install that (on production) never comes. Every
        -- global goes back to the driver's own value. An agent installed
        -- later is found the next time the driver loads.
        anvil:discardQueue()
        anvil:goDark()
    end

    -- A driver that opted into something needing an agent keeps looking for
    -- one; a driver that opted into nothing has done its one discovery.
    anvil:startDiscoveryLoop()

    -- Keep the full result list, including nils, while the lifecycle beacon
    -- runs before control returns to the caller.
    local results = pack(pcall(anvil.instrument, anvil,
        'OnDriverLateInit', anvil.EventHandlers.OnDriverLateInit, ...))

    -- After the driver's own late init, which may open its connections, put
    -- back any connection address set through the Anvil Agent that the
    -- restart undid. No agent, or a production one, changes nothing.
    anvil:runSdkWork("connection-restore", function() anvil:restoreConnections(agentKind) end)

    -- Tell the agent this driver has finished coming up. Gated on the agent
    -- being installed: without an agent the beacon would queue forever (the
    -- queue is only drained by start(), which we just skipped). Fired after
    -- the driver's own late-init handler — and before re-raising any error
    -- it threw — so a "ready" beacon alongside an error envelope tells the
    -- agent the driver is up but its init threw.
    if anvil:isAgentInstalled() then
        anvil:sendLifecycle('ready')
    end

    -- instrument() already reported the error; re-raise it unchanged so the
    -- Director sees exactly what an uninstrumented driver would have thrown.
    if not results[1] then anvil.rethrow(results[2]) end
    return unpack(results, 2, results.n)
end

-- Director changes Properties before it calls OnPropertyChanged, so the
-- value the property changed from comes from the SDK's own snapshot.
local function harnessOnPropertyChanged(sProperty, ...)
    anvil:refreshDebugCache(sProperty)
    local invocation = {}
    anvil:runSdkWork("property-change", function()
        invocation.context = anvil:propertyChangeContext(sProperty, Properties and Properties[sProperty])
    end)
    return anvil:instrumentWithTrace(invocation, 'OnPropertyChanged', anvil.EventHandlers.OnPropertyChanged, sProperty, ...)
end

-- The agent's verification proof arrives as an ExecuteCommand invocation, so
-- it is checked before the call is instrumented. Protocol traffic
-- addressed to the SDK is intercepted and never forwarded to the driver's
-- handler — it would not exist without the SDK, so swallowing it is not a
-- mutation of driver behaviour (the one carve-out from the non-mutation
-- rule). Everything else delegates exactly as the generic wrapper would.
local function harnessExecuteCommand(strCommand, tParams)
    if anvil:handleProtocolCommand(strCommand, tParams) then return end
    return anvil:instrument('ExecuteCommand', anvil.EventHandlers.ExecuteCommand, strCommand, tParams)
end

anvil:registerSpecialWrappers({
    OnDriverLateInit = harnessOnDriverLateInit,
    OnPropertyChanged = harnessOnPropertyChanged,
    ExecuteCommand = harnessExecuteCommand,
})

Diagnostics.registerFunction(Anvil.CaptureError, { skip = true })

-- Load-order contract: a driver must define its C4 handlers BEFORE requiring
-- the SDK. At load the SDK takes only the handlers the driver implements,
-- plus OnDriverLateInit; nothing the driver lacks is defined until a verified
-- agent is receiving telemetry (see the handler-globals section in client.lua).
anvil:installInitHandlers()
