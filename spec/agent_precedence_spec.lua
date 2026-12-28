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
        local calls = {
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
        }
        -- C4 is read-only once loaded: a test's own calls go in env.c4.
        for name, fn in pairs(env.c4 or {}) do calls[name] = fn end
        _G.C4 = control4.load(calls)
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

    it('dispatches verified invocations once through the instrumented handlers', function()
        local anvil = load({ c4 = {
            JsonDecode = function(_, value) return require('cjson').decode(value) end,
            UpdateProperty = function(_, name, value) Properties[name] = value end,
        } })
        anvil._verifyState, anvil._agentKind, anvil.AGENT_DEVICE_ID = 'verified', 'anvil', 42
        local enabled = stub(AgentVerify, 'enabled').returns(true)
        local verify = stub(AgentVerify, 'verifyInvocation').returns(false)
        local calls = {}
        local contexts = {}
        function anvil:instrumentWithTrace(invocation, name, _, ...)
            calls[#calls + 1] = { invocation.traceId, name, ... }
            contexts[#contexts + 1] = invocation.context or false
        end
        Properties.Label = 'initial'

        local params = {
            nonce = string.rep('a1', 16), timestamp = tostring(os.time()),
            body = '{"kind":"call","name":"ExecuteCommand","args":["START",{}]}',
        }
        anvil:handleProtocolCommand('ANVIL_DRIVER_INVOKE', params)
        verify.returns(true)
        anvil:handleProtocolCommand('ANVIL_DRIVER_INVOKE', params)
        anvil:handleProtocolCommand('ANVIL_DRIVER_INVOKE', params)
        params = { nonce = string.rep('a2', 16), timestamp = params.timestamp,
            body = '{"kind":"call","name":"ReceivedFromProxy","args":[5001,"ON",{}]}' }
        anvil:handleProtocolCommand('ANVIL_DRIVER_INVOKE', params)
        params = { nonce = string.rep('a3', 16), timestamp = params.timestamp,
            body = '{"kind":"property","name":"Label","value":""}' }
        anvil:handleProtocolCommand('ANVIL_DRIVER_INVOKE', params)
        verify:revert()
        enabled:revert()

        assert.are.same({
            { string.rep('a1', 16), 'ExecuteCommand', 'START', {} },
            { string.rep('a2', 16), 'ReceivedFromProxy', 5001, 'ON', {} },
            { string.rep('a3', 16), 'OnPropertyChanged', 'Label' },
        }, calls)
        assert.are.equal('', Properties.Label)
        -- The value before the change is read directly, not from the snapshot.
        assert.are.same({ false, false, { property = { name = 'Label', from = 'initial', to = '' } } }, contexts)
    end)

    it('points a network connection at a new address and reconnects its auto-connect ports', function()
        local c4calls = {}
        local function record(name)
            return function(_, ...) c4calls[#c4calls + 1] = { name, ... } end
        end
        local anvil = load({ c4 = {
            JsonDecode = function(_, value) return require('cjson').decode(value) end,
            SetBindingAddress = record('SetBindingAddress'),
            NetDisconnect = record('NetDisconnect'),
            NetConnect = record('NetConnect'),
        } })
        anvil._verifyState, anvil._agentKind, anvil.AGENT_DEVICE_ID = 'verified', 'anvil', 42
        local enabled = stub(AgentVerify, 'enabled').returns(true)
        local verify = stub(AgentVerify, 'verifyInvocation').returns(true)
        local traced = {}
        function anvil:instrumentWithTrace(invocation, name, func, ...)
            traced[#traced + 1] = { invocation.traceId, name, ... }
            func(...)
        end

        local n = 0
        local function invoke(body)
            n = n + 1
            anvil:handleProtocolCommand('ANVIL_DRIVER_INVOKE', {
                nonce = string.format('%032x', n), timestamp = tostring(os.time()), body = body })
        end
        invoke('{"kind":"connection","binding":6001,"address":"192.168.1.20","ports":['
            .. '{"number":23,"type":"TCP","connect":true},{"number":443,"type":"SSL","connect":true},'
            .. '{"number":9131,"type":"UDP","connect":false}]}')
        invoke('{"kind":"connection","binding":6002,"address":"192.168.1.20"}')
        invoke('{"kind":"connection","binding":"x","address":"192.168.1.20"}')
        invoke('{"kind":"connection","binding":6003,"address":""}')
        verify:revert()
        enabled:revert()

        assert.are.same({
            { string.format('%032x', 1), 'SetBindingAddress', 6001, '192.168.1.20' },
            { string.format('%032x', 2), 'SetBindingAddress', 6002, '192.168.1.20' },
        }, traced)
        assert.are.same({
            { 'SetBindingAddress', 6001, '192.168.1.20' },
            { 'NetDisconnect', 6001, 23 }, { 'NetConnect', 6001, 23, 'TCP' },
            { 'NetDisconnect', 6001, 443 }, { 'NetConnect', 6001, 443 },
            { 'NetDisconnect', 6001, 9131 },
            { 'SetBindingAddress', 6002, '192.168.1.20' },
        }, c4calls)
    end)

    describe('connection addresses set through the agent', function()
        -- A controller whose connections have addresses and whose
        -- persistence is a table, recording the connection calls in order.
        local function connectionController(addresses, store, calls)
            local function record(name)
                return function(_, ...) calls[#calls + 1] = { name, ... } end
            end
            return {
                JsonDecode = function(_, value) return require('cjson').decode(value) end,
                GetBindingAddress = function(_, id) return addresses[id] end,
                SetBindingAddress = function(_, id, address)
                    addresses[id] = address
                    calls[#calls + 1] = { 'SetBindingAddress', id, address }
                end,
                NetDisconnect = record('NetDisconnect'),
                NetConnect = record('NetConnect'),
                PersistGetValue = function(_, name)
                    calls[#calls + 1] = { 'PersistGetValue', name }
                    return store[name]
                end,
                PersistSetValue = function(_, name, value) store[name] = value end,
            }
        end

        local KEPT = { ['6001'] = {
            address = '192.168.1.20', saved = '192.168.1.250',
            ports = { { number = 23, type = 'TCP', connect = true } },
        } }

        local function copy(t)
            if type(t) ~= 'table' then return t end
            local out = {}
            for k, v in pairs(t) do out[k] = copy(v) end
            return out
        end

        it('keeps the address with the project address it replaced, until set back to it', function()
            local addresses, store, calls = { [6001] = '192.168.1.250' }, {}, {}
            local anvil = load({ c4 = connectionController(addresses, store, calls) })
            anvil._verifyState, anvil._agentKind, anvil.AGENT_DEVICE_ID = 'verified', 'anvil', 42
            local enabled = stub(AgentVerify, 'enabled').returns(true)
            local verify = stub(AgentVerify, 'verifyInvocation').returns(true)
            function anvil:instrumentWithTrace(_, _, func, ...) func(...) end
            local n = 0
            local function invoke(address)
                n = n + 1
                anvil:handleProtocolCommand('ANVIL_DRIVER_INVOKE', {
                    nonce = string.format('%032x', n), timestamp = tostring(os.time()),
                    body = '{"kind":"connection","binding":6001,"address":"' .. address
                        .. '","ports":[{"number":23,"type":"TCP","connect":true}]}' })
            end

            invoke('192.168.1.20')
            assert.are.same(KEPT, store['driverforge.connections'])
            -- A second change still remembers the project's own address.
            invoke('192.168.1.30')
            assert.are.same('192.168.1.250', store['driverforge.connections']['6001'].saved)
            assert.are.same('192.168.1.30', store['driverforge.connections']['6001'].address)
            -- Back to the project's address: nothing left to restore.
            invoke('192.168.1.250')
            assert.are.same({}, store['driverforge.connections'])
            verify:revert()
            enabled:revert()
        end)

        it('restores a kept address after the driver\'s own late init, with the Anvil Agent installed', function()
            local addresses = { [6001] = '192.168.1.250' }
            local store, calls = { ['driverforge.connections'] = copy(KEPT) }, {}
            local env = { installed = { ['anvil-agent.c4z'] = 42 }, c4 = connectionController(addresses, store, calls) }
            local anvil = load(env, nil, {
                OnDriverLateInit = function() calls[#calls + 1] = { 'driver late init' } end,
            })
            local contexts = {}
            local instrumentWithTrace = anvil.instrumentWithTrace
            function anvil:instrumentWithTrace(invocation, name, ...)
                if name == 'SetBindingAddress' then contexts[#contexts + 1] = invocation.context end
                return instrumentWithTrace(self, invocation, name, ...)
            end
            OnDriverLateInit()

            assert.are.same({
                { 'driver late init' },
                { 'PersistGetValue', 'driverforge.connections' },
                { 'SetBindingAddress', 6001, '192.168.1.20' },
                { 'NetDisconnect', 6001, 23 }, { 'NetConnect', 6001, 23, 'TCP' },
            }, calls)
            assert.are.same({ { connection = { from = '192.168.1.250', to = '192.168.1.20', restored = true } } }, contexts)
            assert.are.same(KEPT, store['driverforge.connections'])
        end)

        it('forgets a kept address once the project address has changed in Composer', function()
            local addresses = { [6001] = '192.168.1.99' }
            local store, calls = { ['driverforge.connections'] = copy(KEPT) }, {}
            load({ installed = { ['anvil-agent.c4z'] = 42 }, c4 = connectionController(addresses, store, calls) })
            OnDriverLateInit()

            assert.are.same({ { 'PersistGetValue', 'driverforge.connections' } }, calls)
            assert.are.same({}, store['driverforge.connections'])
            assert.are.equal('192.168.1.99', addresses[6001])
        end)

        it('reads and changes nothing without the Anvil Agent', function()
            for _, installed in ipairs({ {}, { ['driverforge-agent.c4z'] = 2 } }) do
                local addresses = { [6001] = '192.168.1.250' }
                local store, calls = { ['driverforge.connections'] = copy(KEPT) }, {}
                load({ installed = installed, c4 = connectionController(addresses, store, calls) })
                OnDriverLateInit()

                assert.are.same({}, calls)
                assert.are.same(KEPT, store['driverforge.connections'])
                assert.are.equal('192.168.1.250', addresses[6001])
            end
        end)
    end)

    it('calls a driver function by name, never a Lua built-in or the SDK wrapper', function()
        local lateInit = function() end
        local anvil = load({ c4 = {
            JsonDecode = function(_, value) return require('cjson').decode(value) end,
        } }, nil, { OnDriverLateInit = lateInit })
        anvil._verifyState, anvil._agentKind, anvil.AGENT_DEVICE_ID = 'verified', 'anvil', 42
        local enabled = stub(AgentVerify, 'enabled').returns(true)
        local verify = stub(AgentVerify, 'verifyInvocation').returns(true)
        local calls = {}
        function anvil:instrumentWithTrace(_, name, func, ...)
            calls[#calls + 1] = { name = name, func = func, args = { ... } }
        end
        _G.RefreshStations = function() end

        local n = 0
        local function invoke(body)
            n = n + 1
            anvil:handleProtocolCommand('ANVIL_DRIVER_INVOKE', {
                nonce = string.format('%032x', n), timestamp = tostring(os.time()), body = body })
        end
        invoke('{"kind":"call","name":"RefreshStations","args":["all",{"force":true}]}')
        invoke('{"kind":"call","name":"OnDriverLateInit"}')
        invoke('{"kind":"call","name":"UIRequest","args":["GET_QUEUE",{}]}')
        invoke('{"kind":"call","name":"NotDefinedAnywhere"}')
        invoke('{"kind":"call","name":"loadstring","args":["os.exit()"]}')
        invoke('{"kind":"call","name":"os.exit"}')
        verify:revert()
        enabled:revert()
        _G.RefreshStations = nil

        assert.are.equal(4, #calls)
        assert.are.same({ 'RefreshStations', 'all', true },
            { calls[1].name, calls[1].args[1], calls[1].args[2].force })
        assert.is_function(calls[1].func)
        -- The driver's own late init, not the SDK's wrapper that reruns discovery.
        assert.are.equal(lateInit, calls[2].func)
        assert.are_not.equal(_G.OnDriverLateInit, calls[2].func)
        -- Unimplemented callbacks and unknown names run nothing but are recorded.
        assert.are.same({ 'UIRequest', 'NotDefinedAnywhere' }, { calls[3].name, calls[4].name })
        assert.is_nil(calls[3].func)
        assert.is_nil(calls[4].func)
    end)

    it('rejects a replay targeting another project before calling a handler', function()
        local anvil = load({ c4 = {
            JsonDecode = function(_, body) return require('cjson').decode(body) end,
        } })
        anvil._verifyState, anvil._agentKind, anvil.AGENT_DEVICE_ID = 'verified', 'anvil', 42
        local enabled = stub(AgentVerify, 'enabled').returns(true)
        local verify = stub(AgentVerify, 'verifyInvocation').returns(true)
        local matches = stub(AgentVerify, 'matchesProject').returns(false)
        local seen
        function anvil:instrumentWithTrace(invocation)
            seen = invocation
        end
        local replayOf = string.rep('a', 32)
        local params = { nonce = string.rep('b', 32), timestamp = tostring(os.time()),
            body = '{"kind":"call","name":"ExecuteCommand","args":["START"],"replayOf":"' .. replayOf
                .. '","projectFingerprint":"' .. string.rep("c", 64) .. '"}' }
        anvil:handleProtocolCommand('ANVIL_DRIVER_INVOKE', params)
        assert.is_nil(seen)
        matches.returns(true)
        anvil:handleProtocolCommand('ANVIL_DRIVER_INVOKE', params)
        matches:revert()
        verify:revert()
        enabled:revert()
        assert.are.same({ traceId = params.nonce, replayOf = replayOf }, seen)
    end)

    describe('binary data', function()
        local REPLY = '\34\201\0\0\242\176\255\255'
        local HEX = { encoding = 'hex', value = '22c90000f2b0ffff' }

        -- LuaJIT can read a handler's parameter names, so its arguments are
        -- recorded by name there and by position on PUC Lua.
        local function dataArg(args) return args.strData or args[3] end

        local function connected(kind, handlers)
            local env = { installed = { ['anvil-agent.c4z'] = 42 }, c4 = {
                JsonDecode = function(_, value) return require('cjson').decode(value) end,
            } }
            local anvil = load(env, nil, handlers)
            OnDriverLateInit()
            anvil._verifyState, anvil._agentKind = 'verified', kind
            env.sends = {}
            return anvil, env
        end

        it('reaches the agent as hex in arguments and results, while the driver gets the bytes', function()
            local received
            local _, env = connected('anvil', { ReceivedFromNetwork = function(idBinding, nPort, strData)
                received = strData
                return strData
            end })
            assert.are.equal(REPLY, ReceivedFromNetwork(6001, 502, REPLY))
            assert.are.equal(REPLY, received)
            local event = envelopes(env, 'event')[1].payload
            assert.are.same(HEX, dataArg(event.args))
            assert.are.same(HEX, event.result)
            assert.are.same({ { value = HEX } }, event.results)
        end)

        it('is escaped in a log message and an error message, which stay strings', function()
            local anvil, env = connected('anvil', { ReceivedFromNetwork = function(_, _, strData)
                error('bad reply ' .. strData, 0)
            end })
            anvil:forwardLogArgs('info', { n = 2, 'reply:', '\255\0' })
            pcall(ReceivedFromNetwork, 6001, 502, '\255')
            local log = envelopes(env, 'log')[1].payload
            assert.are.equal('reply: \\xFF\\x00', log.message)
            assert.are.same({ 'reply:', { encoding = 'hex', value = 'ff00' } }, log.args)
            local err = envelopes(env, 'error')[1].payload
            assert.are.equal('bad reply \\xFF', err.value)
            assert.are.same({ encoding = 'hex', value = 'ff' }, dataArg(err.args))
        end)

        it('stays readable for Fleet, whose ingestion scans values for secrets', function()
            local anvil = load({})
            anvil._agentKind = 'driverforge'
            local wire = anvil:encodeBinary({ eventType = 'log',
                payload = { message = 'x', args = { 'token=abc\0' } } })
            assert.are.same({ 'token=abc\\x00' }, wire.payload.args)
        end)

        it('is restored before a replay calls the driver', function()
            local received
            local anvil = connected('anvil', { ReceivedFromNetwork = function(...) received = { ... } end })
            local enabled = stub(AgentVerify, 'enabled').returns(true)
            local verify = stub(AgentVerify, 'verifyInvocation').returns(true)
            anvil:handleProtocolCommand('ANVIL_DRIVER_INVOKE', {
                nonce = string.rep('d', 32), timestamp = tostring(os.time()),
                body = '{"kind":"call","name":"ReceivedFromNetwork","args":[6001,502,'
                    .. '{"encoding":"hex","value":"22c90000f2b0ffff"}]}' })
            verify:revert()
            enabled:revert()
            assert.are.same({ 6001, 502, REPLY }, received)
        end)
    end)

    describe('under driverforge run', function()
        local env, anvil, forwarded, enabled, verify

        before_each(function()
            env = { installed = { ['anvil-agent.c4z'] = 42 }, c4 = {
                JsonDecode = function(_, value) return require('cjson').decode(value) end,
                UpdateProperty = function(_, name, value) Properties[name] = value end,
            } }
            forwarded = {}
            anvil = load(env, { forwardInvocation = function(call) forwarded[#forwarded + 1] = call end,
                forwardedHandlers = { 'ReceivedFromProxy' } },
                { ReceivedFromProxy = function() error('the stub forwarder must not run') end })
            OnDriverLateInit()
            anvil._verifyState, anvil._agentKind = 'verified', 'anvil'
            enabled = stub(AgentVerify, 'enabled').returns(true)
            verify = stub(AgentVerify, 'verifyInvocation').returns(true)
            env.sends = {}
        end)
        after_each(function()
            verify:revert()
            enabled:revert()
        end)

        local n = 0
        local function invoke(body)
            n = n + 1
            local nonce = string.format('%032x', n)
            anvil:handleProtocolCommand('ANVIL_DRIVER_INVOKE', {
                nonce = nonce, timestamp = tostring(os.time()), body = body })
            return nonce
        end

        it('forwards a call and records its event only when the result comes back', function()
            local trace = invoke('{"kind":"call","name":"Ping","args":["a",2]}')
            assert.are.equal(1, #forwarded)
            local call = forwarded[1]
            assert.are.same({ trace, 'Ping', { n = 2, 'a', 2 } }, { call.traceId, call.name, call.args })
            assert.are.equal(0, #envelopes(env, 'event'))

            call.log('info', 'pinging')
            call.complete({ ok = true, results = { n = 2, 'pong', nil }, paramNames = { 'message', 'count' } })
            call.complete({ ok = true, results = { n = 1, 'again' } })

            local events = envelopes(env, 'event')
            assert.are.equal(1, #events)
            local event = events[1].payload
            assert.are.same({ trace, 'Ping', 'ok', true, 'pong', { { value = 'pong' }, {} }, { message = 'a', count = 2 } },
                { event.traceId, event.name, event.status, event.implemented, event.result, event.results, event.args })
            assert.are.equal('message,count', event.tags.replayArgNames)
            assert.are.equal('pinging', event.lastLog)
            local log = envelopes(env, 'log')[1].payload
            assert.are.same({ trace, event.spanId, 'Ping' }, { log.traceId, log.spanId, log.eventName })
        end)

        it('records a function the developer machine lacks as not implemented', function()
            invoke('{"kind":"call","name":"NoSuchFunction"}')
            forwarded[1].complete({ implemented = false })
            local event = envelopes(env, 'event')[1].payload
            assert.are.same({ 'NoSuchFunction', false, 0 }, { event.name, event.implemented, event.duration })
        end)

        it('records a failure with its error, linked both ways', function()
            local trace = invoke('{"kind":"call","name":"Ping"}')
            local stack = { schemaVersion = 1, captureKind = 'exception', status = 'ok', frames = {} }
            forwarded[1].complete({ ok = false, error = 'driver.lua:3: boom', stacktrace = stack })
            local event = envelopes(env, 'event')[1].payload
            local err = envelopes(env, 'error')[1].payload
            assert.are.same({ 'error', 'driver.lua:3: boom' }, { event.status, event.errorMessage })
            assert.are.equal(event.errorId, err.id)
            assert.are.equal(trace, err.traceId)
        end)

        it('changes the property here and forwards only the handler', function()
            Properties.Label = 'before'
            invoke('{"kind":"property","name":"Label","value":"after"}')
            assert.are.equal('after', Properties.Label)
            assert.are.same({ 'OnPropertyChanged', { n = 1, 'Label' } }, { forwarded[1].name, forwarded[1].args })
            forwarded[1].complete({ ok = true, results = { n = 0 } })
            local event = envelopes(env, 'event')[1].payload
            assert.are.same({ name = 'Label', from = 'before', to = 'after' }, event.context.property)
        end)

        it('records a forwarded callback when the developer machine answers', function()
            assert.is_nil(ReceivedFromProxy(5001, 'ON', {}))
            assert.are.equal(1, #forwarded)
            local call = forwarded[1]
            assert.are.same({ 'ReceivedFromProxy', { n = 3, 5001, 'ON', {} } }, { call.name, call.args })
            assert.are.equal(32, #call.traceId)
            assert.are.equal(0, #envelopes(env, 'event'))
            call.complete({ ok = true, results = { n = 1, 'handled' },
                paramNames = { 'idBinding', 'strCommand', 'tParams' } })
            local event = envelopes(env, 'event')[1].payload
            assert.are.same({ call.traceId, 'handled', { idBinding = 5001, strCommand = 'ON', tParams = {} } },
                { event.traceId, event.result, event.args })
        end)

        it('never forwards a Lua built-in', function()
            invoke('{"kind":"call","name":"print","args":["x"]}')
            assert.are.equal(0, #forwarded)
        end)
    end)

    it('returns the selected driver state and redacts secret values', function()
        local env = { c4 = {
            GetDeviceVariables = function(_, deviceId)
                assert.are.equal(77, deviceId)
                return { [10] = { name = 'Power', value = true }, [11] = { name = 'API Key', value = 'test-key' } }
            end,
        } }
        local anvil = load(env)
        anvil.AGENT_DEVICE_ID = 42
        Properties.Label = 'Bench'
        Properties.Password = 'test-password'
        anvil:sendDriverState(77, 'abc')
        assert.are.same({
            id = 42,
            cmd = 'ANVIL_DRIVER_STATE',
            params = { nonce = 'abc', body = {
                properties = { Label = 'Bench', Password = '[redacted]' },
                variables = { [10] = { name = 'Power', value = true }, [11] = '[redacted]' },
            } },
        }, env.sends[#env.sends])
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
