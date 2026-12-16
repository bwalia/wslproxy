-- Tests for api/ai_analyze.lua: the SigV4 signer (AWS's published
-- "post-vanilla" vector) and which log lines go to the model.
--
--   resty test/ai/test_ai_analyze.lua

package.path = "api/?.lua;api/?/init.lua;" .. package.path
local A = require("ai_analyze")

local failures = 0
local function eq(got, want, msg)
    if got ~= want then
        failures = failures + 1
        io.stderr:write("FAIL: " .. msg .. "\n  want " .. tostring(want) .. "\n  got  " .. tostring(got) .. "\n")
    end
end

-- SigV4: AWS test suite post-vanilla (POST /, no body, host + x-amz-date).
local h = A.sigv4({
    method = "POST", host = "example.amazonaws.com", path = "/", body = "",
    region = "us-east-1", service = "service",
    access_key = "AKIDEXAMPLE", secret_key = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY",
    amz_date = "20150830T123600Z",
})
eq(h.authorization,
    "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, "
    .. "SignedHeaders=host;x-amz-date, "
    .. "Signature=5da7c1a2acd57cee7505fc6676e4e544621c30862966e37dddb68e92efbe5d6b",
    "sigv4 post-vanilla")

-- The Bedrock shape: extra headers, a body and a session token are all signed.
h = A.sigv4({
    method = "POST", host = "bedrock-mantle.eu-west-2.api.aws", path = "/anthropic/v1/messages",
    body = '{"model":"x"}', region = "eu-west-2", service = "bedrock-mantle",
    access_key = "AKIDEXAMPLE", secret_key = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY",
    session_token = "TOKEN", amz_date = "20261216T120000Z",
    headers = { ["Content-Type"] = "application/json", ["anthropic-version"] = "2026-10-21" },
})
eq(h.authorization:match("SignedHeaders=([^,]+)"),
    "anthropic-version;content-type;host;x-amz-date;x-amz-security-token", "sigv4 signed headers")
eq(h["x-amz-security-token"], "TOKEN", "sigv4 sends the session token")
eq(h["content-type"], "application/json", "sigv4 keeps the caller's headers")

-- Error log: warn and worse only, filtered by domain, oldest first, capped.
local error_log = {
    "2026/12/16 10:00:00 [notice] 1#0: signal process started",
    "2026/12/16 10:00:01 [error] 1#0: *1 connect() failed, server: a.example.com, host: \"a.example.com\"",
    "2026/12/16 10:00:02 [warn] 1#0: *2 upstream timed out, host: \"b.example.com\"",
    "2026/12/16 10:00:03 [error] 1#0: *3 no live upstreams, host: \"A.example.com\"",
    "stack traceback:",
    "",
}
local out = A.filter_lines(error_log, "error", nil, 10)
eq(#out, 3, "error log keeps warn+ lines only")
eq(out[1]:match("%*%d"), "*1", "lines come oldest first")

out = A.filter_lines(error_log, "error", "a.example.com", 10)
eq(#out, 2, "domain filter is case-insensitive")

out = A.filter_lines(error_log, "error", nil, 1)
eq(#out, 1, "cap keeps the newest lines")
eq(out[1]:match("%*%d"), "*3", "cap keeps the newest lines")

-- Access log: every line counts; the domain is matched anywhere in the line.
local access_log = {
    '1.2.3.4 - - [16/Dec/2026:10:00:00 +0000] "GET / HTTP/1.1" 200 5 "-" "curl" 0.001 a.example.com',
    '1.2.3.4 - - [16/Dec/2026:10:00:01 +0000] "GET /x HTTP/1.1" 502 5 "-" "curl" 0.010 b.example.com',
}
eq(#A.filter_lines(access_log, "access", nil, 10), 2, "access log keeps every line")
eq(#A.filter_lines(access_log, "access", "b.example.com", 10), 1, "access log domain filter")

-- Long lines are clipped.
out = A.filter_lines({ string.rep("x", 5000) }, "access", nil, 10)
eq(#out[1] < 1100, true, "long lines are clipped")

-- Config comes from env_vars, then the process environment, then defaults.
local function with(vars) return { env_vars = vars } end
local KEYS = { BEDROCK_REGION = "eu-west-2", BEDROCK_ACCESS_KEY_ID = "AKID", BEDROCK_SECRET_ACCESS_KEY = "SECRET" }
local function keys(extra)
    local t = {}
    for k, v in pairs(KEYS) do t[k] = v end
    for k, v in pairs(extra or {}) do t[k] = v end
    return with(t)
end

eq(A.config({}), nil, "no env_vars at all")
eq(A.config(with({ BEDROCK_REGION = "eu-west-2" })), nil, "region without credentials")
eq(A.config(with({ BEDROCK_REGION = "evil.com/x", BEDROCK_API_KEY = "k" })), nil, "region must be a region")
eq(A.config(keys({ BEDROCK_SECRET_ACCESS_KEY = "  " })), nil, "blank secret counts as unset")

local cfg = A.config(keys())
eq(cfg and cfg.host, "bedrock-mantle.eu-west-2.api.aws", "default host")
eq(cfg and cfg.model, "anthropic.claude-opus-5-5", "default model")
eq(cfg and cfg.effort, "medium", "default effort")
eq(cfg and cfg.max_tokens, 16000, "default max_tokens")
eq(cfg and cfg.anthropic_version, "2026-10-21", "default anthropic-version")
eq(cfg and cfg.api_key, nil, "no api key with IAM keys")

-- Switching model is configuration only.
cfg = A.config(keys({ BEDROCK_MODEL = " anthropic.claude-haiku-4-5 ", BEDROCK_EFFORT = "none",
    BEDROCK_MAX_TOKENS = 8000, BEDROCK_ANTHROPIC_VERSION = "2023-06-01" }))
eq(cfg and cfg.model, "anthropic.claude-haiku-4-5", "model from env_vars, trimmed")
eq(cfg and cfg.effort, nil, "effort none leaves effort out")
eq(cfg and cfg.max_tokens, 8000, "numeric max_tokens")
eq(cfg and cfg.anthropic_version, "2023-06-01", "anthropic-version override")
eq(A.config(keys({ BEDROCK_MAX_TOKENS = "lots" })), nil, "max_tokens must be a number")
eq(A.config(keys({ BEDROCK_MAX_TOKENS = "100" })), nil, "max_tokens at least 1024")
eq(A.config(keys({ BEDROCK_EFFORT = "very high" })), nil, "effort must be a word")
eq(A.config(keys({ BEDROCK_MODEL = "a b" })), nil, "model without spaces")

cfg = A.config(with({ BEDROCK_REGION = "us-east-1", BEDROCK_API_KEY = "bearer" }))
eq(cfg and cfg.api_key, "bearer", "api key alone is enough")

-- The process environment fills in what env_vars leaves out.
local real_getenv = os.getenv
os.getenv = function(name)
    return ({ BEDROCK_REGION = "eu-central-1", BEDROCK_API_KEY = "from-env", BEDROCK_MODEL = "anthropic.claude-sonnet-5-5" })[name]
end
cfg = A.config(with({ BEDROCK_MODEL = "anthropic.claude-opus-5" }))
os.getenv = real_getenv
eq(cfg and cfg.region, "eu-central-1", "region from the process environment")
eq(cfg and cfg.api_key, "from-env", "api key from the process environment")
eq(cfg and cfg.model, "anthropic.claude-opus-5", "env_vars wins over the process environment")

-- The model's answer is normalised to what the UI renders.
local r = A.parse_answer('{"analysis":"ok","severity":"high","root_causes":["a"],"recommendations":["b"],"related_patterns":[]}')
eq(r and r.severity, "high", "plain JSON answer")
eq(r and r.root_causes[1], "a", "plain JSON lists")
r = A.parse_answer('Here you go:\n```json\n{"analysis":"fenced","severity":"urgent","root_causes":"not a list"}\n```')
eq(r and r.analysis, "fenced", "JSON inside prose or fences")
eq(r and r.severity, "medium", "unknown severity becomes medium")
eq(r and #r.root_causes, 0, "a non-list becomes an empty list")
eq(type(r and r.recommendations), "table", "missing lists become empty lists")
eq(A.parse_answer('{"severity":"low"}'), nil, "an answer needs an analysis")
eq(A.parse_answer("no json here"), nil, "no JSON at all")

if failures > 0 then
    io.stderr:write(failures .. " failure(s)\n")
    os.exit(1)
end
print("ok")
