-- Tests for api/config_write_lock.lua (the CP's git-only config lock).
--   luajit test/config_write_lock/test_config_write_lock.lua
--   (or: resty test/config_write_lock/test_config_write_lock.lua)

package.path = "api/?.lua;" .. package.path
_G.Cjson = _G.Cjson or { encode = function() return "{}" end }

local Lock = require "config_write_lock"

local failures, n = 0, 0
local function check(name, cond)
    n = n + 1
    if not cond then
        failures = failures + 1
        io.stderr:write("FAIL: " .. name .. "\n")
    end
end

local TOKEN = "s3cr3t-token-value"
local on  = { env_vars = { CONFIG_WRITE_LOCK = "true", CONFIG_SYNC_TOKEN = TOKEN } }
local off = { env_vars = {} }
local on_no_token = { env_vars = { CONFIG_WRITE_LOCK = "true" } }

-- Off by default: nothing changes on edges or dev.
check("off: PUT servers allowed", Lock.check(off, "PUT", "servers/host:a", nil) == nil)
check("off: DELETE rules allowed", Lock.check(off, "DELETE", "rules", nil) == nil)
check("'false' is off", not Lock.enabled({ env_vars = { CONFIG_WRITE_LOCK = "false" } }))
check("'1' is on", Lock.enabled({ env_vars = { CONFIG_WRITE_LOCK = "1" } }))

-- On: config writes need the token.
for _, p in ipairs({ "servers", "servers/host:www.example.com", "rules", "rules/abc",
                     "waf_policies/x", "waf_rules/apply", "secrets", "upstreams/u1",
                     "projects/import", "push-data", "delete/all",
                     "versions/servers/prod/host:a/rollback/3",
                     "change-requests/CR-12/approve", "traffic/backends/weights",
                     "cache/config/www.example.com", "varnish/config/a", "varnish/snippets/a/b",
                     "access_profiles/vpn" }) do
    check("on: POST " .. p .. " refused without token", Lock.check(on, "POST", p, nil) ~= nil)
    check("on: POST " .. p .. " allowed with token", Lock.check(on, "POST", p, TOKEN) == nil)
end
check("on: wrong token refused", Lock.check(on, "PUT", "servers/x", "nope") ~= nil)
check("on: token prefix refused", Lock.check(on, "PUT", "servers/x", TOKEN:sub(1, -2)) ~= nil)
check("on: token with whitespace accepted", Lock.check(on, "PUT", "servers/x", " " .. TOKEN .. " ") == nil)
check("on: leading slash + query stripped", Lock.check(on, "PUT", "/servers/x?envprofile=prod", nil) ~= nil)

-- Never locked: reads and operational calls.
check("on: GET servers allowed", Lock.check(on, "GET", "servers", nil) == nil)
for _, p in ipairs({ "user/login", "user/logout", "dns/provision", "pops", "pops/bru1",
                     "cache/clear/www.example.com", "cache/clear-all", "varnish/purge/a",
                     "ai/analyze", "bookmarks", "serversx", "rulesets" }) do
    check("on: POST " .. p .. " not locked", Lock.check(on, "POST", p, nil) == nil)
end

-- Fails closed: lock on, no token configured.
check("on, no token: refused", Lock.check(on_no_token, "PUT", "servers/x", nil) ~= nil)
check("on, no token: empty header refused", Lock.check(on_no_token, "PUT", "servers/x", "") ~= nil)

-- Process environment fallback.
check("env_vars wins over a missing setting", Lock.enabled({}) == (os.getenv("CONFIG_WRITE_LOCK") == "true"))

if failures > 0 then
    io.stderr:write(failures .. " of " .. n .. " checks failed\n")
    os.exit(1)
end
print("config_write_lock: " .. n .. " checks passed")
