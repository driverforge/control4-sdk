describe('surfaces', function()
    local Surfaces = require 'surfaces'

    local function surface(overrides)
        local s = {
            name = 'test',
            bound = nil,
            supported = function() return true end,
            optedIn = function() return true end,
            accepts = function() return true end,
        }
        s.isBound = function() return s.bound ~= nil end
        s.onBind = function(id, kind) s.bound = { id = id, kind = kind } end
        s.onUnbind = function() s.bound = nil end
        for k, v in pairs(overrides or {}) do s[k] = v end
        return s
    end

    describe('schedule', function()
        it('makes 11 checks in the first two minutes', function()
            local elapsed, checks, step = 0, 0, 1
            while true do
                elapsed = elapsed + Surfaces.delayFor(step)
                if elapsed > 120000 then break end
                checks = checks + 1
                step = step + 1
            end
            assert.are.equal(11, checks)
        end)

        it('keeps gaps at a minute or less until about eight minutes in', function()
            local elapsed, step = 0, 1
            while Surfaces.delayFor(step) <= 60000 do
                elapsed = elapsed + Surfaces.delayFor(step)
                step = step + 1
            end
            assert.is_true(elapsed >= 7 * 60000 and elapsed <= 9 * 60000)
        end)

        it('reaches the ten-minute ceiling about 22 minutes after load', function()
            local elapsed = 0
            for step = 1, #Surfaces.SCHEDULE_MS do elapsed = elapsed + Surfaces.delayFor(step) end
            assert.is_true(elapsed >= 21 * 60000 and elapsed <= 23 * 60000)
            assert.are.equal(600000, Surfaces.delayFor(#Surfaces.SCHEDULE_MS + 1))
            assert.are.equal(600000, Surfaces.delayFor(500))
        end)

        it('derives bounded jitter from the seed, not from math.random', function()
            local original = math.random
            math.random = function() error('math.random must not be used') end
            local a = Surfaces.jitter(5000, 1001)
            local b = Surfaces.jitter(5000, 1002)
            math.random = original
            assert.are_not.equal(a, b)
            assert.is_true(a >= 0 and a <= 500)
            assert.are.equal(a, Surfaces.jitter(5000, 1001))
            assert.are.equal(0, Surfaces.jitter(5000, nil))
        end)
    end)

    describe('registry', function()
        it('rejects a surface missing a callback', function()
            local r = Surfaces.new()
            local s = surface()
            s.onUnbind = nil
            local ok, reason = Surfaces.register(r, s)
            assert.is_nil(ok)
            assert.matches('missing onUnbind', reason)
        end)

        it('rejects a duplicate name', function()
            local r = Surfaces.new()
            assert.truthy(Surfaces.register(r, surface()))
            local ok, reason = Surfaces.register(r, surface())
            assert.is_nil(ok)
            assert.matches('already registered', reason)
        end)

        it('rejects a name the SDK reads as its own option', function()
            local ok, reason = Surfaces.register(Surfaces.new(), surface({ name = 'fleet' }))
            assert.is_nil(ok)
            assert.matches('is an SDK option', reason)
        end)

        it('hands each surface only its own options', function()
            local r = Surfaces.new()
            local got = {}
            Surfaces.register(r, surface({ name = 'a', configure = function(o, t) got.a = { o, t } end }))
            Surfaces.register(r, surface({ name = 'b', configure = function(o, t) got.b = { o, t } end }))
            Surfaces.configure(r, { a = { x = 1 } }, 'drv_t')
            assert.are.same({ { x = 1 }, 'drv_t' }, got.a)
            assert.are.same({ nil, 'drv_t' }, got.b)
        end)

        it('contains a configure that throws', function()
            local r = Surfaces.new()
            Surfaces.register(r, surface({ configure = function() error('boom') end }))
            assert.has_no.errors(function() Surfaces.configure(r, {}, 'drv_t') end)
        end)

        it('binds only surfaces that accept the kind', function()
            local r = Surfaces.new()
            local anvilOnly = surface({ name = 'a', accepts = function(k) return k == 'anvil' end })
            local any = surface({ name = 'b' })
            Surfaces.register(r, anvilOnly)
            Surfaces.register(r, any)

            local bound = Surfaces.bind(r, 42, 'driverforge')
            assert.are.same({ 'b' }, bound)
            assert.is_nil(anvilOnly.bound)
            assert.are.same({ id = 42, kind = 'driverforge' }, any.bound)
        end)

        it('does not bind a surface below its floor', function()
            local r = Surfaces.new()
            local s = surface({ supported = function() return false end })
            Surfaces.register(r, s)
            Surfaces.bind(r, 1, 'anvil')
            assert.is_nil(s.bound)
            assert.is_false(Surfaces.anySupported(r))
        end)

        it('needs an agent only for an opted-in, supported, unbound surface', function()
            local r = Surfaces.new()
            local optedOut = surface({ name = 'off', optedIn = function() return false end })
            Surfaces.register(r, optedOut)
            assert.is_false(Surfaces.needsAgent(r))

            local optedIn = surface({ name = 'on' })
            Surfaces.register(r, optedIn)
            assert.is_true(Surfaces.needsAgent(r))

            Surfaces.bind(r, 1, 'driverforge')
            assert.is_false(Surfaces.needsAgent(r))

            Surfaces.unbind(r)
            assert.is_nil(optedIn.bound)
            assert.is_true(Surfaces.needsAgent(r))
        end)

        it('contains a surface that throws', function()
            local r = Surfaces.new()
            local bad = surface({ name = 'bad', accepts = function() error('boom') end })
            local good = surface({ name = 'good' })
            Surfaces.register(r, bad)
            Surfaces.register(r, good)
            local bound
            assert.has_no.errors(function() bound = Surfaces.bind(r, 1, 'anvil') end)
            assert.are.same({ 'good' }, bound)
        end)
    end)
end)
