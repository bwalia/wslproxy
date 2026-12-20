-- config_write_lock.lua — make an instance's server/rule config read-only
-- except to the git → CP sync.
--
-- wslproxy `main` is the source of truth for servers and rules. The sync
-- (.github/workflows/git-to-cp-sync.yml, cmd/git-to-cp) pushes main to
-- cp.pop0.uk, and the CP publishes to every POP. A change made in the CP
-- admin UI would be overwritten by the next sync, or worse, published to the
-- POPs before anyone reviewed it, so with the lock on the CP refuses config
-- writes that don't carry the sync token.
--
-- Settings (settings.json `env_vars` first, then the process environment):
--   CONFIG_WRITE_LOCK  "true" turns the lock on. Off (or unset) = no change.
--   CONFIG_SYNC_TOKEN  shared secret; the sync sends it as X-WSL-Config-Sync.
--                      With the lock on and no token set, every config write
--                      is refused (fails closed).
--
-- Reads (GET), login, DNS provisioning, POPs, cache clears and Varnish purges
-- are never locked: only requests that rewrite a server or rule record.

local _M = {}

local cjson = Cjson or require("cjson")
local bit = bit or require("bit")

_M.HEADER = "X-WSL-Config-Sync"

-- Path patterns (relative to /api/, Lua patterns) whose writes change the
-- config git owns. Anchored at the start; a resource matches its sub-paths
-- (servers, servers/<id>, …).
local LOCKED = {
    "^servers$", "^servers/",
    "^rules$", "^rules/",
    "^waf_policies$", "^waf_policies/",
    "^waf_rules$", "^waf_rules/",          -- includes waf_rules/apply, /seed
    "^secrets$", "^secrets/",
    "^upstreams$", "^upstreams/",
    "^access_profiles$", "^access_profiles/",
    "^projects/import$",
    "^push%-data$",
    "^delete/all$",
    "^versions/.+/rollback/%d+$",          -- restores an old record version
    "^versions/.+/initialize$",
    "^change%-requests/CR%-[^/]+/approve$", -- approval applies the change
    "^traffic/backends/",                   -- weights/promote/rollback edit rules
    "^cache/config",                        -- per-server cache settings
    "^varnish/config",
    "^varnish/snippets",
}

local WRITE_METHODS = { POST = true, PUT = true, PATCH = true, DELETE = true }

local function trimmed(v)
    if type(v) ~= "string" then return nil end
    v = v:match("^%s*(.-)%s*$")
    return v ~= "" and v or nil
end

local function env(settings, name)
    local vars = type(settings) == "table" and type(settings.env_vars) == "table"
        and settings.env_vars or {}
    return trimmed(vars[name]) or trimmed(os.getenv(name))
end

-- Constant-time for equal lengths, so the token can't be recovered byte by
-- byte from response timing. (Its length is not a secret.)
local function same(a, b)
    if type(a) ~= "string" or type(b) ~= "string" or #a ~= #b then
        return false
    end
    local diff = 0
    for i = 1, #a do
        diff = bit.bor(diff, bit.bxor(a:byte(i), b:byte(i)))
    end
    return diff == 0
end

function _M.enabled(settings)
    local v = env(settings, "CONFIG_WRITE_LOCK")
    return v ~= nil and (v:lower() == "true" or v == "1")
end

function _M.is_locked_path(path)
    if type(path) ~= "string" then return false end
    path = path:gsub("^/+", ""):gsub("%?.*$", "")
    for _, pat in ipairs(LOCKED) do
        if path:find(pat) then return true end
    end
    return false
end

--- Decide whether a request is refused.
--- @return nil when allowed, or a message string when refused.
function _M.check(settings, method, path, header_value)
    if not WRITE_METHODS[method or ""] then return nil end
    if not _M.enabled(settings) then return nil end
    if not _M.is_locked_path(path) then return nil end
    local token = env(settings, "CONFIG_SYNC_TOKEN")
    if token and same(trimmed(header_value), token) then return nil end
    if not token then
        return "Config writes are locked on this instance and CONFIG_SYNC_TOKEN is not set, "
            .. "so nothing can write servers or rules here. Change them in git "
            .. "(bwalia/wslproxy main) instead."
    end
    return "Servers and rules on this instance are managed in git: open a pull "
        .. "request against bwalia/wslproxy main. The git → CP sync applies it here "
        .. "and publishes it to every POP."
end

--- Refuse the current request with 423 Locked when check() says so.
function _M.enforce(settings)
    local path = ngx.var.uri:match("^/api/(.*)$") or ""
    local msg = _M.check(settings, ngx.req.get_method(), path,
        ngx.req.get_headers()[_M.HEADER])
    if not msg then return end
    ngx.log(ngx.WARN, "config_write_lock: refused ", ngx.req.get_method(), " /api/", path)
    ngx.status = 423
    ngx.header["Content-Type"] = "application/json"
    ngx.say(cjson.encode({ status = 423, error = "config_locked", message = msg }))
    ngx.exit(423)
end

return _M
