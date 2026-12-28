local Binary = require 'binary_strings'

describe('binary_strings', function()
    -- A Modbus reply: NULs, and bytes that look like the start of a UTF-8
    -- character but are not.
    local REPLY = '\34\201\0\0\242\176\255\255'

    it('sends a binary string as hex and restores the same bytes', function()
        local encoded = Binary.encode({ idBinding = 6001, data = REPLY })
        assert.are.same({ idBinding = 6001, data = { encoding = 'hex', value = '22c90000f2b0ffff' } }, encoded)
        assert.are.same({ idBinding = 6001, data = REPLY }, Binary.decode(encoded))
    end)

    it('restores every byte value', function()
        local bytes = {}
        for i = 0, 255 do bytes[#bytes + 1] = string.char(i) end
        local all = table.concat(bytes)
        assert.are.equal(all, Binary.decode(Binary.encode(all)))
        for i = 0, 255 do
            assert.are.equal(string.char(i), Binary.decode(Binary.encode(string.char(i))))
        end
    end)

    it('returns text untouched, without copying it', function()
        local args = { 'plain', 'caf\195\169 \226\130\172 \240\159\146\161', '', '\r\n\t\1', nested = { 1, true } }
        assert.are.equal(args, Binary.encode(args))
    end)

    it('never changes the caller\'s table', function()
        local inner = { REPLY }
        local args = { inner = inner, other = {} }
        local encoded = Binary.encode(args)
        assert.are.equal(REPLY, inner[1])
        assert.are.equal(inner, args.inner)
        assert.are.equal(args.other, encoded.other)
    end)

    it('never runs a driver metamethod', function()
        local function boom() error('metamethod ran') end
        local value = setmetatable({ REPLY }, { __index = boom, __pairs = boom, __len = boom, __newindex = boom })
        assert.are.same({ { encoding = 'hex', value = '22c90000f2b0ffff' } }, Binary.encode(value))
    end)

    it('terminates on a table that contains itself', function()
        local value = { REPLY }
        value.self = value
        assert.are.equal('hex', Binary.encode(value)[1].encoding)
    end)

    it('escapes binary bytes where the field has to stay a string', function()
        assert.are.equal('got "\\xC9\\x00\\x00A" caf\195\169', Binary.escape('got "\201\0\0A" caf\195\169'))
        assert.are.same({ property = { to = '\\xFF' } }, Binary.escape({ property = { to = '\255' } }))
    end)

    it('escapes a binary table key', function()
        assert.are.same({ ['\\xFF'] = 1 }, Binary.encode({ ['\255'] = 1 }))
    end)

    it('leaves a driver\'s own table alone when it only resembles an encoded string', function()
        for _, value in ipairs({
            { encoding = 'hex', value = '68656c6c6f' },
            { encoding = 'hex', value = 'ff0' },
            { encoding = 'hex', value = 'zz' },
            { encoding = 'hex', value = 'ff', extra = true },
            { encoding = 'base64', value = 'ff' },
        }) do
            assert.are.same(value, Binary.decode(value))
        end
    end)
end)
