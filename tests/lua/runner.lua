-- Minimal test runner: test files call test(name, fn); run_all() returns a report string whose
-- first line is "PASS <n>" or "FAIL <failed>/<n>".
local runner = { tests = {} }

function test(name, fn)
    runner.tests[#runner.tests + 1] = { name = name, fn = fn }
end

local function fmt(v)
    if type(v) == "string" then return string.format("%q", v) end
    return tostring(v)
end

function eq(actual, expected, what)
    if actual ~= expected then
        error((what and (what .. ": ") or "") .. "expected " .. fmt(expected) .. ", got " .. fmt(actual), 2)
    end
end

function near(actual, expected, tolerance, what)
    if type(actual) ~= "number" or math.abs(actual - expected) > (tolerance or 1e-6) then
        error((what and (what .. ": ") or "") .. "expected ~" .. fmt(expected) .. ", got " .. fmt(actual), 2)
    end
end

function truthy(v, what)
    if not v then error((what or "value") .. " should be truthy, got " .. fmt(v), 2) end
end

function falsy(v, what)
    if v then error((what or "value") .. " should be falsy, got " .. fmt(v), 2) end
end

function run_all()
    local failed, lines = 0, {}
    for _, t in ipairs(runner.tests) do
        local ok, err = xpcall(t.fn, debug.traceback)
        -- a check every test of the file must pass too (fake_ue: nothing freed was touched)
        local after = rawget(_G, "TEST_AFTER_EACH")
        if after then
            local afterOk, afterErr = pcall(after)
            if ok and not afterOk then ok, err = false, tostring(afterErr) end
        end
        if ok then
            lines[#lines + 1] = "  ok   " .. t.name
        else
            failed = failed + 1
            lines[#lines + 1] = "  FAIL " .. t.name .. "\n" .. tostring(err)
        end
    end
    local head = failed == 0 and ("PASS " .. #runner.tests) or ("FAIL " .. failed .. "/" .. #runner.tests)
    return head .. "\n" .. table.concat(lines, "\n")
end

return runner
