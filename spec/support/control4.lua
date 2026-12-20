local Harness = require('driverforge.harness')

local control4 = {}

function control4.mock(harness, method, fn)
    if harness.options.methods then harness.options.methods[method] = true end
    harness:Mock('C4:' .. method, function(_, driver, ...)
        return fn(driver:Global('C4'), ...)
    end)
end

function control4.load(overrides)
    local harness = Harness.new({ extension = false, osVersion = '4.3.2', methods = overrides and {} })
    local driver = harness:Load({ driver = 'spec/support/control4_fixture.lua', fileName = 'driver.c4z' })
    for method, fn in pairs(overrides or {}) do control4.mock(harness, method, fn) end
    return driver:Global('C4'), harness, driver
end

return control4
