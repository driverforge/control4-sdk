local control4 = require 'spec.support.control4'
-- Agent precedence, opt-in surfaces, the discovery loop and Fleet shaping.
describe('agent precedence and surfaces', function()
    local AgentVerify = require 'agent_verify'

    local function clearModules()
        local loaded = package.loaded.client
        if type(loaded) == 'table' and loaded.HandlerNames then
            for _, name in ipairs(loaded.HandlerNames) do _G[name] = nil end
        end
        for _, m in ipairs({ 'client', 'harness', 'version', 'surfaces' }) do
            package.loaded[m] = nil
        end
        _G.Anvil, _G.Driverforge = nil, nil
    end

    -- A controller. `env.installed` maps filename -> device id and can be
    -- changed mid-test; timers are captured and fired by hand.
    local function controller(env)
        env.installed = env.installed or {}
        env.timers, env.sends = {}, {}
        _G.C4 = control4.load({
            GetUniqueMAC = function() return 'AA:BB:CC' end,
            GetTime = function() return 1000 end,
            GetDeviceID = function() return 77 end,
            UUID = function() return 'abcdabcd-1234-5678-9abc-def012345678' end,
            GetDriverFileName = function() return 'd.c4z' end,
            GetDriverConfigInfo = function() return '1.0' end,
            Hash = function() return string.rep('ab', 32) end,
            JsonEncode = function(_, v) return v end,
            GetDevicesByC4iName = function(_, name)
                local id = env.installed[name]
                if id then return { [id] = {} } end
                return {}
            end,
            SendToDevice = function(_, id, cmd, params)
                if env.failSendsTo == id then error('no such device') end
                table.insert(env.sends, { id = id, cmd = cmd, params = params })
            end,
            SetTimer = function(_, ms, cb)
                local t = { ms = ms, cb = cb }
                t.Cancel = function() t.cancelled = true end
                table.insert(env.timers, t)
                return t
            end,
        })
        _G.Properties = {}
        return env
    end

    local function load(env, initOpts, handlers)
        clearModules()
        controller(env)
        for name, fn in pairs(handlers or {}) do _G[name] = fn end
        require 'harness'
        local anvil = package.loaded.client
        Driverforge:Init('drv_test', initOpts)
        return anvil
    end

    local function liveTimers(env)
        local out = {}
        for _, t in ipairs(env.timers) do
            if not t.cancelled and not t.fired then out[#out + 1] = t end
        end
        return out
    end

    local function fire(t)
        t.fired = true
        t.cb(t)
    end

    local function envelopes(env, eventType)
        local out = {}
        for _, s in ipairs(env.sends) do
            if s.cmd == 'DRIVER_DATA' and s.params.payload.eventType == eventType then
                out[#out + 1] = s.params.payload
            end
        end
        return out
    end

    before_each(function() AgentVerify.ROOT_PUBLIC_KEYS = {} end)
    after_each(function()
        clearModules()
        _G.C4, _G.Properties = nil, nil
        AgentVerify.ROOT_PUBLIC_KEYS = {}
    end)

    describe('at late-init', function()
        it('binds telemetry to the Anvil Agent when it is the only agent', function()
            local env = { installed = { ['anvil-agent.c4z'] = 1 } }
            local anvil = load(env)
            OnDriverLateInit()
            assert.is_true(anvil:isAgentReady())
            assert.are.equal('anvil', anvil:telemetryStatus().agent)
        end)

        it('sends a driver that has not opted into Fleet nothing through the Driverforge Agent', function()
            local env = { installed = { ['driverforge-agent.c4z'] = 2, ['anvil-agent.c4z'] = 1 } }
            local driverHandler = function() end
            local anvil = load(env, nil, { ReceivedFromProxy = driverHandler })
            OnDriverLateInit()

            assert.is_false(anvil:isAgentReady())
            assert.are.equal(0, #env.sends)
            -- Zero impact: the driver's globals are its own, and no loop runs.
            assert.are.equal(driverHandler, _G.ReceivedFromProxy)
            assert.are.equal(0, #liveTimers(env))
        end)

        it('binds a Fleet driver to the Driverforge Agent and never to the Anvil Agent', function()
            local env = { installed = { ['driverforge-agent.c4z'] = 2, ['anvil-agent.c4z'] = 1 } }
            local anvil = load(env, { fleet = {} })
            OnDriverLateInit()
            assert.is_true(anvil:isAgentReady())
            assert.are.equal('driverforge', anvil:telemetryStatus().agent)
            for _, s in ipairs(env.sends) do assert.are.equal(2, s.id) end
        end)

        it('challenges the Driverforge Agent for a Driverforge attestation', function()
            AgentVerify.ROOT_PUBLIC_KEYS = { k = { n = '00', e = '01' } }
            local seen
            AgentVerify.verifyProof = (function(real)
                return function(proof, expected)
                    seen = expected.kind
                    AgentVerify.verifyProof = real
                    return true
                end
            end)(AgentVerify.verifyProof)

            local env = { installed = { ['driverforge-agent.c4z'] = 2 } }
            local anvil = load(env, { fleet = {} })
            OnDriverLateInit()
            local challenge = env.sends[1]
            assert.are.equal('AGENT_VERIFY', challenge.cmd)
            ExecuteCommand('AGENT_VERIFY_PROOF', { nonce = challenge.params.nonce })
            assert.are.equal('driverforge', seen)
            assert.is_true(anvil:isAgentReady())
        end)

        it('takes only the handlers a Fleet driver implements', function()
            local env = { installed = { ['driverforge-agent.c4z'] = 2 } }
            load(env, { fleet = {} }, { ReceivedFromProxy = function() end })
            OnDriverLateInit()
            assert.is_function(_G.ReceivedFromProxy)
            assert.is_nil(_G.OnTimerExpired)
        end)
    end)

    describe('the discovery loop', function()
        it('does not run for a driver that opted into nothing', function()
            local env = {}
            load(env)
            OnDriverLateInit()
            assert.are.equal(0, #liveTimers(env))
        end)

        it('finds a Driverforge Agent installed after load and starts Fleet', function()
            local env = {}
            local anvil = load(env, { fleet = {} }, { ReceivedFromProxy = function() return 'r' end })
            OnDriverLateInit()
            assert.is_false(anvil:isAgentReady())

            local timers = liveTimers(env)
            assert.are.equal(1, #timers)
            assert.is_true(timers[1].ms >= 5000 and timers[1].ms <= 5500)

            fire(timers[1])
            assert.are.equal(1, #liveTimers(env), 'keeps looking while nothing is installed')

            env.installed['driverforge-agent.c4z'] = 9
            fire(liveTimers(env)[1])
            assert.is_true(anvil:isAgentReady())
            assert.are.equal('driverforge', anvil:telemetryStatus().agent)
            assert.are.equal(0, #liveTimers(env), 'the loop stops once bound')
            assert.are.equal('r', ReceivedFromProxy())
            assert.are.equal(1, #envelopes(env, 'lifecycle'))
        end)

        it('binds to an Anvil Agent the loop finds, and stops looking', function()
            local env = {}
            local anvil = load(env, { fleet = {} })
            OnDriverLateInit()
            env.installed['anvil-agent.c4z'] = 1
            fire(liveTimers(env)[1])
            assert.are.equal('anvil', anvil:telemetryStatus().agent)
            assert.are.equal(0, #liveTimers(env))
        end)

        it('steps the delay out over successive misses', function()
            local env = {}
            load(env, { fleet = {} })
            OnDriverLateInit()
            local delays = {}
            for _ = 1, 7 do
                local t = liveTimers(env)[1]
                delays[#delays + 1] = t.ms
                fire(t)
            end
            assert.is_true(delays[5] < 6000)
            assert.is_true(delays[6] >= 10000 and delays[6] < 11000)
        end)
    end)

    describe('agent loss', function()
        it('rebinds to the Anvil Agent when a send to the Driverforge Agent fails', function()
            local env = { installed = { ['driverforge-agent.c4z'] = 2, ['anvil-agent.c4z'] = 1 } }
            local anvil = load(env, { fleet = {} })
            OnDriverLateInit()
            assert.are.equal('driverforge', anvil:telemetryStatus().agent)

            env.installed['driverforge-agent.c4z'] = nil
            env.failSendsTo = 2
            Anvil:CaptureError('boom')

            assert.are.equal('anvil', anvil:telemetryStatus().agent)
            assert.is_true(anvil:isAgentReady())
        end)

        it('goes back to looking when no agent remains', function()
            local env = { installed = { ['driverforge-agent.c4z'] = 2 } }
            local anvil = load(env, { fleet = {} })
            OnDriverLateInit()
            env.installed['driverforge-agent.c4z'] = nil
            env.failSendsTo = 2
            Anvil:CaptureError('boom')
            assert.is_false(anvil:isAgentReady())
            assert.are.equal(1, #liveTimers(env))
        end)
    end)

    describe('a failed Driverforge Agent verification', function()
        it('re-challenges the Driverforge Agent and never falls back to the Anvil Agent', function()
            AgentVerify.ROOT_PUBLIC_KEYS = { k = { n = '00', e = '01' } }
            local env = { installed = { ['driverforge-agent.c4z'] = 2, ['anvil-agent.c4z'] = 1 } }
            local anvil = load(env, { fleet = {} })
            OnDriverLateInit()
            anvil:failVerification('test')

            -- The loop does not treat a latched driver as needing an agent.
            for _, t in ipairs(liveTimers(env)) do
                assert.are_not.equal(5000, t.ms - (t.ms % 1000))
            end
            anvil:retryVerification('test')
            assert.are.equal(2, anvil.AGENT_DEVICE_ID)
            assert.are.equal('driverforge', anvil._agentKind)
        end)
    end)

    describe('Fleet shaping', function()
        local function fleetAnvil(fleetOpts)
            local env = { installed = { ['driverforge-agent.c4z'] = 2 } }
            local anvil = load(env, { fleet = fleetOpts or {} })
            OnDriverLateInit()
            env.sends = {}
            return anvil, env
        end

        it('sends errors but no per-callback events', function()
            local anvil, env = fleetAnvil()
            _G.ReceivedFromProxy = nil
            anvil:sendData(anvil:generateEventPayload('t', 's', 'X', {}, 0, 0, 0, true))
            Anvil:CaptureError('broken')
            assert.are.equal(0, #envelopes(env, 'event'))
            assert.are.equal(1, #envelopes(env, 'error'))
        end)

        it('forwards logs from the configured level up', function()
            local _, env = fleetAnvil({ logLevel = 'info' })
            Anvil:ForwardLog('debug', 'quiet')
            Anvil:ForwardLog('INFO', 'kept')
            Anvil:ForwardLog('error', 'kept too')
            assert.are.equal(2, #envelopes(env, 'log'))
        end)

        it('defaults to warnings and errors', function()
            local _, env = fleetAnvil()
            Anvil:ForwardLog('info', 'dropped')
            Anvil:ForwardLog('warn', 'kept')
            assert.are.equal(1, #envelopes(env, 'log'))
        end)

        it('redacts log arguments, error arguments and track properties', function()
            local anvil, env = fleetAnvil({ redact = { 'zoneCode' } })
            Anvil:ForwardLog('error', 'login', { user = 'u', password = 'p', zoneCode = 7 })
            Anvil:CaptureError('x', nil, { args = { apiKey = 'k', level = 3 } })
            Anvil:Track('scene', { name = 'Evening', token = 't' })

            local log = envelopes(env, 'log')[1].payload
            assert.are.same({ user = 'u', password = '[redacted]', zoneCode = '[redacted]' }, log.args[2])
            local err = envelopes(env, 'error')[1].payload
            assert.are.same({ apiKey = '[redacted]', level = 3 }, err.args)
            local track = envelopes(env, 'track')[1].payload
            assert.are.same({ name = 'Evening', token = '[redacted]' }, track.properties)
            assert.is_not_nil(anvil)
        end)

        it('does not redact for the Anvil Agent', function()
            local env = { installed = { ['anvil-agent.c4z'] = 1 } }
            load(env, { fleet = {} })
            OnDriverLateInit()
            Anvil:Track('scene', { token = 't' })
            assert.are.same({ token = 't' }, envelopes(env, 'track')[1].payload.properties)
        end)
    end)

    describe('metrics and handler timing', function()
        it('folds metrics into a window and sends one summary when it closes', function()
            local env = { installed = { ['driverforge-agent.c4z'] = 2 } }
            load(env, { fleet = {} })
            OnDriverLateInit()
            Anvil.metrics:Increment('scenes')
            Anvil.metrics:Increment('scenes', 2)
            Anvil.metrics:Record('latency', 12, { zone = 'kitchen' })

            local windows = liveTimers(env)
            assert.are.equal(1, #windows)
            assert.are.equal(60000, windows[1].ms)
            fire(windows[1])

            local summary = envelopes(env, 'metric_summary')
            assert.are.equal(1, #summary)
            local metrics = summary[1].payload.metrics
            assert.are.equal(2, #metrics)
            assert.are.equal(3, metrics[1].sum)
            assert.are.equal(0, #liveTimers(env), 'no timer while nothing is recorded')
        end)

        it('summarises handler timing for Fleet', function()
            local env = { installed = { ['driverforge-agent.c4z'] = 2 } }
            load(env, { fleet = {} }, { ReceivedFromProxy = function() end })
            OnDriverLateInit()
            ReceivedFromProxy(5001, 'ON', {})
            fire(liveTimers(env)[1])
            local timing = envelopes(env, 'handler_timing')
            assert.are.equal(1, #timing)
            local names = {}
            for _, h in ipairs(timing[1].payload.handlers) do names[h.handler] = h.calls end
            assert.are.equal(1, names.ReceivedFromProxy)
        end)

        it('records nothing and arms nothing without an agent', function()
            local env = {}
            load(env)
            OnDriverLateInit()
            Anvil.metrics:Increment('scenes')
            Anvil:Track('x')
            assert.are.equal(0, #liveTimers(env))
            assert.are.equal(0, #env.sends)
        end)
    end)

    describe('registered surfaces', function()
        local function extension(env, kinds)
            local s = { name = 'ext', bound = nil }
            s.supported = function() return true end
            s.optedIn = function() return true end
            s.accepts = function(kind) return kinds[kind] == true end
            s.isBound = function() return s.bound ~= nil end
            s.onBind = function(id, kind) s.bound = { id = id, kind = kind } end
            s.onUnbind = function() s.bound = nil end
            return s
        end

        it('binds without verification and without touching telemetry', function()
            local env = { installed = { ['driverforge-agent.c4z'] = 2 } }
            local anvil = load(env)
            local s = extension(env, { driverforge = true })
            assert.truthy(Driverforge:RegisterSurface(s))
            OnDriverLateInit()
            assert.are.same({ id = 2, kind = 'driverforge' }, s.bound)
            assert.is_false(anvil:isAgentReady())
        end)

        it('keeps the loop running for an opted-in surface until it binds', function()
            local env = {}
            load(env)
            local s = extension(env, { driverforge = true })
            Driverforge:RegisterSurface(s)
            OnDriverLateInit()
            assert.are.equal(1, #liveTimers(env))
            env.installed['driverforge-agent.c4z'] = 3
            fire(liveTimers(env)[1])
            assert.are.equal(3, s.bound.id)
            assert.are.equal(0, #liveTimers(env))
        end)

        it('Wake restarts the schedule from its shortest wait', function()
            local env = {}
            load(env)
            local handle = Driverforge:RegisterSurface(extension(env, { driverforge = true }))
            OnDriverLateInit()
            for _ = 1, 8 do fire(liveTimers(env)[1]) end
            assert.is_true(liveTimers(env)[1].ms >= 10000)
            handle.Wake()
            local live = liveTimers(env)
            assert.are.equal(1, #live)
            assert.is_true(live[1].ms < 6000)
        end)

        it('binds a surface registered after late-init straight away', function()
            local env = { installed = { ['driverforge-agent.c4z'] = 2 } }
            load(env)
            OnDriverLateInit()
            local s = extension(env, { driverforge = true })
            Driverforge:RegisterSurface(s)
            assert.are.equal(2, s.bound.id)
        end)

        it('routes its protocol commands to it, never to the driver', function()
            local env = { installed = { ['driverforge-agent.c4z'] = 2 } }
            local driverSaw = {}
            load(env, nil, { ExecuteCommand = function(cmd) driverSaw[#driverSaw + 1] = cmd end })
            local s = extension(env, { driverforge = true })
            local got
            s.commands = { EXT_RESPONSE = function(params) got = params end }
            Driverforge:RegisterSurface(s)
            OnDriverLateInit()

            ExecuteCommand('EXT_RESPONSE', { payload = 'x' })
            ExecuteCommand('DRIVER_COMMAND', {})
            assert.are.same({ payload = 'x' }, got)
            assert.are.same({ 'DRIVER_COMMAND' }, driverSaw)
        end)

        it('takes ExecuteCommand for a commands surface even with telemetry dark', function()
            local env = { installed = { ['driverforge-agent.c4z'] = 2 } }
            local anvil = load(env)
            local s = extension(env, { driverforge = true })
            s.commands = { EXT_RESPONSE = function() end }
            Driverforge:RegisterSurface(s)
            OnDriverLateInit()
            assert.is_false(anvil:isAgentReady())
            assert.is_function(_G.ExecuteCommand)
        end)

        it('gives ExecuteCommand back when no bound surface needs it', function()
            local env = {}
            load(env)
            local s = extension(env, { driverforge = true })
            s.commands = { EXT_RESPONSE = function() end }
            Driverforge:RegisterSurface(s)
            OnDriverLateInit()
            assert.is_nil(_G.ExecuteCommand)
        end)

        it('configures a surface registered after Init with its options', function()
            local env = {}
            load(env, { ext = { mode = 'x' } })
            local s = extension(env, { driverforge = true })
            local got
            s.configure = function(options, token) got = { options, token } end
            Driverforge:RegisterSurface(s)
            assert.are.same({ { mode = 'x' }, 'drv_test' }, got)
        end)

        it('rejects a malformed surface', function()
            local env = {}
            load(env)
            local handle, reason = Driverforge:RegisterSurface({ name = 'bad' })
            assert.is_nil(handle)
            assert.matches('missing', reason)
        end)
    end)
end)
