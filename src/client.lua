local Queue = require "queue"
local Diagnostics = require "diagnostics"
local LogArgs = require "log_args"
local Binary = require "binary_strings"
local AgentVerify = require "agent_verify"
local Surfaces = require "surfaces"
local Aggregate = require "aggregate"
local Redact = require "redact"

-- The C4 runtime is LuaJIT without 5.2 compat: table.unpack does not exist
-- there, only the 5.1 global unpack does. (Test runners often alias the two,
-- so a bare table.unpack passes CI and crashes on the controller.)
local unpack = table.unpack or unpack

-- table.pack is likewise 5.2-only. Recording the true value count means an
-- embedded nil survives a pack/unpack round-trip instead of truncating it.
local function pack(...)
    return { n = select('#', ...), ... }
end

-- Error transport requires a string, but inspecting an arbitrary error must
-- never execute its __tostring metamethod. Runtime rethrows keep the original.
local function errorText(value)
    local kind = type(value)
    if kind == "string" then return value end
    if kind == "nil" or kind == "boolean" or kind == "number" then return tostring(value) end
    return kind
end

local function failedTrace()
    return { schemaVersion = 1, captureKind = "exception", status = "failed", reasons = { "capture_failed" } }
end

-- Keep the original error visible to every caller, including driver-owned
-- pcall/xpcall. A dedicated live frame identifies our rethrow to an enclosing
-- collector without tagging the error or remembering values between throws.
local function rethrow(original)
    error(original, 0)
end

local function isSdkRethrow(boundary)
    -- Only the first Lua frame below this error handler can be the throw site.
    -- Searching the whole stack would mistake a new error in a driver's error
    -- handler for the older SDK rethrow still live underneath it.
    local ok, reported = pcall(function()
        local pastBoundary = false
        -- The boundary is near the top; cap even a broken metadata provider.
        for level = 2, 16 do
            local info = debug.getinfo(level, "fS")
            if not info then return false end
            if pastBoundary and info.what ~= "C" then
                return info.func == rethrow
            end
            if info.func == boundary then pastBoundary = true end
        end
        return false
    end)
    -- Missing/broken debug metadata may duplicate a report, but must never
    -- replace the driver's error or suppress collection based on a guess.
    return ok and reported
end

-- The runtime floor, expressed as capabilities rather than a version number.
--
-- A driver carries this SDK wherever it goes, including onto controllers old
-- enough to lack an API the SDK depends on. Lua resolves a call site only when
-- it executes and there is no build step to warn us, so a floor is a property
-- of which lines run unconditionally — and everything named here runs whether
-- or not an agent is ever installed. Absence must therefore switch the SDK OFF
-- rather than let it throw from inside its own capture path, in a driver that
-- gets nothing in return for the failure.
--
-- Version numbers are deliberately not consulted: Director exposes no version
-- gate a driver can declare, and a parsed version string cannot tell you about
-- a backport. Asking the runtime what it has is both cheaper and exact.
local REQUIRED_C4_CAPABILITIES = {
    -- Mints the trace, span and error ids attached to every captured event,
    -- including during the pre-late-init window before agent discovery has
    -- run. There is no fallback: an id good enough to correlate telemetry is
    -- the only thing this is for, and telemetry cannot be delivered on a
    -- runtime this old anyway.
    "UUID",
}

-- Field-existence tests only — no call, no cost, no side effect — so this is
-- safe to run at module load, which is early enough that no instrumented
-- handler can fire first. Reading a field off C4 rather than calling it is the
-- same test the harness already makes before touching GetDriverConfigInfo, so
-- it is a shipped, hardware-proven shape and not a new assumption. The read
-- still goes through pcall: C4 is protected userdata on a controller and a
-- plain table under test, and a capability we cannot even probe is one we must
-- treat as absent.
local function missingC4Capabilities()
    local missing = {}
    for _, name in ipairs(REQUIRED_C4_CAPABILITIES) do
        local ok, value = pcall(function() return C4 and C4[name] end)
        if (not ok) or value == nil then
            missing[#missing + 1] = name
        end
    end
    return missing
end

-- Every Director callback the harness answers for. Once a verified agent is
-- receiving telemetry, the harness defines a global for each name whether or
-- not the driver implements it, so a call to an unimplemented handler is
-- recorded (as "not implemented"). Without an agent it defines none of the
-- unimplemented ones: see activateHandlers and goDark.
local HANDLER_NAMES = {
    'GetPrivateKeyPassword',
    'OnConnectionStatusChanged',
    'OnDataFromUI',
    'OnDriverDestroyed',
    'OnDriverInit',
    'OnDriverLateInit',
    'OnDriverUpdate',
    'OnTimerExpired',
    'OnNetworkBindingChanged',
    'OnPropertyChanged',
    'OnReflashLockGranted',
    'OnReflashLockRevoked',
    'OnBindingChanged',
    'OnServerConnectionStatusChanged',
    'OnServerStatusChanged',
    'OnServerDataIn',
    'OnSystemEvent',
    'OnVariableChanged',
    'OnDeviceEvent',
    'OnEventFired',
    'OnWatchedVariableChanged',
    'ExecuteCommand',
    'ExecuteAction',
    'ReceivedFromProxy',
    'ReceivedFromNetwork',
    'ReceivedFromSerial',
    'ReceivedAsync',
    'UIRequest',
    'ListMIBReceived',
    'ListNewControl',
    'ListEvent',
    'ListNewList',
    'GetNotificationAttachmentURL',
    'GetNotificationAttachmentFile',
    'GetNotificationAttachmentBytes',
    'FinishedWithNotificationAttachment',
    'OnProjectLocked',
    'OnLocaleChanged',
    'OnProjectPropertyChanged',
    'OnZigbeeNodeOffline',
    'OnProjectLoading',
    'OnLatitudeChanged',
    'OnCodeItemRemoved',
    'OnPhysicalDeviceAdded',
    'OnVariableRemoved',
    'OnSystemUpdateStarted',
    'OnVariableBindingRemoved',
    'OnSDDPDeviceStatus',
    'OnDeviceUserInitiatedRemove',
    'OnTimezoneChanged',
    'OnProjectClear',
    'OnSongAddedToPlaylist',
    'OnItemDataChanged',
    'OnMediaSessionVolumeLevelChanged',
    'OnAuthorizedConnectionDisconnected',
    'OnZigbeeDuplicateMesh',
    'OnZigbeeNetworkHealth',
    'OnMediaSessionMediaInfoChanged',
    'OnEventModified',
    'OnTimeChanged',
    'OnCodeItemCommandUpdated',
    'OnItemAdded',
    'OnSongRemovedFromPlaylist',
    'OnItemMoved',
    'OnEventAdded',
    'OnSystemShutDown',
    'OnProjectLoaded',
    'OnDataToUI',
    'OnMediaSessionAdded',
    'OnZigbeeNodesChanged',
    'OnDiscoveredDeviceChanged',
    'OnCodeItemAddedToExpression',
    'OnBindingEntryAdded',
    'OnScheduledEvent',
    'OnMediaDataRemoved',
    'OnVariableAdded',
    'OnEventRemoved',
    'OnControllerDisabled',
    'OnMediaSessionMuteStateChanged',
    'OnMediaDeviceChanged',
    'OnDeviceOnline',
    'OnMediaSessionDiscreteMuteChanged',
    'OnVariableRemovedFromBinding',
    'OnZigbeeNodeUpdateSucceeded',
    'OnZigbeeMeshChanged',
    'OnItemNameChanged',
    'OnCodeItemEnabled',
    'OnZigbeeZserverChanged',
    'OnZigbeeZapsChanged',
    'OnBindingEntryRenamed',
    'OnBindingEntryRemoved',
    'OnBindingAdded',
    'OnPhysicalDeviceRemoved',
    'OnNetworkBindingAdded',
    'OnDeviceAlreadyIdentified',
    'OnDeviceIPAddressChanged',
    'OnDeviceIdentifying',
    'OnVariableBindingAdded',
    'OnNetworkBindingUnregistered',
    'OnDiscoveredDeviceRemoved',
    'OnDeviceCancelIdentify',
    'OnDiscoveredDeviceAdded',
    'OnDriverAdded',
    'OnMediaSessionChanged',
    'OnDriverDisabled',
    'OnSDDPDeviceDiscover',
    'OnCIDRRulesChanged',
    'OnDirectorIPAddressChanged',
    'OnAccountInfoUpdating',
    'OnDevicePreIdentify',
    'OnZigBeeStickPresent',
    'OnDeviceIdentified',
    'OnProjectNew',
    'OnMediaDeviceRemoved',
    'OnConnectionAuthorized',
    'OnNetworkBindingRemoved',
    'OnMediaSessionSliderTargetVolumeReached',
    'OnPIP',
    'OnMediaSessionRemoved',
    'OnVariableBindingRenamed',
    'OnUserVariableAdded',
    'OnAccountInfoUpdated',
    'OnDeviceOffline',
    'OnZigbeeNodeOnline',
    'OnVariableRenamed',
    'OnZigBeeStickRemoved',
    'OnSystemUpdateFinished',
    'OnZigbeeNodeUpdateStatus',
    'OnDeviceIdentifiedNoLicense',
    'OnProjectEnterLock',
    'OnNetworkBindingAddressChanged',
    'OnProjectLeaveLock',
    'OnMediaInfoModified',
    'OnMediaDeviceAdded',
    'OnNetworkBindingStatusChanged',
    'OnMediaSessionVolumeSliderStateChanged',
    'OnSearchTypeFound',
    'OnMediaRemovedFromDevice',
    'OnMediaSessionDiscreteVolumeChanged',
    'OnAlive',
    'OnProjectChanged',
    'OnLongitudeChanged',
    'OnNetworkBindingRegistered',
    'OnItemRemoved',
    'OnDeviceFirmwareChanged',
    'OnCodeItemAdded',
    'OnBindingRemoved',
    'OnCodeItemMoved',
    'OnZigbeeNodeUpdateFailed',
    'OnMediaInfoAdded',
    'OnZipcodeChanged',
    'OnVariableAddedToBinding',
    'OnAll',
    'OnDeviceDataChanged',
    'OnAccessModeChanged',
    'OnDeviceDiscovered',
    'OnSysmanResponse',
    -- Programming conditionals and dynamic commands. Composer and Director
    -- read what these return, and a stub returning nothing reads exactly as
    -- no handler (measured on hardware): static XML commands and conditionals
    -- are still listed, and an untestable condition is false.
    'TestCondition',
    'GetConditionals',
    'GetCommands',
    'GetCommandParamList',
    'OnZigbeeOnlineStatusChanged',
    'OnZigbeePacketIn',
    'OnZigbeePacketSuccess',
    'OnZigbeePacketFailed',
    'OnPoll',
    'OnDriverRemovedFromProject',
}

-- Every handler name, as a set.
local HANDLER_NAME_SET = {}
for _, name in ipairs(HANDLER_NAMES) do HANDLER_NAME_SET[name] = true end

-- Lua's own global functions. A call names a driver function, never one of
-- these, so a mistyped or hostile name can't reach loadstring or require.
local LUA_BUILTINS = {
    assert = true, collectgarbage = true, dofile = true, error = true,
    gcinfo = true, getfenv = true, getmetatable = true, ipairs = true,
    load = true, loadfile = true, loadstring = true, module = true,
    newproxy = true, next = true, pairs = true, pcall = true, print = true,
    rawequal = true, rawget = true, rawlen = true, rawset = true,
    require = true, select = true, setfenv = true, setmetatable = true,
    tonumber = true, tostring = true, type = true, unpack = true,
    xpcall = true,
}

-- The driver's own handlers, captured before the harness replaces the
-- globals. Unimplemented names are simply absent.
local function captureDriverHandlers()
    local handlers = {}
    for _, name in ipairs(HANDLER_NAMES) do
        handlers[name] = _G[name]
    end
    return handlers
end

local _M = (function()
    local anvil = {
        HandlerNames = HANDLER_NAMES,
        EventHandlers = captureDriverHandlers(),

        SEND_DATA_COMMAND = "DRIVER_DATA",
        AGENT_DRIVER_FILENAME = "anvil-agent.c4z",
        -- The production agent. When it is installed the SDK binds to it and
        -- never looks for the Anvil Agent.
        DRIVERFORGE_AGENT_DRIVER_FILENAME = "driverforge-agent.c4z",
        _token = nil,
        -- Resolved on first use by driverFileName(), never at Init.
        _driverFileName = nil,
        _driverVersion = "unknown",
        -- SDK version, set from src/version.lua via harness.lua at Init.
        -- Sent on every envelope so the agent (and ingestion) can track
        -- which SDK versions are running on the deployed fleet.
        _sdkVersion = "unknown",
        _clientOptions = nil,
        -- Override for which agent device to discover, from Driverforge:Init opts
        -- (opts.agentDriverName). Lets a driver built for a dev/staging agent
        -- target e.g. "anvil-agent-dev.c4z" via its own env config. nil →
        -- the AGENT_DRIVER_FILENAME default. SDK-internal: never sent to the
        -- agent, and only ever selects this driver's OWN send target.
        _agentDriverName = nil,
        -- The same, for the Driverforge Agent (opts.driverforgeAgentDriverName).
        _driverforgeAgentDriverName = nil,
        -- Under `driverforge run`, where verified invocations go instead of
        -- the driver's own functions (opts.forwardInvocation).
        _forwardInvocation = nil,
        -- The handler globals run's stub forwards to the developer's machine
        -- (opts.forwardedHandlers): their calls go the same way.
        _forwardedHandlers = nil,
        -- Which kind of agent telemetry is bound to: "anvil" or "driverforge".
        -- Everything that differs between the two keys off this, never off a
        -- filename.
        _agentKind = nil,
        -- Normalised `fleet` options when the driver opted into Fleet, nil
        -- otherwise. Without it a Driverforge Agent receives no telemetry.
        _fleet = nil,
        -- Property values as of the last change the SDK saw (see
        -- snapshotProperties), nil until late init.
        _propertyValues = nil,
        _eventLastLogs = {},
        _eventStacktraces = {},
        _errorMessages = {},
        _agentReady = false,
        _eventQueue = Queue.new(),
        -- Upper bound on envelopes buffered before the agent is ready.
        -- The queue drains only when start() runs; if that never happens
        -- (agent never installed, or the late-init global was clobbered)
        -- an unbounded buffer becomes a slow memory leak on the controller.
        MAX_QUEUED_EVENTS = 500,
        _currentTraceId = nil,
        _currentSpanId = nil,
        _currentEventName = nil,
        _hasLateInited = false,
        _debugEnabled = false,
        -- The controller OS this SDK needs, for the one message a driver author
        -- will actually read. 3.3.1 rather than the 3.3.0 that REQUIRED_C4_
        -- CAPABILITIES literally implies: telemetry only goes anywhere with the
        -- agent installed, and the agent needs 3.3.1, so quoting a lower number
        -- would send someone chasing a configuration that cannot work.
        MINIMUM_OS = "3.3.1",
        -- Set at load when the runtime is below the SDK's floor: a
        -- comma-separated list of the C4 capabilities it lacks. Non-nil means
        -- the SDK has switched itself off — every handler forwards raw, nothing
        -- is captured, nothing is queued, nothing is retained.
        _unsupportedRuntime = nil,
    }

    function anvil:debug(...)
        if self._debugEnabled then
            -- select('#', ...), not #{...}: an embedded nil argument must
            -- not truncate the message.
            local parts = {}
            for i = 1, select('#', ...) do parts[i] = tostring(select(i, ...)) end
            print(table.concat(parts))
        end
    end

    function anvil:initDebugCache()
        self._debugEnabled = (Properties["Anvil Debug Logging"] == "On")
    end

    -- Copy every property's current value. OnPropertyChanged fires after
    -- Director has changed Properties, so this copy is the only record of the
    -- value a property changed from.
    function anvil:snapshotProperties()
        local values = {}
        if type(Properties) == "table" then
            for name, value in pairs(Properties) do values[name] = value end
        end
        self._propertyValues = values
    end

    -- An OnPropertyChanged event's context: the property's previous and new
    -- values. A property whose name looks secret has both values redacted.
    -- `from` overrides the snapshot when the caller read it before changing
    -- the property; the snapshot then moves to the new value. A property the
    -- snapshot never saw has no `from`.
    function anvil:propertyChangeContext(name, to, from)
        local values = self._propertyValues
        if from == nil and values then from = values[name] end
        if values then values[name] = to end
        if Redact.isSecretName(name, self._fleet and self._fleet.redact) then
            if from ~= nil then from = Redact.REDACTED end
            if to ~= nil then to = Redact.REDACTED end
        end
        return { property = { name = name, from = Redact.copy(from), to = Redact.copy(to) } }
    end

    function anvil:refreshDebugCache(propertyName)
        if propertyName == "Anvil Debug Logging" then
            self._debugEnabled = (Properties["Anvil Debug Logging"] == "On")
        end
    end

    -- Run a block of SDK-internal work (telemetry, serialization, queueing)
    -- isolated from the driver. A throw inside fn is, by construction, an
    -- SDK-origin fault: it is swallowed and routed to the SDK fault sink, and
    -- can never surface to the driver or the Director. Attribution is
    -- structural — an error caught here is definitionally the SDK's, so there
    -- is no stack-parsing "whose fault?" guess. Returns whether fn succeeded.
    function anvil:runSdkWork(label, fn)
        local ok, err = pcall(fn)
        if not ok then
            self:reportSdkFault(label, err)
        end
        return ok
    end

    -- Report an SDK-internal fault. This runs only when the SDK is already
    -- malfunctioning, so it must be maximally defensive: it guards its own
    -- body in pcall and refuses to re-enter (a fault raised while reporting a
    -- fault degrades to nothing rather than looping). For now it leaves a
    -- local breadcrumb via the controller error log; routing SDK faults to
    -- the SDK team's own Anvil project (tagged origin=sdk, via the agent) is a
    -- later change — this is the seam it will hook.
    function anvil:reportSdkFault(label, err)
        if self._inSdkFaultReport then return end
        self._inSdkFaultReport = true
        -- Local breadcrumb: the guaranteed floor, even if the agent path is the
        -- thing malfunctioning. Always left.
        pcall(function()
            local msg = "Anvil SDK internal fault [" .. tostring(label) .. "]: " .. tostring(err)
            if C4 and C4.ErrorLog then C4:ErrorLog(msg) else print(msg) end
        end)
        -- Best-effort: forward to the agent tagged origin=sdk so the fault
        -- reaches the SDK team's Anvil project (the agent routes by origin),
        -- never the customer's error stream. Guarded — a failure here degrades
        -- to the breadcrumb above — and the _inSdkFaultReport guard means a
        -- fault raised WHILE reporting can't trigger another report.
        pcall(function() self:sendSdkFault(label, err) end)
        self._inSdkFaultReport = false
    end

    -- Forward an SDK-internal fault to the agent as an origin=sdk envelope. Sent
    -- down the ordinary DriverData channel (no new peer-callable action); the
    -- agent branches on origin and publishes it to the SDK team's project. No
    -- queueing: faults are not backfilled, and the local breadcrumb already
    -- holds the record if the agent isn't ready.
    function anvil:sendSdkFault(label, err)
        if not self:isAgentReady() then return end
        local envelope = self:generatePayload("error", {
            origin = "sdk",
            eventName = tostring(label),
            errorMessage = tostring(err),
            sdkVersion = self._sdkVersion,
        })
        -- Top-level marker the agent reads before touching the payload.
        envelope["origin"] = "sdk"
        C4:SendToDevice(self.AGENT_DEVICE_ID, self.SEND_DATA_COMMAND,
            { payload = C4:JsonEncode(envelope) }, false, false)
    end

    -- Late-init boundary self-test — the highest-leverage guard. Once an agent
    -- has been found, and before it is challenged, push a sentinel argument, return value and error
    -- through the REAL instrument() path and assert round-trip fidelity across
    -- the driver-observable channels (args in, returns out, error out). If the
    -- boundary does not preserve them on this runtime — a future regression, or
    -- an unexpected Lua flavour — DISABLE instrumentation and fail open (drivers
    -- run raw) with a single SDK diagnostic, rather than let the SDK corrupt or
    -- crash a driver. On a Lua-5.1 runtime this check turns the whole Issue-1
    -- arg-drop into a one-line warning instead of a load-time crash.
    --
    -- Attribution here is at the boundary, before the driver runs — so it
    -- catches faults that would otherwise detonate inside driver code and read
    -- as the customer's bug. Telemetry is silenced for the probe: this tests
    -- the forward contract, not the reporting path (whose faults 3.1 contains).
    function anvil:runBoundarySelfTest()
        -- Below the floor there is no instrumentation left to self-test: the
        -- probe already disabled it, so the forward path under test is the raw
        -- pass-through and reporting a "failure" would be noise.
        if self._unsupportedRuntime then return true end

        local ARG, RET = {}, {}            -- unique identities: == only if truly round-tripped
        local BOOM = "anvil-selftest-boom-" .. tostring(RET)

        local realSend, realTb, realTiming = self.sendData, self.traceback, self.recordHandlerTiming
        self.sendData = function() end
        self.traceback = function() end
        self.recordHandlerTiming = function() end

        local passed = false
        pcall(function()
            local gotArg
            local r1, r2 = self:instrument("__anvilSelfTest", function(a, b)
                gotArg = a
                return RET, b
            end, ARG, 7)
            local forwardOk = (gotArg == ARG) and (r1 == RET) and (r2 == 7)

            local threwOk, err = pcall(function()
                self:instrument("__anvilSelfTest", function() error(BOOM) end)
            end)
            local errorOk = (not threwOk) and type(err) == "string" and err:find(BOOM, 1, true) ~= nil

            passed = forwardOk and errorOk
        end)

        self.sendData, self.traceback, self.recordHandlerTiming = realSend, realTb, realTiming

        if not passed then
            self._instrumentationDisabled = true
            self:goDark()
            self:reportSdkFault("boundary-self-test",
                "instrumentation self-test failed: a driver-observable channel "
                .. "was not preserved; running uninstrumented")
        end
        return passed
    end

    function anvil:traceback(traceId, errorMessage, stackTrace)
        self._eventStacktraces[traceId] = stackTrace
        self._errorMessages[traceId] = errorText(errorMessage)
    end

    -- W3C-shaped hex id from a random UUID: strip hyphens, lowercase,
    -- take the leading bytes. 16 bytes → traceId, 8 bytes → spanId.
    local function randomHex(byteCount)
        local hex = (C4:UUID("RANDOM"):gsub("-", "")):lower()
        return hex:sub(1, byteCount * 2)
    end

    -- Default mapping of canonical log levels to method names on a logger
    local DEFAULT_LOG_MAP = {
        fatal = "fatal",
        error = "error",
        warn = "warn",
        info = "info",
        debug = "debug",
        trace = "trace",
    }

    -- Resolve which method name on the caller's logger corresponds to
    -- a given canonical level. Priority order:
    --   1. Explicit `logMap[canonicalLevel]` — wins (semantic override
    --      path, e.g. mapping `fatal` to a method named `Alert`)
    --   2. Canonical lowercase — `info`
    --   3. PascalCase — `Info`
    --   4. UPPERCASE — `INFO`
    --
    -- Drivers using c4_log (Snap One's standard, PascalCase) or any
    -- other reasonable case convention work with `logMap = nil`.
    -- Drivers only need to supply a `logMap` entry for genuinely
    -- *renamed* methods, not for case-only differences.
    --
    -- If a logger has multiple variants for the same level (`info`
    -- AND `Info`), priority-order picks the first; we don't wrap all
    -- variants because of the delegation footgun (if `Info` calls
    -- `self:info` internally and we wrap both, every call would
    -- forward twice). The ambiguity is surfaced via anvil:debug so a
    -- developer with debug logging on can spot it.
    local function resolveMethodName(logger, canonicalLevel, logMap)
        if logMap and logMap[canonicalLevel] then
            return logMap[canonicalLevel], { logMap[canonicalLevel] }
        end

        local variants = {
            canonicalLevel,
            canonicalLevel:sub(1, 1):upper() .. canonicalLevel:sub(2),
            canonicalLevel:upper(),
        }

        local found
        local allFound = {}
        for _, name in ipairs(variants) do
            if type(logger[name]) == "function" then
                if not found then found = name end
                table.insert(allFound, name)
            end
        end
        return found, allFound
    end

    -- Wrap the caller's logger so existing call sites in the driver
    -- (Log:Info, Log:Error, etc.) auto-forward to Anvil without any
    -- code change at the call site.
    --
    -- The driver passes its own logger into Driverforge:Init via opts.logger.
    -- Earlier versions created a *new* proxy table and stored it on
    -- Anvil.logger; nothing read that field, so the proxy was dead and
    -- the driver had to manually call Anvil:ForwardLog from inside its
    -- own log methods to get anything into Anvil.
    --
    -- This function instead mutates the caller's logger table in place:
    -- each method named in the (default + caller-supplied) logMap is
    -- replaced with a wrapper that forwards to Anvil first, then
    -- delegates to the original. Idempotent — guarded against
    -- double-wrap on a re-Init via the _anvilWrapped flag.
    --
    -- Note: this does mutate a table the caller owns. The contract is
    -- documented; in practice the driver's logger is a singleton that
    -- already exists to be poked at, so the surprise factor is low.
    function anvil:installLoggerProxy(logger, logMap)
        -- Remembered so goDark can undo it and a later verified agent can
        -- redo it, whatever the state when Init ran.
        self._loggerProxyTarget = { logger = logger, logMap = logMap }
        if self._instrumentationDisabled
            or (self._hasLateInited and not self:isAgentInstalled()) then
            return
        end
        if logger._anvilWrapped then
            return
        end

        -- What each wrapped field held before, as a raw field: a method the
        -- logger inherits through a metatable must come back as no field, not
        -- as a copy of the inherited function.
        local replaced = {}

        for canonicalLevel, _ in pairs(DEFAULT_LOG_MAP) do
            local methodName, allFound = resolveMethodName(logger, canonicalLevel, logMap)
            if methodName then
                if #allFound > 1 then
                    self:debug(
                        "Multiple method variants for level '" .. canonicalLevel ..
                        "': " .. table.concat(allFound, ", ") ..
                        ". Wrapping '" .. methodName ..
                        "'. Set logMap." .. canonicalLevel ..
                        " to override."
                    )
                end

                local original = logger[methodName]
                local levelName = string.upper(canonicalLevel)
                local wrapper
                wrapper = function(self, ...)
                    -- Support both call styles: colon (`Log:Info("x")`,
                    -- self == the logger) and dot (`Log.Info("x")`, where
                    -- what lands in `self` is really the first message
                    -- argument). Only the FORWARDED arguments depend on the
                    -- distinction — the delegation to the original method
                    -- passes every argument through verbatim either way, so
                    -- the driver's own logging behaviour is untouched.
                    if self == logger then
                        anvil:forwardLogArgs(levelName, pack(...))
                    else
                        anvil:forwardLogArgs(levelName, pack(self, ...))
                    end
                    return original(self, ...)
                end
                replaced[methodName] = { raw = rawget(logger, methodName), wrapper = wrapper }
                logger[methodName] = wrapper
            end
        end

        logger._anvilWrapped = true
        self._loggerProxy = { logger = logger, replaced = replaced }
    end

    -- Put the driver's logger back as it was: each method the proxy replaced,
    -- unless the driver has since replaced it again, and no marker field.
    function anvil:uninstallLoggerProxy()
        local proxy = self._loggerProxy
        if not proxy then return end
        self._loggerProxy = nil
        for methodName, entry in pairs(proxy.replaced) do
            if rawget(proxy.logger, methodName) == entry.wrapper then
                rawset(proxy.logger, methodName, entry.raw)
            end
        end
        rawset(proxy.logger, "_anvilWrapped", nil)
    end

    function anvil:reinstallLoggerProxy()
        local target = self._loggerProxyTarget
        if target and not self._loggerProxy then
            self:installLoggerProxy(target.logger, target.logMap)
        end
    end

    -- Cache for parameter names to avoid repeated source parsing
    local _parameterCache = {}

    -- Extract parameter names from a function's source definition
    -- Returns: array of parameter names, or nil if unable to determine
    local function getFunctionParameters(func)
        -- Check cache first
        if _parameterCache[func] ~= nil then
            return _parameterCache[func] or nil
        end

        local info = debug.getinfo(func, "Su")

        -- C functions don't have extractable parameter names
        if info.what == "C" then
            _parameterCache[func] = false
            return nil
        end

        -- Try debug.getlocal with a function value — a LuaJIT/5.2 capability.
        -- On a runtime without it the call RAISES, and this runs before the
        -- handler's xpcall, so an unguarded probe would turn instrumentation
        -- itself into the crash. Degrade to positional args instead.
        local params = {}
        local i = 1
        while true do
            local ok, name = pcall(debug.getlocal, func, i)
            if not ok or not name then break end
            if name:sub(1, 1) == "(" then break end  -- Stop at varargs/internals
            params[i] = name
            i = i + 1
        end

        if #params > 0 then
            _parameterCache[func] = params
            return params
        end

        _parameterCache[func] = false
        return nil
    end

    -- Build a table mapping parameter names to argument values
    -- Falls back to numeric indices if names unavailable
    -- Maps args onto paramNames, the function's parameters in order.
    local function nameArgs(paramNames, args)
        if not paramNames or #paramNames == 0 then
            return args  -- Return numeric-indexed as-is
        end

        local namedArgs = {}
        local argCount = #args

        -- Map named parameters
        for i, name in ipairs(paramNames) do
            if i <= argCount then
                namedArgs[name] = args[i]
            end
        end

        -- Handle extra arguments (varargs) with numeric indices
        for i = #paramNames + 1, argCount do
            namedArgs[i] = args[i]
        end

        return namedArgs, paramNames
    end

    local function buildNamedArgs(func, args)
        return nameArgs(getFunctionParameters(func), args)
    end

    -- Handlers whose arguments and return values must never appear in telemetry
    local SensitiveHandlers = {
        GetPrivateKeyPassword = true,
    }

    -- === Handler globals ===
    --
    -- The SDK takes a Director callback global only while it has a use for it,
    -- and gives it back otherwise. Ownership is tracked per name:
    -- _installedGlobals[name] is the wrapper the SDK put in _G, so every
    -- install and restore can check that _G still holds it. A driver that
    -- replaced a handler after the SDK took it keeps its replacement.
    --
    -- The lifecycle:
    --   load            wrappers for the driver's implemented handlers, plus
    --                   OnDriverLateInit (installInitHandlers). The init window
    --                   is the one span the SDK captures before it knows
    --                   whether an agent exists, and it is bounded.
    --   agent found     ExecuteCommand, so the verification proof can arrive
    --                   (armProtocolHandlers)
    --   agent verified  every known handler, implemented or not, for the
    --                   Anvil Agent; only the implemented ones for the
    --                   Driverforge Agent, which records no per-callback
    --                   events (activateHandlers)
    --   no agent, or    every global back to the driver's own value, nil
    --   failed / off    included (goDark). An agent installed after the
    --                   driver loaded is found on the driver's next load,
    --                   or sooner by the discovery loop when the driver
    --                   opted into a surface that needs one.
    anvil._installedGlobals = {}
    anvil._specialWrappers = {}
    local _genericWrappers = {}

    -- Handlers whose global is not optional to the SDK's own protocol. Only
    -- these get the clobber warning: replacing any other handler after the
    -- require loses that handler's telemetry, not the SDK's ability to start.
    local PROTOCOL_GLOBALS = {
        OnDriverLateInit = true,
        ExecuteCommand = true,
    }

    -- The harness defines the wrappers that do more than instrument (late-init
    -- discovery, the proof intercept, the debug-property cache).
    function anvil:registerSpecialWrappers(wrappers)
        for name, fn in pairs(wrappers) do self._specialWrappers[name] = fn end
    end

    -- One stable function per name, so identity checks against _G hold.
    function anvil:wrapperFor(name)
        local special = self._specialWrappers[name]
        if special then return special end
        local wrapper = _genericWrappers[name]
        if not wrapper then
            wrapper = function(...)
                return anvil:instrument(name, anvil.EventHandlers[name], ...)
            end
            _genericWrappers[name] = wrapper
        end
        return wrapper
    end

    -- Take one global. The driver's current value is recaptured first: after a
    -- goDark the driver may have assigned the global itself, and that is the
    -- handler a later wrapper must delegate to.
    function anvil:installGlobal(name)
        local wrapper = self:wrapperFor(name)
        local current = _G[name]
        if current == wrapper then
            self._installedGlobals[name] = wrapper
            return
        end
        self.EventHandlers[name] = current
        _G[name] = wrapper
        self._installedGlobals[name] = wrapper
        if current ~= nil then
            Diagnostics.registerFunction(current, { functionName = name, role = "driver" })
        end
        Diagnostics.registerFunction(wrapper, { functionName = name, role = "sdk" })
    end

    -- Give one global back, unless the driver has already replaced it.
    function anvil:restoreGlobal(name)
        local wrapper = self._installedGlobals[name]
        if not wrapper then return end
        self._installedGlobals[name] = nil
        if _G[name] == wrapper then
            _G[name] = self.EventHandlers[name]
        end
    end

    -- At load: only what the init window can observe. Below the runtime floor
    -- the SDK is off, so it takes nothing at all.
    function anvil:installInitHandlers()
        if self._unsupportedRuntime then return end
        for _, name in ipairs(HANDLER_NAMES) do
            if name == "OnDriverLateInit" or self.EventHandlers[name] ~= nil then
                self:installGlobal(name)
            end
        end
    end

    -- An agent was discovered and is about to be challenged: its proof and
    -- readiness announcement arrive through ExecuteCommand.
    function anvil:armProtocolHandlers()
        if self._instrumentationDisabled then return end
        self:installGlobal("ExecuteCommand")
    end

    -- A verified agent is receiving telemetry: take every known handler, so a
    -- call to one the driver does not implement is recorded as such. Fleet
    -- records no per-callback events, so for the Driverforge Agent there is
    -- nothing to learn from an unimplemented handler and the SDK leaves those
    -- globals alone.
    function anvil:activateHandlers()
        if self._instrumentationDisabled then return end
        local fleet = self._agentKind == "driverforge"
        for _, name in ipairs(HANDLER_NAMES) do
            if not fleet or self.EventHandlers[name] ~= nil or PROTOCOL_GLOBALS[name]
                or self._specialWrappers[name] then
                self:installGlobal(name)
            end
        end
        self:reinstallLoggerProxy()
    end

    -- No agent, a failed verification, or instrumentation switched off: hand
    -- every global back so the driver runs as if the SDK were not vendored.
    -- `keep` names the globals the SDK still needs (a pending re-challenge);
    -- each is installed if it is not already.
    function anvil:goDark(keep)
        keep = keep or {}
        -- A bound surface still listening for its protocol commands keeps
        -- ExecuteCommand, whatever telemetry is doing.
        if self._surfaces and Surfaces.needsCommands(self._surfaces) then
            keep.ExecuteCommand = true
        end
        for name in pairs(self._installedGlobals) do
            if not keep[name] then self:restoreGlobal(name) end
        end
        for name in pairs(keep) do self:installGlobal(name) end
        self:uninstallLoggerProxy()
    end

    -- One-shot: by the first instrumented call the driver chunk has fully
    -- executed, so any clobbering of a harness-owned global has happened.
    -- The failure this catches is otherwise silent — a replaced
    -- OnDriverLateInit means the SDK never initialises and telemetry just
    -- queues until the cap discards it.
    function anvil:warnIfHandlerGlobalsClobbered()
        if self._clobberChecked then return end
        self._clobberChecked = true
        for name, harnessFn in pairs(self._installedGlobals) do
            if PROTOCOL_GLOBALS[name] and _G[name] ~= harnessFn then
                print("Anvil: WARNING - _G." .. name .. " was redefined after the Anvil SDK was required."
                    .. " Define all C4 handlers BEFORE requiring the SDK;"
                    .. " with this global replaced, Anvil telemetry cannot start.")
            end
        end
    end

    function anvil:instrument(name, func, ...)
        return self:instrumentWithTrace(nil, name, func, ...)
    end

    function anvil:instrumentWithTrace(invocation, name, func, ...)
        -- Fail-open: the init boundary self-test found instrumentation unsafe
        -- on this runtime, so forward the call raw and emit nothing. A direct
        -- call preserves args/returns/errors exactly, so the driver runs as if
        -- the SDK were absent. See runBoundarySelfTest.
        if self._instrumentationDisabled then
            if func ~= nil then return func(...) end
            return
        end

        self:warnIfHandlerGlobalsClobbered()

        local isImplemented = func ~= nil
        local isSensitive = SensitiveHandlers[name]

        -- If the agent isn't installed just call the function and don't do
        -- any instrumentation. An agent must be on the controller before the
        -- driver loads: one installed later is found when the driver is next
        -- loaded, because listening for it would mean defining OnDriverAdded
        -- on every agent-less controller.
        if self._hasLateInited and not self:isAgentInstalled() then
            if isImplemented then return func(...) end
            return
        end

        -- Each C4 entry-point invocation is a trace root. traceId
        -- is the event's correlation key (1:1); spanId is its root span.
        local traceId = invocation and invocation.traceId or randomHex(16)
        local replayOf = invocation and invocation.replayOf
        -- What the SDK knows about the call beyond its arguments, such as a
        -- property's previous value. Telemetry only: the handler never sees it.
        local context = invocation and invocation.context
        -- Under driverforge run a forwarded callback runs on the developer's
        -- machine: record it when that machine answers, as an invocation is.
        if isImplemented and not invocation and self._forwardInvocation
            and self._forwardedHandlers and self._forwardedHandlers[name] then
            self:forwardInvocation({ traceId = traceId }, name, pack(...))
            return
        end

        local spanId = randomHex(8)

        self:debug(name, " being wrapped by Anvil collector (Trace ID: ", traceId, ")")

        if not isImplemented then
            -- Unimplemented method: send event with zero duration, no execution
            local now = C4:GetTime()
            local rawArgs = { ... }
            local payloadArgs = isSensitive and "[REDACTED]" or rawArgs
            local envelope = self:generateEventPayload(traceId, spanId, name, payloadArgs, now, now, 0, true, nil, nil, nil, nil, false, replayOf)
            envelope.payload.context = context
            self:sendData(envelope)
            return
        end

        -- Nested handlers own their logs while running, then restore the
        -- enclosing event so its remaining logs keep their original owner.
        local parentTraceId, parentSpanId, parentEventName =
            self._currentTraceId, self._currentSpanId, self._currentEventName
        self._currentTraceId = traceId
        self._currentSpanId = spanId
        self._currentEventName = name

        -- Capture the handler's args arity- and nil-exact for the call below.
        -- The call unpacks them explicitly rather than relying on xpcall
        -- forwarding trailing args to func: that is a Lua 5.2 feature the C4
        -- LuaJIT runtime does NOT have, so `xpcall(func, msgh, ...)` there
        -- silently invokes func with zero args — dropping e.g. sProperty and
        -- crashing a handler that was actually given its argument. Only bites
        -- calls made *before* late-init: the agent-not-installed short-circuit
        -- above forwards via a direct `func(...)`, so the gap stayed hidden
        -- until an instrumented handler ran during OnDriverInit. The setTimer
        -- wrapper already uses this explicit-unpack form for the same reason.
        local callArgs = pack(...)

        local startTime = C4:GetTime()
        -- Save the original error before diagnostics so capture failure cannot
        -- replace it. Capture while the failing driver's frames are still live.
        local caughtError, caughtStack, errorSaved, isReraise
        local function onError(errorMessage)
            if errorSaved then return end
            errorSaved = true
            caughtError = errorMessage
            isReraise = isSdkRethrow(onError)
            if not isReraise then
                caughtStack = Diagnostics.capture({ captureKind = "exception", boundary = onError })
            end
        end
        local results = pack(xpcall(function()
            return func(unpack(callArgs, 1, callArgs.n))
        end, onError))
        local success, result = results[1], results[2]
        local endTime = C4:GetTime()

        -- Fleet's Insights health: one timing sample per call, folded into
        -- the current window. Isolated like everything below.
        if self._fleet then
            self:runSdkWork("timing:" .. name, function()
                self:recordHandlerTiming(name, endTime - startTime, not success)
            end)
        end

        -- === Telemetry: fully isolated from the driver. Any throw here is
        -- SDK-origin by construction; runSdkWork swallows it, routes it to the
        -- SDK fault sink, and CANNOT change what the driver returns or raises
        -- below. Nothing in this block is on the driver's critical path. ===
        -- A re-raise from an inner instrument frame: the error was already
        -- reported there, so this (outer) frame records its own event but must
        -- NOT emit a second error report for the same throw.
        self:runSdkWork("instrument:" .. name, function()
            self:debug("Finished executing wrapped function ", name, " (", endTime - startTime, "ms)")
            self:recordEvent({
                traceId = traceId, spanId = spanId, name = name, func = func,
                args = callArgs, startTime = startTime, endTime = endTime,
                results = results, caughtError = caughtError, caughtStack = caughtStack,
                isReraise = isReraise, context = context, replayOf = replayOf,
            })
        end)

        -- Restore context even if telemetry failed, and before any rethrow.
        -- Only this invocation's retained data is discarded.
        self._currentTraceId = parentTraceId
        self._currentSpanId = parentSpanId
        self._currentEventName = parentEventName
        self._eventLastLogs[traceId] = nil
        self._eventStacktraces[traceId] = nil
        self._errorMessages[traceId] = nil

        if not success then rethrow(caughtError) end

        -- results[1] is xpcall's success flag; everything after it is the
        -- handler's full return list, embedded nils included.
        return unpack(results, 2, results.n)
    end

    -- Sends one completed call's event, and its error when it failed. e holds
    -- the call: traceId, spanId, name, func (nil when the function ran
    -- elsewhere, so there are no parameter names to read), args (packed),
    -- startTime, endTime, results (packed, xpcall's flag first), caughtError,
    -- caughtStack, isReraise, context, replayOf and paramNames (the
    -- parameters, when func ran elsewhere and they were read there).
    function anvil:recordEvent(e)
        local traceId, spanId, name, func = e.traceId, e.spanId, e.name, e.func
        local callArgs, results, caughtError, caughtStack, isReraise =
            e.args, e.results, e.caughtError, e.caughtStack, e.isReraise
        local startTime, endTime, context, replayOf = e.startTime, e.endTime, e.context, e.replayOf
        local success, result = results[1], results[2]
        local isSensitive = SensitiveHandlers[name]

        if not success and not isReraise then
            if caughtStack then
                self:traceback(traceId, caughtError, caughtStack)
            else
                -- Stack capture failed (SDK-internal); still report the
                -- error, just without frames.
                self._errorMessages[traceId] = errorText(caughtError)
                self._eventStacktraces[traceId] = failedTrace()
            end
        end

        -- Named args are derived HERE (telemetry-only): introspecting the
        -- handler's parameters can throw, and that must never delay or
        -- corrupt the driver call. A plain array (no pack .n key) keeps the
        -- wire args byte-identical to the prior { ... } form. Redaction
        -- applies to telemetry only — the real args already reached func.
        local plainArgs = {}
        for i = 1, callArgs.n do plainArgs[i] = callArgs[i] end
        local payloadArgs, paramNames
        if isSensitive then payloadArgs = "[REDACTED]"
        elseif func then payloadArgs, paramNames = buildNamedArgs(func, plainArgs)
        else payloadArgs, paramNames = nameArgs(e.paramNames, plainArgs) end

        -- Pre-generate errorId if there's an error (for bidirectional linking)
        local errorId = nil
        if not success and not isReraise then
            errorId = C4:UUID("RANDOM")
        end

        -- Explicit branch, not `isSensitive and nil or result`: with a nil
        -- middle operand that idiom always yields the result, which shipped
        -- the sensitive handler's return value onto the wire.
        local payloadResult = result
        if isSensitive then payloadResult = nil end

        -- The handler's complete return list for the wire, as a dense array
        -- of one-field boxes ({ value = v }; nil boxes to {}) — a Lua table
        -- cannot hold nil and a sparse array does not JSON-encode
        -- predictably, so boxing is what keeps arity and embedded nils
        -- intact through any encoder. `result` (first value) stays alongside
        -- for ingest back-compat.
        local payloadResults = nil
        if success and not isSensitive then
            payloadResults = {}
            for i = 2, results.n do
                payloadResults[i - 1] = { value = results[i] }
            end
        end

        local envelope = self:generateEventPayload(traceId, spanId, name, payloadArgs,
            startTime, endTime, endTime - startTime, success, payloadResult, payloadResults, nil, errorId, true, replayOf)
        envelope.payload.context = context
        if paramNames then
            envelope.payload.tags.replayArgNames = table.concat(paramNames, ",")
        end
        self:sendData(envelope)

        if not success and not isReraise then
            self:sendData(self:generateErrorPayload(
                errorId, traceId, spanId, name, payloadArgs,
                self._errorMessages[traceId], self._eventStacktraces[traceId]))
            self:debug("Error payload sent for event: ", name)
        end
    end

    function anvil:generateLogMessagePayload(logLevelName, strMessage, args, argsTruncated)
        local logMessage = {}
        logMessage["level"] = logLevelName
        logMessage["message"] = strMessage
        -- The call's arguments as plain JSON, present only when one of them
        -- was not a string (see log_args.lua).
        logMessage["args"] = args
        if argsTruncated then logMessage["argsTruncated"] = true end
        logMessage["createdAt"] = C4:GetTime()
        -- A log carries the active event's (traceId, spanId) and name.
        -- A log emitted with no event in flight is its own root trace with
        -- a null spanId and no eventName.
        logMessage["traceId"] = self._currentTraceId or randomHex(16)
        logMessage["spanId"] = self._currentSpanId
        -- eventName mirrors spanId: set (camelCase, as on error payloads)
        -- only for in-event logs; omitted (nil key) for orphan logs.
        if self._currentSpanId then
            logMessage["eventName"] = self._currentEventName
        end

        if self._currentTraceId then
            self._eventLastLogs[self._currentTraceId] = strMessage
        end

        return self:generatePayload("log", logMessage)
    end

    function anvil:generateEventPayload(traceId, spanId, name, args, startedAt, finishedAt, duration, success, result, results, stacktrace, errorId, implemented, replayOf)
        local payload = {}
        -- Event identity is (traceId, spanId). traceId is the
        -- 1:1 correlation key logs/errors reference; spanId is the root
        -- span. source marks this as a Control4-sourced root span.
        payload["traceId"] = traceId
        payload["spanId"] = spanId
        payload["source"] = "control4"
        payload["name"] = name
        payload["args"] = args
        payload["startedAt"] = startedAt
        payload["finishedAt"] = finishedAt
        payload["duration"] = duration
        payload["result"] = result
        payload["results"] = results
        payload["status"] = success and "ok" or "error"
        payload["implemented"] = implemented

        if errorId then
            payload["errorId"] = errorId
        end

        if (self._eventLastLogs[traceId]) then
            payload["lastLog"] = self._eventLastLogs[traceId]
        end

        if (self._eventStacktraces[traceId]) then
            payload["stacktrace"] = self._eventStacktraces[traceId]
        end

        if (self._errorMessages[traceId]) then
            payload["errorMessage"] = self._errorMessages[traceId]
        end

        local envelope = self:generatePayload("event", payload)
        if replayOf then payload.tags.replayOf = replayOf end
        -- A filename can have several running instances on the same controller.
        -- Preserve Director's instance ID so any captured call can be replayed
        -- on the instance that made it. C4 calls don't belong in OnDriverInit.
        if name ~= "OnDriverInit" then
            local ok, deviceId = pcall(function() return C4:GetDeviceID() end)
            if ok and tonumber(deviceId) and tonumber(deviceId) > 0 then
                payload.tags.driverDeviceId = tostring(deviceId)
            end
        end
        return envelope
    end

    -- The driver's own filename, which is how telemetry is attributed to a
    -- driver. Resolved on first use rather than at Init: it is needed for
    -- attribution and nothing else, so a driver using only the licence surface
    -- never calls it — and never inherits the OS version that provides it
    -- (C4:GetDriverFileName is 3.3.0; licensing is not). Memoized because it
    -- cannot change for the life of a loaded driver.
    --
    -- Never substituted with a placeholder: a wrong attribution key is worse
    -- than an absent one. On any runtime the SDK is enabled for, this resolves.
    function anvil:driverFileName()
        if self._driverFileName == nil then
            local ok, name = pcall(function() return C4:GetDriverFileName() end)
            if ok and type(name) == "string" and name ~= "" then
                self._driverFileName = name
            end
        end
        return self._driverFileName
    end

    function anvil:generatePayload(eventType, data)
        local tags = {}
        tags["controller"] = C4:GetUniqueMAC()
        tags["driver"] = self:driverFileName()

        local event = {}
        data["controller"] = tags["controller"]
        data["driver"] = tags["driver"]
        -- The deployed driver's <version> on every log, event and error, so
        -- telemetry can be read back for one deploy. Errors and the lifecycle
        -- beacon already set it; never overwrite a version the caller chose.
        if data["driverVersion"] == nil then
            data["driverVersion"] = self._driverVersion
        end
        data["tags"] = tags

        event["eventType"] = eventType
        event["payload"] = data
        event["apiKey"] = self._token
        -- SDK version on every envelope. Agent extracts and
        -- includes it in the meta block of the MQTT message it forwards
        -- to ingestion, so Anvil can track per-driver SDK adoption.
        event["sdkVersion"] = self._sdkVersion

        return event
    end

    -- Generate error payload for dedicated error tracking
    function anvil:generateErrorPayload(errorId, traceId, spanId, eventName, args, errorMessage, stacktrace)
        local payload = {}
        payload["id"] = errorId or C4:UUID("RANDOM")  -- error's own entity id (referenced by events.errorId)
        -- In an event the error attributes to that event's
        -- (traceId, spanId). A standalone error (timer, manual capture)
        -- has no enclosing span: fresh root traceId, null spanId.
        payload["traceId"] = traceId or randomHex(16)
        payload["spanId"] = spanId
        payload["eventName"] = eventName
        payload["type"] = "lua:runtime_error"
        payload["value"] = errorText(errorMessage)
        payload["stacktrace"] = stacktrace or failedTrace()
        payload["args"] = args
        payload["driverVersion"] = self._driverVersion
        payload["createdAt"] = C4:GetTime()

        if traceId and self._eventLastLogs[traceId] then
            payload["lastLog"] = self._eventLastLogs[traceId]
        end

        return self:generatePayload("error", payload)
    end

    -- Manual error capture for non-instrumented contexts (timers, URL callbacks, etc.)
    -- errorMessage: string - the error message
    -- stacktrace: structured trace or nil - if nil, capture at call site
    -- context: table|nil - optional {eventName, args, traceId, spanId} for grouping
    function anvil:captureError(errorMessage, stacktrace, context)
        if self._instrumentationDisabled or (self._hasLateInited and not self:isAgentInstalled()) then return end
        local ctx = context or {}
        self:runSdkWork("captureError", function()
            local stack = stacktrace or Diagnostics.capture({ captureKind = "callsite", boundary = anvil.captureError })
            self:sendData(self:generateErrorPayload(
                nil, ctx.traceId, ctx.spanId, ctx.eventName or "ManualCapture",
                ctx.args or {}, errorMessage, stack
            ))
        end)
    end

    function anvil:forwardLog(logLevel, message, args, argsTruncated)
        if self._hasLateInited and not self:isAgentInstalled() then
            self:debug("Anvil agent not installed, not forwarding log message")
            return
        end
        self:sendData(self:generateLogMessagePayload(logLevel, message, args, argsTruncated))
    end

    -- Forward a log call's arguments, packed ({ n = count, ... }). Encoding
    -- is skipped entirely without an agent, and runs as SDK work, so nothing
    -- in it can reach the driver's logger.
    function anvil:forwardLogArgs(logLevel, packed)
        if self._hasLateInited and not self:isAgentInstalled() then return end
        self:runSdkWork("forwardLog", function()
            local message, args, truncated = LogArgs.encode(packed)
            if message ~= "" or args then
                self:forwardLog(logLevel, message, args, truncated)
            end
        end)
    end

    -- Lifecycle beacon: a small, identity-stamped signal about the driver
    -- process itself (not a C4 event/log/error). The agent uses the "ready"
    -- phase, fired once the driver has finished its late init, to confirm a
    -- freshly-deployed driver actually restarted and to read the running
    -- version. generatePayload stamps driver (filename), controller (MAC),
    -- apiKey and sdkVersion, so the beacon shares the same identity as every
    -- other envelope.
    function anvil:sendLifecycle(phase)
        local now = C4:GetTime()
        self:sendData(self:generatePayload("lifecycle", {
            phase = phase,                       -- e.g. "ready"
            driverVersion = self._driverVersion, -- the deployed driver's version
            createdAt = now,
        }))
        self:debug("Lifecycle beacon sent: ", tostring(phase))
    end

    -- Wrapper for C4:SetTimer that automatically captures errors in timer callbacks
    -- Use this instead of C4:SetTimer when you want automatic error reporting
    -- duration: number - timer duration in milliseconds
    -- callback: function - the callback function to execute
    -- ...: any additional arguments to pass to C4:SetTimer
    function anvil:setTimer(duration, callback, ...)
        -- With no agent the driver's own callback goes straight to C4:SetTimer:
        -- no wrapper, no caller lookup. A timer set now and an agent installed
        -- before it fires loses that one timer's error capture.
        if self._instrumentationDisabled or (self._hasLateInited and not self:isAgentInstalled()) then
            return C4:SetTimer(duration, callback, ...)
        end
        local extraArgs = pack(...)
        local timerName = "Timer"
        pcall(function()
            -- This closure and pcall add two frames above setTimer.
            local callerInfo = debug.getinfo(4, "Sl")
            if callerInfo then
                timerName = string.format("Timer@%s:%d", callerInfo.short_src, callerInfo.currentline)
            end
        end)

        local function timerCallback(timer, ...)
            if self._instrumentationDisabled or (self._hasLateInited and not self:isAgentInstalled()) then
                return callback(timer, ...)
            end
            local callbackArgs = pack(timer, ...)
            local caughtError, caughtStack, errorSaved, isReraise
            local function onError(e)
                if errorSaved then return end
                errorSaved = true
                caughtError = e
                isReraise = isSdkRethrow(onError)
                if not isReraise then
                    caughtStack = Diagnostics.capture({ captureKind = "exception", boundary = onError })
                end
            end
            local results = pack(xpcall(function()
                return callback(unpack(callbackArgs, 1, callbackArgs.n))
            end, onError))

            if not results[1] then
                if not isReraise then
                    self:runSdkWork("timer", function()
                        self:sendData(self:generateErrorPayload(
                            nil, nil, nil, timerName, {}, caughtError, caughtStack
                        ))
                    end)
                end
                rethrow(caughtError)
            end

            return unpack(results, 2, results.n)
        end
        Diagnostics.registerFunction(timerCallback, { functionName = "timerCallback", role = "sdk" })
        return C4:SetTimer(duration, timerCallback, unpack(extraArgs, 1, extraArgs.n))
    end

    function anvil:start()
        self._agentReady = true
        self:activateHandlers()
        self:processQueue()
    end

    -- Entry point after discovery finds an agent. With no attestation root
    -- embedded (AgentVerify.enabled() is false) verification is
    -- disabled and discovery is trusted as before. With a root embedded,
    -- the discovered device must prove it is the real agent before any
    -- telemetry flows: state goes pending (telemetry queues, bounded),
    -- then verified (queue drains) or failed (fail-closed, queue
    -- discarded). Fallback-to-trust on timeout would reinstate the
    -- impersonation hole as a downgrade attack, so a failure disables
    -- telemetry until a fresh discovery + a fresh, valid proof.
    --
    -- "Until a fresh discovery" used to mean "never", in the one case that
    -- happens most: a just-installed agent has not authenticated or registered
    -- yet, so it holds no attestation and cannot answer. The SDK challenges it
    -- the instant it is added — the single moment it is guaranteed to fail —
    -- and both recovery paths below exist because the SDK cannot tell that
    -- apart from impersonation: the agent announces when it becomes able to
    -- answer, and scheduleVerifyRetry re-asks on a bounded ladder if that
    -- announcement never lands. Neither weakens the decision; both only cause
    -- the SDK to demand a real proof again.
    function anvil:verifyAndStart()
        self:armProtocolHandlers()
        if not AgentVerify.enabled() then
            self:start()
            return
        end

        local challengerId
        pcall(function() challengerId = C4:GetDeviceID() end)
        if not challengerId or not AgentVerify.available() then
            -- A property of this runtime, not of the agent: no amount of
            -- re-asking will produce a device id or a way to hash.
            self:failVerification("verification prerequisites unavailable on this runtime",
                { retryable = false })
            return
        end

        self._verifyState = 'pending'
        self._verifyNonce = randomHex(16)
        self._verifyChallengerId = tostring(challengerId)

        C4:SendToDevice(self.AGENT_DEVICE_ID, AgentVerify.CHALLENGE_COMMAND, {
            nonce = self._verifyNonce,
            challengerDeviceId = self._verifyChallengerId,
        })

        -- No proof before the deadline reads as an impostor (or an agent
        -- too old to answer — the loud print says which upgrade fixes it).
        local timerOk = pcall(function()
            self._verifyTimer = C4:SetTimer(AgentVerify.TIMEOUT_MS, function()
                if self._verifyState == 'pending' then
                    self:failVerification("no proof received before the deadline"
                        .. " (an agent that predates verification cannot answer; update the agent)")
                end
            end)
        end)
        if not timerOk then
            -- No timers on this runtime means no retry ladder either, so this
            -- one really is terminal.
            self:failVerification("could not arm the verification deadline",
                { retryable = false })
        end
    end

    local function cancelVerifyTimer(self)
        if self._verifyTimer then
            pcall(function() self._verifyTimer:Cancel() end)
            self._verifyTimer = nil
        end
    end

    local function cancelRetryTimer(self)
        if self._verifyRetryTimer then
            pcall(function() self._verifyRetryTimer:Cancel() end)
            self._verifyRetryTimer = nil
        end
    end

    -- Make the disabled state legible. A driver latched off believes it is
    -- instrumented while sending into a void, and a lone print in the driver's
    -- own Lua output is not a surface anyone finds: the observed incident cost
    -- half a day precisely because nothing said so. The message is tagged so it
    -- is greppable, states the consequence rather than only the cause, and is
    -- mirrored to the controller error log — the one place an operator looks
    -- that is not this driver's log. Recorded on the instance too, so a driver
    -- can report its own status (Anvil:TelemetryStatus).
    function anvil:noteTelemetryDisabled(reason)
        -- Only the transition INTO the disabled state gets the full notice and
        -- the error-log entry. A failed retry is still a failure, but the
        -- driver was already dark: repeating the whole notice (and re-filling
        -- the controller error log) each rung would bury the one that mattered.
        local alreadyDisabled = self._telemetryDisabledReason ~= nil
        self._telemetryDisabledReason = tostring(reason)
        if alreadyDisabled then
            self:debug("Anvil: verification retry failed (", tostring(reason), ")")
            return
        end
        local message = "Anvil: TELEMETRY DISABLED for " .. tostring(self:driverFileName())
            .. " - the device claiming to be the " .. self:agentDisplayName()
            .. " failed identity verification ("
            .. tostring(reason) .. "). This driver's events, logs and errors are being"
            .. " discarded, not sent."
        print(message)
        pcall(function()
            if C4 and C4.ErrorLog then C4:ErrorLog(message) end
        end)
    end

    -- The matching transition. Without it the disabled notice above has no
    -- counterpart and a recovered driver looks identical to a latched one.
    function anvil:noteTelemetryRestored()
        if not self._telemetryDisabledReason then return end
        self._telemetryDisabledReason = nil
        print("Anvil: telemetry restored for " .. tostring(self:driverFileName())
            .. " - the " .. self:agentDisplayName() .. " verified successfully.")
    end

    function anvil:agentDisplayName()
        if self._agentKind == "driverforge" then return "Driverforge Agent" end
        return "Anvil agent"
    end

    -- What this driver can say about its own telemetry, for a driver that wants
    -- to surface the state itself (a property, its own log, a UI). Deliberately
    -- a plain snapshot: reading it must not trigger discovery or verification.
    function anvil:telemetryStatus()
        local state
        if self._unsupportedRuntime then
            -- Checked first: this one is decided at load, before late-init has
            -- an opinion, and it outranks every other state — nothing else can
            -- become true once the SDK has switched itself off.
            state = 'unsupported-runtime'
        elseif not self._hasLateInited then
            state = 'initialising'
        elseif self._agentReady then
            state = 'ready'
        elseif self._verifyState == 'pending' then
            state = 'verifying'
        elseif self._verifyState == 'failed' then
            state = 'disabled'
        else
            state = 'no-agent'
        end
        return {
            enabled = self._agentReady == true,
            state = state,
            -- "anvil" or "driverforge" once an agent is bound, else nil.
            agent = self._agentKind,
            reason = self._telemetryDisabledReason
                or (self._unsupportedRuntime
                    and ("requires Control4 OS " .. self.MINIMUM_OS .. " or newer"))
                or nil,
        }
    end

    function anvil:failVerification(reason, opts)
        self._verifyState = 'failed'
        self._verifyNonce = nil
        cancelVerifyTimer(self)
        self:noteTelemetryDisabled(reason)
        -- From here the existing agent-less machinery applies: no capture,
        -- no queuing, no retained memory. Clearing _agentReady matters when a
        -- previously-verified driver re-verifies against a replaced agent and
        -- fails: left set, sendData would keep dispatching to the device id
        -- being cleared on the next line.
        self._agentReady = false
        self.AGENT_DEVICE_ID = nil
        self:discardQueue()
        if not (opts and opts.retryable == false) then
            -- Still listening: the re-challenge's proof and the agent's
            -- readiness announcement arrive through ExecuteCommand.
            self:goDark({ ExecuteCommand = true })
            self:scheduleVerifyRetry()
        else
            self:goDark()
        end
    end

    -- Arm the next rung of the backstop ladder. Each rung re-runs discovery and
    -- challenges again; a rung that fails schedules the next through
    -- failVerification, so the ladder walks itself. Once exhausted the driver
    -- stays disabled — that is the terminal outcome an impostor must get.
    function anvil:scheduleVerifyRetry()
        local attempt = (self._verifyRetryAttempt or 0) + 1
        local delay = AgentVerify.RETRY_DELAYS_MS[attempt]
        if not delay then
            -- Said once. Past this point every further failure is another
            -- rejected challenge, which is the ladder working as intended, not
            -- news worth reprinting.
            if not self._verifyRetryExhausted then
                self._verifyRetryExhausted = true
                print("Anvil: agent verification has failed " .. tostring(attempt - 1)
                    .. " times; giving up on automatic recovery. Telemetry stays disabled for "
                    .. tostring(self:driverFileName())
                    .. " until the driver restarts (or the agent announces it is ready).")
            end
            return
        end
        self._verifyRetryAttempt = attempt
        cancelRetryTimer(self)
        pcall(function()
            self._verifyRetryTimer = C4:SetTimer(delay, function()
                self._verifyRetryTimer = nil
                self:retryVerification("scheduled retry " .. tostring(attempt))
            end)
        end)
    end

    -- Re-run discovery and re-challenge. Guarded on the latched state: a
    -- verified or in-flight driver has nothing to recover, so a stray trigger
    -- (including a spoofed readiness announcement) is a no-op rather than a way
    -- to knock a working driver back into the handshake.
    function anvil:retryVerification(trigger)
        if self._verifyState ~= 'failed' then return end

        self:debug("Retrying agent verification (", tostring(trigger), ")")
        -- Full discovery, so a Driverforge Agent that replaced the one that
        -- failed is found. Never a fallback: while the failing agent is still
        -- installed it is the one discovered, and challenged again.
        local deviceId, kind = self:discoverAgent()
        if deviceId and self:telemetryAccepts(kind) then
            self.AGENT_DEVICE_ID = deviceId
            self._agentKind = kind
            self:verifyAndStart()
        else
            -- Nothing under the agent's filename right now. verifyAndStart is
            -- what normally walks the ladder on, so keep it moving from here.
            self:scheduleVerifyRetry()
        end
    end

    -- The agent telling a challenger it could not satisfy that it can answer
    -- now. This grants nothing: it only makes the SDK ask again, and the answer
    -- still has to be a valid attestation from whatever responds.
    function anvil:handleAgentReady()
        if self._verifyState ~= 'failed' then return end

        local used = (self._verifyAnnounceRetries or 0) + 1
        if used > AgentVerify.MAX_ANNOUNCE_RETRIES then
            self:debug("Ignoring agent-ready announcement: retry budget exhausted")
            return
        end
        self._verifyAnnounceRetries = used

        -- The announcement supersedes any pending rung: re-challenging now is
        -- strictly better than waiting out a timer, and leaving the old rung
        -- armed would fire a redundant second challenge mid-handshake.
        cancelRetryTimer(self)
        self:retryVerification("agent readiness announcement")
    end

    function anvil:sendDriverState(deviceId, nonce)
        -- The Properties table belongs to this driver. DriverWorks supplies
        -- the variables for the matching device ID through GetDeviceVariables.
        local variables = C4:GetDeviceVariables(deviceId)
        if type(variables) ~= "table" then variables = {} end
        local safeVariables = Redact.value(variables)
        for id, variable in pairs(variables) do
            if type(variable) == "table" and Redact.isSecretName(variable.name or variable.NAME) then
                safeVariables[id] = Redact.REDACTED
            end
        end
        local body = C4:JsonEncode({
            properties = Redact.value(type(Properties) == "table" and Properties or {}),
            variables = safeVariables,
        })
        C4:SendToDevice(self.AGENT_DEVICE_ID, "ANVIL_DRIVER_STATE", {
            nonce = nonce, body = body,
        }, false, false)
    end

    function anvil:handleInvocation(params)
        if self._verifyState ~= "verified" or self._agentKind ~= "anvil"
            or not AgentVerify.enabled() then return end
        local now = os.time()
        local seen = self._invocationNonces or {}
        self._invocationNonces = seen
        local active = 0
        for nonce, expires in pairs(seen) do
            if expires < now then seen[nonce] = nil
            else active = active + 1 end
        end
        if type(params) ~= "table" or seen[params.nonce] or active >= 256 then return end
        local mac, deviceId = C4:GetUniqueMAC(), C4:GetDeviceID()
        if not mac or not deviceId or not AgentVerify.verifyInvocation(params, mac,
            self.AGENT_DEVICE_ID, deviceId, now) then return end

        local ok, call = pcall(function() return C4:JsonDecode(params.body) end)
        if not ok or type(call) ~= "table" then return end
        if call.replayOf ~= nil and not AgentVerify.matchesProject(self._token, call.projectFingerprint) then
            return
        end
        seen[params.nonce] = tonumber(params.timestamp) + 15
        local invocation = { traceId = params.nonce, replayOf = call.replayOf }
        local handlers = self.EventHandlers
        if call.kind == "state" then
            self:runSdkWork("driver-state", function() self:sendDriverState(deviceId, params.nonce) end)
        elseif call.kind == "call" then
            local func, callable = self:driverFunction(call.name)
            if callable then
                local args = type(call.args) == "table" and Binary.decode(call.args) or {}
                if self._forwardInvocation then
                    self:forwardInvocation(invocation, call.name, pack(unpack(args, 1, #args)))
                else
                    self:instrumentWithTrace(invocation, call.name, func, unpack(args, 1, #args))
                end
            end
        elseif call.kind == "property" and Properties and Properties[call.name] ~= nil then
            local from = Properties[call.name]
            self:runSdkWork("property-change", function()
                invocation.context = self:propertyChangeContext(call.name, tostring(call.value), from)
            end)
            C4:UpdateProperty(call.name, call.value)
            self:refreshDebugCache(call.name)
            if self._forwardInvocation then
                self:forwardInvocation(invocation, "OnPropertyChanged", pack(call.name))
            else
                self:instrumentWithTrace(invocation, "OnPropertyChanged", handlers.OnPropertyChanged, call.name)
            end
        elseif call.kind == "connection" then
            local binding, ports = tonumber(call.binding), call.ports
            if binding and binding >= 1 and binding % 1 == 0 and type(call.address) == "string"
                and call.address:find("%S") and (ports == nil or type(ports) == "table") then
                self:instrumentWithTrace(invocation, "SetBindingAddress", function(id, address)
                    local previous = self:bindingAddress(id)
                    self:repointConnection(id, address, ports or {})
                    self:runSdkWork("connection-keep", function()
                        self:keepConnection(id, address, ports or {}, previous)
                    end)
                end, binding, call.address)
            end
        end
    end

    -- Hands a verified invocation to the driver running elsewhere: under
    -- `driverforge run` the function lives on the developer's machine, so its
    -- event can only be recorded once that machine answers. The forwarder
    -- (opts.forwardInvocation, set by run's stand-in driver) gets the call as
    -- { traceId, name, args (packed), log, complete }:
    --   log(level, ...)    a log line from the call, kept under its trace
    --   complete(outcome)  records the event, once. outcome is
    --                      { implemented = false } for a function the driver
    --                      doesn't define, { ok = true, results = packed },
    --                      or { ok = false, error = message, stacktrace = trace },
    --                      with paramNames, the function's parameters, when
    --                      they could be read
    function anvil:forwardInvocation(invocation, name, args)
        local traceId, spanId = invocation.traceId, randomHex(8)
        local startTime, done = C4:GetTime(), false
        local call = { traceId = traceId, name = name, args = args }

        function call.log(level, ...)
            local packed = pack(...)
            local parentTraceId, parentSpanId, parentEventName =
                self._currentTraceId, self._currentSpanId, self._currentEventName
            self._currentTraceId, self._currentSpanId, self._currentEventName = traceId, spanId, name
            self:runSdkWork("forwarded-log", function() self:forwardLogArgs(level, packed) end)
            self._currentTraceId, self._currentSpanId, self._currentEventName =
                parentTraceId, parentSpanId, parentEventName
        end

        function call.complete(outcome)
            if done then return end
            done = true
            self:runSdkWork("forwarded:" .. name, function()
                outcome = type(outcome) == "table" and outcome or {}
                local event = {
                    traceId = traceId, spanId = spanId, name = name, args = args,
                    startTime = startTime, endTime = C4:GetTime(),
                    context = invocation.context, replayOf = invocation.replayOf,
                }
                if outcome.implemented == false then
                    local payloadArgs = { unpack(args, 1, args.n) }
                    if SensitiveHandlers[name] then payloadArgs = "[REDACTED]" end
                    local envelope = self:generateEventPayload(traceId, spanId, name, payloadArgs,
                        startTime, startTime, 0, true, nil, nil, nil, nil, false, invocation.replayOf)
                    envelope.payload.context = invocation.context
                    self:sendData(envelope)
                    return
                end
                if type(outcome.paramNames) == "table" then
                    local names = {}
                    for i, n in ipairs(outcome.paramNames) do
                        if type(n) ~= "string" then break end
                        names[i] = n
                    end
                    event.paramNames = names
                end
                if outcome.ok then
                    local results = type(outcome.results) == "table" and outcome.results or {}
                    event.results = pack(true, unpack(results, 1, results.n or #results))
                else
                    event.results = pack(false, outcome.error)
                    event.caughtError = outcome.error
                    event.caughtStack = type(outcome.stacktrace) == "table" and outcome.stacktrace or nil
                end
                self:recordEvent(event)
            end)
            self._eventLastLogs[traceId] = nil
            self._eventStacktraces[traceId] = nil
            self._errorMessages[traceId] = nil
        end

        self:runSdkWork("forward:" .. name, function() self._forwardInvocation(call) end)
    end

    -- A connection address Driverforge set, kept so a controller restart
    -- doesn't quietly undo it. Director holds an address SetBindingAddress
    -- sets until the controller restarts, then brings back the one saved in
    -- the project. Each entry, keyed by binding id, is { address, saved,
    -- ports }: saved is the project's address from before Driverforge first
    -- changed the connection, so a change made in Composer since is noticed.
    local CONNECTIONS_KEY = "driverforge.connections"

    -- A binding's current address, "" when it has none, or nil when it
    -- can't be read.
    function anvil:bindingAddress(binding)
        local ok, address = pcall(C4.GetBindingAddress, C4, binding)
        if not ok then return nil end
        return address == nil and "" or tostring(address)
    end

    function anvil:keptConnections()
        local ok, kept = pcall(C4.PersistGetValue, C4, CONNECTIONS_KEY)
        return ok and type(kept) == "table" and kept or {}
    end

    -- Records an address set through the agent. Setting a connection back
    -- to the project's own address forgets it.
    function anvil:keepConnection(binding, address, ports, previous)
        local kept, key = self:keptConnections(), tostring(binding)
        local saved = type(kept[key]) == "table" and kept[key].saved or previous
        if saved == nil then return end
        if address == saved then
            kept[key] = nil
        else
            kept[key] = { address = address, saved = saved, ports = ports }
        end
        C4:PersistSetValue(CONNECTIONS_KEY, kept)
    end

    -- After a restart, points each kept connection back at the address set
    -- through the agent, recorded as a SetBindingAddress event marked
    -- restored. Only with an Anvil Agent on the controller: with no agent, or
    -- a production one, nothing is read or changed. A connection whose
    -- project address changed since (in Composer) keeps that address, and
    -- the kept one is forgotten.
    function anvil:restoreConnections(agentKind)
        if agentKind ~= "anvil" then return end
        local kept, forgot = self:keptConnections(), false
        for key, entry in pairs(kept) do
            local binding = tonumber(key)
            local current = binding and self:bindingAddress(binding)
            if not binding or type(entry) ~= "table" or type(entry.address) ~= "string"
                or (current ~= nil and current ~= entry.saved and current ~= entry.address) then
                kept[key], forgot = nil, true
            elseif current ~= nil and current ~= entry.address then
                local invocation = { context = {
                    connection = { from = current, to = entry.address, restored = true },
                } }
                self:instrumentWithTrace(invocation, "SetBindingAddress", function(id, address)
                    self:repointConnection(id, address, type(entry.ports) == "table" and entry.ports or {})
                end, binding, entry.address)
            end
        end
        if forgot then C4:PersistSetValue(CONNECTIONS_KEY, kept) end
    end

    -- NetConnect's IP types. Another class, such as SSL, connects with the
    -- options its connection XML declares.
    local NET_CONNECT_TYPES = { TCP = "TCP", UDP = "UDP", MULTICAST = "MULTICAST" }

    -- Points a network connection at a new address, as the Connections tab
    -- does: every port disconnects from the old address, and those Director
    -- opens by itself reconnect to the new one. The driver reopens the rest
    -- as it normally would. A controller older than OS 2.8.0 has no
    -- SetBindingAddress, so the call raises and is recorded as an error.
    function anvil:repointConnection(binding, address, ports)
        C4:SetBindingAddress(binding, address)
        for _, port in ipairs(ports) do
            local number = type(port) == "table" and tonumber(port.number)
            if number then
                C4:NetDisconnect(binding, number)
                if port.connect == true then
                    local ipType = NET_CONNECT_TYPES[port.type]
                    if ipType then C4:NetConnect(binding, number, ipType)
                    else C4:NetConnect(binding, number) end
                end
            end
        end
    end

    -- The function a call names: the driver's own handler for a Control4
    -- callback (never the SDK's wrapper, so OnDriverLateInit reruns only the
    -- driver's late init), otherwise a global function the driver defines.
    -- callable is false for a name that isn't an identifier or is one of
    -- Lua's own functions. A callable name with no function is recorded as
    -- not implemented, so the caller sees why nothing ran.
    function anvil:driverFunction(name)
        if type(name) ~= "string" or not name:match("^[%a_][%w_]*$") or LUA_BUILTINS[name] then
            return nil, false
        end
        if HANDLER_NAME_SET[name] then return self.EventHandlers[name], true end
        local func = rawget(_G, name)
        if type(func) == "function" then return func, true end
        return nil, true
    end

    -- SDK-protocol traffic arriving via the harness's ExecuteCommand
    -- global. Returns true when the command was addressed to the SDK and
    -- must not reach the driver's own handler.
    function anvil:handleProtocolCommand(command, params)
        if command == "ANVIL_DRIVER_INVOKE" then
            self:handleInvocation(params)
            return true
        end
        if command == AgentVerify.PROOF_COMMAND then
            self:handleVerifyProof(params or {})
            return true
        end
        if command == AgentVerify.READY_COMMAND then
            self:handleAgentReady()
            return true
        end
        local handler = Surfaces.commandHandler(self._surfaces, command)
        if handler then
            self:runSdkWork("surface:" .. tostring(command), function() handler(params or {}) end)
            return true
        end
        return false
    end

    function anvil:handleVerifyProof(proof)
        if self._verifyState ~= 'pending' then return end
        -- A stale or foreign proof is ignored, not failed: the deadline
        -- still guards the pending state.
        if proof.nonce ~= self._verifyNonce then return end

        local mac
        pcall(function() mac = C4:GetUniqueMAC() end)

        local verified, reason = AgentVerify.verifyProof(proof, {
            nonce = self._verifyNonce,
            mac = mac,
            agentDeviceId = tostring(self.AGENT_DEVICE_ID),
            challengerDeviceId = self._verifyChallengerId,
            kind = self._agentKind or "anvil",
            now = os.time(),
        })
        if not verified then
            self:failVerification(reason or "invalid proof")
            return
        end

        self._verifyState = 'verified'
        self._verifyNonce = nil
        cancelVerifyTimer(self)
        -- Both budgets reset on success, so a later agent replacement gets a
        -- full ladder rather than inheriting an exhausted one.
        cancelRetryTimer(self)
        self._verifyRetryAttempt = 0
        self._verifyAnnounceRetries = 0
        self._verifyRetryExhausted = false
        self:debug("Anvil agent identity verified")
        self:noteTelemetryRestored()
        self:start()
    end

    -- Free the pre-late-init buffer on a controller with no agent: the
    -- queue exists to bridge the gap until the agent is discovered, and
    -- once discovery has come up empty nothing will ever drain it.
    function anvil:discardQueue()
        self._eventQueue = Queue.new()
        self._droppedQueuedEvents = 0
        self:discardWindows()
    end

    function anvil:queueItem(data)
        self:debug("Queuing item for later processing")
        -- Drop-oldest keeps the newest telemetry: when the agent finally
        -- appears, the tail of what happened is worth more than the head.
        while Queue.length(self._eventQueue) >= self.MAX_QUEUED_EVENTS do
            Queue.pop(self._eventQueue)
            self._droppedQueuedEvents = (self._droppedQueuedEvents or 0) + 1
        end
        Queue.push(self._eventQueue, data)
    end

    function anvil:processQueue()
        self:debug("Processing queue")
        if self._droppedQueuedEvents and self._droppedQueuedEvents > 0 then
            print("Anvil: dropped " .. self._droppedQueuedEvents
                .. " oldest queued envelope(s) while waiting for the agent (cap "
                .. self.MAX_QUEUED_EVENTS .. ")")
            self._droppedQueuedEvents = 0
        end
        for i = 1, Queue.length(self._eventQueue) do
            local event = Queue.pop(self._eventQueue)
            self:sendData(event)
        end
    end

    function anvil:isAgentReady()
        return self._agentReady
    end

    function anvil:sendData(data)
        if not data then
            return
        end

        -- Switched off (runtime floor or failed self-test): nothing is ever
        -- sent, so nothing may be queued either.
        if self._instrumentationDisabled then
            return
        end

        -- Deliberately do NOT forward `_clientOptions` to the agent: the
        -- agent ignores client-supplied configuration. `_clientOptions`
        -- stays in-process for SDK-internal use of `logger`/`logMap` only.

        if not self:isAgentReady() then
            -- Once late-init has determined no agent is installed, drop
            -- instead of queue: nothing will ever drain the queue, and the
            -- production contract is zero steady-state footprint (the same
            -- build ships everywhere; agent absence is the gate). An agent
            -- installed later (driver-added rediscovery) gets future
            -- events, not backfill.
            if self._hasLateInited and not self:isAgentInstalled() then
                return
            end
            self:queueItem(data)
            return
        end

        data = self:shapeForAgent(data)
        if not data then return end

        self:debug("Sending data to the agent")

        -- Encoded first and on its own: a payload that cannot be encoded is
        -- this envelope's problem, and must not read as the agent going away.
        local encodedOk, encoded = pcall(function() return C4:JsonEncode(self:encodeBinary(data)) end)
        if not encodedOk then
            print("Anvil: could not encode an envelope: " .. tostring(encoded))
            return
        end

        local function dispatch()
            C4:SendToDevice(self.AGENT_DEVICE_ID, self.SEND_DATA_COMMAND, { payload = encoded }, false, false)
        end

        -- Optional debug delay: a Composer property, so its value is a STRING.
        -- Only honour it when it coerces to a positive number — passing a
        -- non-number (empty/garbage) to C4:SetTimer raises "Invalid argument
        -- value". Coerce + guard so a bad value just sends immediately.
        local delay = tonumber(Properties["Anvil Debug Delay"])

        -- Belt-and-braces: never let a send failure propagate out of sendData.
        -- It runs inside processQueue → start → the harness OnDriverLateInit,
        -- all OUTSIDE instrument's xpcall, so a raise here would abort late-init
        -- (and the ready beacon) and — being in the send path itself — never
        -- reach Anvil. Degrade to a local print instead.
        local ok, err = pcall(function()
            if delay and delay > 0 then
                C4:SetTimer(delay, function()
                    local sok, serr = pcall(dispatch)
                    if not sok then print("Anvil: Error sending delayed data: " .. tostring(serr)) end
                end)
            else
                dispatch()
            end
        end)
        if not ok then
            print("Anvil: Error sending data to agent: " .. tostring(err))
            -- The agent may have been removed. Rebind to whatever is there now.
            self:agentLost()
        end

        self:debug("Sent to agent")
    end

    function anvil:isAgentInstalled()
        if not self._hasLateInited then
            error("isAgentInstalled can not be called before OnDriverLateInit")
        end

        if self.AGENT_DEVICE_ID then
            return true
        end

        return false
    end

    -- The first device installed under `filename`, or nil. Guarded: a lookup
    -- that throws is the same as finding nothing.
    function anvil:lookupAgentDevice(filename)
        local ok, devices = pcall(function() return C4:GetDevicesByC4iName(filename) end)
        if not ok or type(devices) ~= "table" then return nil end
        local found
        for deviceId in pairs(devices) do found = deviceId end
        return found
    end

    -- Find an agent. The Driverforge Agent wins: when it is installed the
    -- Anvil Agent is never looked up, so a controller in production cannot
    -- have development telemetry collected alongside it. Returns the device
    -- id and the agent's kind ("driverforge" or "anvil"), or nil.
    function anvil:discoverAgent()
        if not self._hasLateInited then
            error("discoverAgent can not be called before OnDriverLateInit")
        end

        -- Below every surface's floor, stay out of the runtime entirely: no
        -- discovery, so no agent, so late-init takes the same path it takes on
        -- an agent-less controller — the buffer is discarded and nothing is
        -- retained.
        if not Surfaces.anySupported(self._surfaces) then return nil end

        local name = self._driverforgeAgentDriverName or self.DRIVERFORGE_AGENT_DRIVER_FILENAME
        self:debug("Looking for the Driverforge Agent using filename ", name)
        local deviceId = self:lookupAgentDevice(name)
        if deviceId then return deviceId, "driverforge" end

        name = self._agentDriverName or self.AGENT_DRIVER_FILENAME
        self:debug("Looking for the Anvil Agent using filename ", name)
        deviceId = self:lookupAgentDevice(name)
        if deviceId then return deviceId, "anvil" end

        return nil
    end

    -- Discover, then offer the agent to every surface that can use it.
    -- Returns the device id and kind found, or nil.
    function anvil:connectAgent()
        local deviceId, kind = self:discoverAgent()
        if deviceId then
            Surfaces.bind(self._surfaces, deviceId, kind)
            self:debug(kind, " agent identified, device id: ", deviceId)
            -- A bound surface that hears from the agent needs ExecuteCommand
            -- even when telemetry is off or below its floor.
            if Surfaces.needsCommands(self._surfaces) then
                self:installGlobal("ExecuteCommand")
            end
        end
        return deviceId, kind
    end

    -- Telemetry bound to an agent after load: by the discovery loop, or after
    -- the agent was replaced. The same handshake late-init runs, later.
    function anvil:activateTelemetry()
        if not self:isAgentInstalled() then return end
        if self:runBoundarySelfTest() then
            self:verifyAndStart()
            self:sendLifecycle("ready")
        end
    end

    -- The telemetry surface: the SDK's own capture, built in. It always works
    -- with the Anvil Agent, and with the Driverforge Agent only when the
    -- driver opted into Fleet. A driver latched off by a failed verification
    -- counts as bound: the verification retry ladder owns its recovery, and a
    -- failed production identity must never become a reason to go looking for
    -- a development agent instead.
    function anvil:telemetryAccepts(kind)
        if kind == "anvil" then return true end
        return kind == "driverforge" and self._fleet ~= nil
    end

    -- Give the agent back: telemetry stops, every global returns to the
    -- driver, and nothing captured for the old agent is kept.
    function anvil:releaseAgent()
        cancelVerifyTimer(self)
        cancelRetryTimer(self)
        self._agentReady = false
        self.AGENT_DEVICE_ID = nil
        self._agentKind = nil
        self._verifyState = nil
        self._verifyNonce = nil
        self:discardQueue()
        self:discardWindows()
        self:goDark()
    end

    -- === The discovery loop ===
    --
    -- A driver that opted into a surface needing an agent keeps looking while
    -- none is bound, on the schedule in surfaces.lua. A driver that opted into
    -- nothing never starts it: it discovers once at load and otherwise keeps
    -- zero footprint.

    local function cancelDiscoveryTimer(self)
        if self._discoveryTimer then
            pcall(function() self._discoveryTimer:Cancel() end)
            self._discoveryTimer = nil
        end
    end

    local function jitterSeed()
        local ok, id = pcall(function() return C4:GetDeviceID() end)
        if ok then return id end
        return nil
    end

    function anvil:scheduleDiscovery()
        cancelDiscoveryTimer(self)
        self._discoveryStep = (self._discoveryStep or 0) + 1
        local delay = Surfaces.delayFor(self._discoveryStep)
        delay = delay + Surfaces.jitter(delay, jitterSeed())
        pcall(function()
            self._discoveryTimer = C4:SetTimer(delay, function()
                self._discoveryTimer = nil
                self:discoveryTick()
            end)
        end)
    end

    function anvil:startDiscoveryLoop()
        if self._discoveryTimer then return end
        if not Surfaces.needsAgent(self._surfaces) then return end
        self:noteAgentMissing()
        self:scheduleDiscovery()
    end

    function anvil:discoveryTick()
        if not Surfaces.needsAgent(self._surfaces) then
            self._discoveryStep = 0
            return
        end
        local hadTelemetry = self:isAgentInstalled()
        self:connectAgent()
        if not hadTelemetry and self:isAgentInstalled() then
            self:activateTelemetry()
        end
        if Surfaces.needsAgent(self._surfaces) then
            self:scheduleDiscovery()
        else
            self._discoveryStep = 0
            self._agentMissingNoted = false
        end
    end

    -- Start the schedule again from its first, shortest wait: something the
    -- driver did (an explicit check) says an agent is wanted now.
    function anvil:wakeDiscovery()
        if not self._hasLateInited then return end
        cancelDiscoveryTimer(self)
        self._discoveryStep = 0
        self:startDiscoveryLoop()
    end

    -- A send to the agent failed, which is how the SDK learns it went away.
    -- Every surface gives it up and the full discovery runs again at once:
    -- the Driverforge Agent first, then the Anvil Agent. No hook, so no global
    -- changes. A send that failed because the agent is being updated just
    -- finds the same agent again and re-verifies it.
    function anvil:agentLost()
        if self._handlingAgentLoss or not self._hasLateInited then return end
        self._handlingAgentLoss = true
        pcall(function()
            Surfaces.unbind(self._surfaces)
            self:connectAgent()
            self:activateTelemetry()
            self:startDiscoveryLoop()
        end)
        self._handlingAgentLoss = false
    end

    -- Said once per absence, because a driver that asked for an agent and is
    -- quietly waiting for one looks exactly like a broken driver.
    function anvil:noteAgentMissing()
        if self._agentMissingNoted then return end
        self._agentMissingNoted = true
        print("Driverforge Agent not found. Install it from driverforge.com/agent."
            .. " This driver will detect it automatically.")
    end

    -- === Fleet ===
    --
    -- What a driver sends to the Driverforge Agent is production telemetry
    -- from someone's home, so it is shaped at the one point every envelope
    -- passes on its way out (dispatch, which the init-window backlog also
    -- goes through): no per-callback events, logs only from the configured
    -- level up, and arguments and properties redacted by name.

    local LOG_LEVEL_RANK = { trace = 1, debug = 2, info = 3, warn = 4, warning = 4, error = 5, fatal = 6 }
    anvil.LOG_LEVEL_RANK = LOG_LEVEL_RANK
    anvil.DEFAULT_FLEET_LOG_LEVEL = "warn"
    -- How long metric and timing samples are folded together before the
    -- summaries go to the agent. The agent batches further before publishing.
    anvil.WINDOW_MS = 60000

    -- Normalise Driverforge:Init's `fleet` block. nil when the driver did not
    -- opt in.
    function anvil:configureFleet(opts)
        if type(opts) ~= "table" then
            self._fleet = nil
            return
        end
        local level = type(opts.logLevel) == "string" and opts.logLevel:lower() or nil
        if not LOG_LEVEL_RANK[level] then level = self.DEFAULT_FLEET_LOG_LEVEL end
        self._fleet = {
            logLevel = level,
            minRank = LOG_LEVEL_RANK[level],
            redact = Redact.extraNames(opts.redact),
        }
    end

    local function logRank(level)
        return LOG_LEVEL_RANK[tostring(level or ""):lower()] or LOG_LEVEL_RANK.info
    end

    -- Make an envelope safe for JSON (see binary_strings.lua). The handler's own values
    -- keep their exact bytes; messages and the like have to stay strings. Fleet
    -- gets text throughout, because its ingestion scans values for secrets and
    -- would not see one spelled in hex.
    local EXACT_FIELDS = { args = true, result = true, results = true }

    function anvil:encodeBinary(envelope)
        local payload = envelope.payload
        if type(payload) ~= "table" then return envelope end
        for field, value in next, payload do
            local exact = EXACT_FIELDS[field] and self._agentKind ~= "driverforge"
            payload[field] = exact and Binary.encode(value) or Binary.escape(value)
        end
        return envelope
    end

    -- The envelope as it should reach the bound agent, or nil to drop it.
    function anvil:shapeForAgent(envelope)
        local eventType = envelope.eventType
        if self._agentKind ~= "driverforge" then
            -- Health summaries are a Fleet signal; the Anvil Agent already has
            -- every call as an event.
            if eventType == "handler_timing" then return nil end
            return envelope
        end

        local fleet = self._fleet
        if not fleet then return nil end
        local payload = envelope.payload or {}
        if eventType == "event" then
            return nil
        elseif eventType == "log" then
            if logRank(payload.level) < fleet.minRank then return nil end
            if payload.args ~= nil then payload.args = Redact.value(payload.args, fleet.redact) end
            if type(payload.message) == "string" then
                payload.message = Redact.value(payload.message)
            end
        elseif eventType == "error" then
            if payload.args ~= nil then payload.args = Redact.value(payload.args, fleet.redact) end
            if type(payload.value) == "string" then payload.value = Redact.value(payload.value) end
            if payload.lastLog ~= nil then payload.lastLog = Redact.value(payload.lastLog) end
        elseif eventType == "track" then
            if payload.properties ~= nil then
                payload.properties = Redact.value(payload.properties, fleet.redact)
            end
        end
        return envelope
    end

    -- Whether metric, timing and track samples are worth recording now:
    -- before late-init (the agent is not known yet) or with an agent bound.
    function anvil:samplingActive()
        if self._instrumentationDisabled then return false end
        if self._hasLateInited and not self:isAgentInstalled() then return false end
        return true
    end

    local function cancelWindowTimer(self)
        if self._windowTimer then
            pcall(function() self._windowTimer:Cancel() end)
            self._windowTimer = nil
        end
    end

    -- Armed by the first sample into an empty window, so a driver recording
    -- nothing holds no timer.
    function anvil:armWindow()
        if self._windowTimer then return end
        pcall(function()
            self._windowTimer = C4:SetTimer(self.WINDOW_MS, function()
                self._windowTimer = nil
                self:runSdkWork("flushWindows", function() self:flushWindows() end)
            end)
        end)
    end

    function anvil:discardWindows()
        cancelWindowTimer(self)
        self._metrics = nil
        self._timing = nil
    end

    function anvil:flushWindows()
        local metrics, timing = self._metrics, self._timing
        self._metrics, self._timing = nil, nil
        local now = C4:GetTime()
        if metrics and not Aggregate.isEmpty(metrics) then
            self:sendData(self:generatePayload("metric_summary", {
                windowMs = self.WINDOW_MS,
                bucketBounds = Aggregate.BUCKETS,
                metrics = Aggregate.summaries(metrics),
                droppedSeries = metrics.dropped > 0 and metrics.dropped or nil,
                createdAt = now,
            }))
        end
        if timing and not Aggregate.isTimingEmpty(timing) then
            self:sendData(self:generatePayload("handler_timing", {
                windowMs = self.WINDOW_MS,
                bucketBounds = Aggregate.BUCKETS,
                handlers = Aggregate.timingSummaries(timing),
                createdAt = now,
            }))
        end
    end

    function anvil:recordHandlerTiming(name, durationMs, failed)
        if not self:samplingActive() then return end
        self._timing = self._timing or Aggregate.newTiming()
        Aggregate.recordTiming(self._timing, name, durationMs, failed)
        self:armWindow()
    end

    -- Anvil.metrics.*: fold one value into the current window.
    function anvil:recordMetric(kind, name, value, breakdown)
        if not self:samplingActive() then return end
        self:runSdkWork("metric", function()
            self._metrics = self._metrics or Aggregate.new()
            if Aggregate.record(self._metrics, kind, name, value, breakdown) then
                self:armWindow()
            end
        end)
    end

    -- Anvil:Track: one business event. Sent as it happens, attributed to the
    -- callback in flight when there is one.
    function anvil:track(name, properties)
        if not self:samplingActive() then return end
        if type(name) ~= "string" or name == "" then return end
        self:runSdkWork("track", function()
            local props = nil
            -- A copy, so the driver changing its table later cannot change
            -- what was tracked. Fleet redacts it on the way out.
            if type(properties) == "table" then props = Redact.copy(properties) end
            self:sendData(self:generatePayload("track", {
                name = name:sub(1, Aggregate.MAX_NAME),
                properties = props,
                traceId = self._currentTraceId or randomHex(16),
                spanId = self._currentSpanId,
                eventName = self._currentSpanId and self._currentEventName or nil,
                createdAt = C4:GetTime(),
            }))
        end)
    end

    anvil._surfaces = Surfaces.new()
    Surfaces.register(anvil._surfaces, {
        name = "telemetry",
        supported = function() return not anvil._instrumentationDisabled end,
        optedIn = function() return anvil._fleet ~= nil end,
        accepts = function(kind) return anvil:telemetryAccepts(kind) end,
        isBound = function()
            return anvil.AGENT_DEVICE_ID ~= nil or anvil._verifyState == "failed"
        end,
        onBind = function(deviceId, kind)
            anvil.AGENT_DEVICE_ID = deviceId
            anvil._agentKind = kind
        end,
        onUnbind = function() anvil:releaseAgent() end,
    })

    -- The floor check, run once as the module loads. On a runtime that has
    -- everything this is a handful of field reads and nothing changes; on one
    -- that doesn't, the SDK switches itself off here — before Init, before any
    -- handler wrapper can fire, and before a single event is captured.
    --
    -- It reuses the same short-circuit a failed boundary self-test uses:
    -- instrument() forwards the driver's own function raw and emits nothing, so
    -- the driver behaves exactly as it would with no SDK vendored at all.
    local missing = missingC4Capabilities()
    if #missing > 0 then
        anvil._unsupportedRuntime = table.concat(missing, ", ")
        anvil._instrumentationDisabled = true

        -- Said once, plainly, because the alternative is a developer staring at
        -- an empty dashboard with nothing to explain it. Not an error: an
        -- unsupported controller is a supported outcome, and the driver itself
        -- is unaffected.
        --
        -- Names the version and nothing else. Which C4 API is absent is our
        -- implementation detail, and a driver author can act on a version
        -- number but not on a capability name. The missing set stays in
        -- _unsupportedRuntime for our own debugging.
        print("Anvil: this controller is running Control4 OS older than "
            .. anvil.MINIMUM_OS .. " - the SDK has disabled itself and the"
            .. " driver will run uninstrumented.")
    end

    -- The harness's late-init pcall also rethrows after its lifecycle beacon.
    -- Use the same boundary so an enclosing collector recognises that rethrow.
    anvil.rethrow = rethrow

    -- Identify SDK frames by function identity, including helpers that can
    -- appear beneath a driver callback. Never infer ownership from filenames.
    for name, fn in pairs(anvil) do
        if type(fn) == "function" then
            -- Both entry points share the same diagnostic boundary.
            local frameName = name == "instrumentWithTrace" and "instrument" or name
            Diagnostics.registerFunction(fn, { functionName = frameName, role = "sdk" })
        end
    end
    return anvil
end)()

return _M
