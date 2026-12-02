describe('redact', function()
    local Redact = require 'redact'

    describe('isSecretName', function()
        it('matches secret names however they are written', function()
            for _, name in ipairs({ 'password', 'Password', 'api_key', 'apiKey',
                'API-Key', 'wifiPassword', 'refreshToken', 'client_secret',
                'Authorization', 'pin', 'privateKey', 'x.api.key' }) do
                assert.is_true(Redact.isSecretName(name), name)
            end
        end)

        it('leaves ordinary names alone', function()
            for _, name in ipairs({ 'level', 'zone', 'brightness', 'name',
                'spinner', 'opinion', 'keypad', 'monkey', 'author' }) do
                assert.is_false(Redact.isSecretName(name), name)
            end
        end)

        it('matches driver-configured names exactly, not as fragments', function()
            local extra = Redact.extraNames({ 'code', 'Serial_Number' })
            assert.is_true(Redact.isSecretName('code', extra))
            assert.is_true(Redact.isSecretName('serialNumber', extra))
            assert.is_false(Redact.isSecretName('zipcode', extra))
        end)

        it('ignores non-string keys', function()
            assert.is_false(Redact.isSecretName(1))
        end)
    end)

    describe('value', function()
        it('redacts secret keys at any depth', function()
            local out = Redact.value({
                user = 'sam',
                password = 'hunter2',
                nested = { apiKey = 'abc', ok = 1 },
            })
            assert.are.same({
                user = 'sam',
                password = '[redacted]',
                nested = { apiKey = '[redacted]', ok = 1 },
            }, out)
        end)

        it('does not modify the driver table', function()
            local input = { token = 'abc' }
            Redact.value(input)
            assert.are.equal('abc', input.token)
        end)

        it('truncates long strings', function()
            local out = Redact.value({ s = string.rep('x', Redact.MAX_STRING + 10) })
            assert.are.equal(Redact.MAX_STRING + #'…[truncated]', #out.s)
        end)

        it('caps the number of keys', function()
            local input = {}
            for i = 1, Redact.MAX_KEYS + 5 do input[i] = i end
            local out = Redact.value(input)
            assert.are.equal('5 more', out['…'])
        end)

        it('survives cycles and deep nesting', function()
            local a = {}
            a.self = a
            assert.are.equal('[cycle]', Redact.value(a).self)

            local deep, cursor = {}, nil
            cursor = deep
            for _ = 1, Redact.MAX_DEPTH + 2 do cursor.next = {}; cursor = cursor.next end
            assert.has_no.errors(function() Redact.value(deep) end)
        end)

        it('replaces functions without calling them', function()
            local out = Redact.value({ fn = function() error('called') end })
            assert.are.equal('<function>', out.fn)
        end)

        it('does not run a __pairs metamethod', function()
            local t = setmetatable({ a = 1 }, { __pairs = function() error('ran') end })
            assert.are.same({ a = 1 }, Redact.value(t))
        end)
    end)
end)
