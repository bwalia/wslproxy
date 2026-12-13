-- Tests the wslproxy renewal scheduler in api/resty/auto-ssl/jobs/renewal.lua:
-- renewal passes keep their daily rhythm however often nginx reloads.
-- Run: luajit test/rules/test_auto_ssl_renewal_schedule.lua (no OpenResty needed)

package.path = "api/?.lua;api/?/init.lua;" .. package.path

local failures = 0
local function check(ok, msg)
    if not ok then
        failures = failures + 1
        io.stderr:write("FAIL: " .. msg .. "\n")
    end
end

-- Fake clock, shared dict (survives reloads, like lua_shared_dict) and timers.
local now = 0
local shared = {}
local dict = {
    get = function(_, k) return shared[k] end,
    set = function(_, k, v) shared[k] = v; return true end,
    add = function(_, k, v) if shared[k] ~= nil then return false, "exists" end; shared[k] = v; return true end,
}
local timers = {}
local logs = {}
_G.ngx = {
    now = function() return now end,
    log = function(_, ...) logs[#logs + 1] = table.concat({ ... }) end,
    shared = { auto_ssl = dict },
    timer = { every = function(every, fn, arg)
        timers[#timers + 1] = { every = every, fn = fn, arg = arg, next = now + every }
        return true
    end },
    ERR = 1, NOTICE = 2, WARN = 3,
}

local held = {}
package.loaded["resty.lock"] = { new = function()
    return {
        lock = function(_, k) if held[k] then return nil, "timeout" end; held[k] = true; return 0 end,
        unlock = function(_) held = {}; return true end,
    }
end }
for _, m in ipairs({ "resty.auto-ssl.utils.parse_openssl_time", "shell-games",
                     "resty.auto-ssl.utils.shuffle_table", "resty.auto-ssl.ssl_providers.lets_encrypt" }) do
    package.loaded[m] = (m:find("shuffle") and function() end) or {}
end

local renewal = require "resty.auto-ssl.jobs.renewal"

-- auto_ssl instance whose storage counts the passes (renew_all_domains calls
-- all_cert_domains once per pass). fail_next makes one pass die half-way.
local passes, fail_next = {}, false
local instance = {
    get = function(_, k) if k == "renew_check_interval" then return 86400 end end,
    storage = { all_cert_domains = function()
        if fail_next then fail_next = false; error("worker killed mid-pass") end
        passes[#passes + 1] = now
        return {}
    end },
}

local WORKERS = 4
local function start_workers()
    timers = {}
    for _ = 1, WORKERS do renewal.spawn(instance) end
end
-- Run the clock forward to `until_t`, reloading every `reload_every` seconds.
local function run(until_t, reload_every)
    local next_reload = reload_every and (now + reload_every)
    while now < until_t do
        now = now + 1
        for _, t in ipairs(timers) do
            if now >= t.next then
                t.next = now + t.every
                t.fn(false, t.arg)
            end
        end
        if next_reload and now >= next_reload then
            start_workers() -- old workers' timers are gone, shared memory stays
            next_reload = now + reload_every
        end
    end
end

-- 1. Pure due() rules.
check(renewal.due(1000, 86400, nil, nil), "due on a fresh start")
check(not renewal.due(1000, 86400, 900, 950), "not due within the interval")
check(renewal.due(90000, 86400, 900, 950), "due once the interval has passed")
check(not renewal.due(2000, 86400, 1500, nil), "not due while a pass started <1h ago is unfinished")
check(renewal.due(5200, 86400, 1500, nil), "due 1h after an unfinished pass")

-- 2. Polls every 5 minutes, first pass within 5 minutes of a fresh start.
start_workers()
check(timers[1].every == 300, "polls every 300 s")
run(300)
check(#passes == 1 and passes[1] <= 300, "first pass within 5 min of start")

-- 3. Reloads every 15 minutes for 5 days: one pass a day, never more.
run(5 * 86400 + 600, 900)
check(#passes == 6, "5 days of 15-min reloads give 1 + 5 passes, got " .. #passes)
for i = 2, #passes do
    local gap = passes[i] - passes[i - 1]
    check(gap >= 86400 and gap <= 86400 + 300, "daily gap, got " .. gap)
end

-- 4. A pass cut off half-way is retried an hour later, not sooner.
local last = passes[#passes]
fail_next = true
run(last + 86400 + 300)          -- the due pass starts and dies
local died_at = now
check(#passes == 6, "the failed pass is not counted")
run(died_at + 3000)
check(#passes == 6, "no retry within the hour")
run(died_at + 3600 + 600)
check(#passes == 7, "retried after an hour")

-- 5. Only one worker runs a pass even though all four poll.
check(#passes == 7, "one pass per due time")

if failures > 0 then
    io.stderr:write(failures .. " failure(s)\n")
    os.exit(1)
end
print("auto-ssl renewal schedule: all tests passed")
