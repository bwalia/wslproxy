-- Contract tests for the cache's Content-Encoding handling (api/cache_handler.lua,
-- "Content-Encoding variants"): a body cached compressed for one client must never
-- reach a client that didn't ask for that coding, each encoding variant has its
-- own cache key, and responses say `Vary: Accept-Encoding`.
-- Run: luajit test/rules/test_cache_encoding_variants.lua

package.path = "api/?.lua;api/?/init.lua;" .. package.path
rawset(_G, "ngx", rawget(_G, "ngx") or { shared = {}, log = function() end, ERR = 1, WARN = 2 })
package.preload["cjson"] = package.preload["cjson"] or function() return {} end

local C = require("cache_handler")
local failures = 0
local function eq(got, want, msg)
    if got ~= want then
        failures = failures + 1
        io.stderr:write("FAIL: " .. msg .. ": got " .. tostring(got) .. ", want " .. tostring(want) .. "\n")
    end
end

-- Which variant a request belongs to
eq(C.encoding_variant(nil), "identity", "no Accept-Encoding is identity")
eq(C.encoding_variant(""), "identity", "empty Accept-Encoding is identity")
eq(C.encoding_variant("identity"), "identity", "identity only")
eq(C.encoding_variant("gzip"), "gzip", "gzip")
eq(C.encoding_variant("gzip, deflate, br, zstd"), "br,deflate,gzip,zstd", "Chrome's list, in a fixed order")
eq(C.encoding_variant("br, gzip, deflate"), C.encoding_variant("deflate, gzip, br"), "order doesn't split the cache")
eq(C.encoding_variant("GZIP"), "gzip", "case-insensitive")
eq(C.encoding_variant("gzip;q=0"), "identity", "q=0 refuses gzip")
eq(C.encoding_variant("gzip;q=0.5, br;q=0"), "gzip", "q>0 accepts, q=0 refuses")
eq(C.encoding_variant("*"), "br,deflate,gzip,zstd", "* accepts every known coding")
eq(C.encoding_variant("*, gzip;q=0"), "br,deflate,zstd", "* except a refused coding")
eq(C.encoding_variant("*;q=0"), "identity", "*;q=0 is identity only")
eq(C.encoding_variant("compress, x-made-up"), "identity", "unknown codings are ignored")
eq(C.encoding_variant({ "gzip", "br" }), "br,gzip", "repeated header lines")

-- Key suffix: identity keeps the plain key; compressed variants get their own
eq(C.variant_key_suffix(nil), "", "identity key unchanged")
eq(C.variant_key_suffix("gzip, br"), "#ae=br,gzip", "compressed variant suffix")

-- May a cached body go to this client?
eq(C.encoding_acceptable(nil, nil), true, "uncompressed body to anyone")
eq(C.encoding_acceptable("identity", nil), true, "identity body to anyone")
eq(C.encoding_acceptable("gzip", nil), false, "gzip body never to a client that sent no Accept-Encoding")
eq(C.encoding_acceptable("gzip", ""), false, "gzip body never to an empty Accept-Encoding")
eq(C.encoding_acceptable("gzip", "gzip, deflate"), true, "gzip body to a gzip client")
eq(C.encoding_acceptable("br", "gzip"), false, "br body never to a gzip-only client")
eq(C.encoding_acceptable("GZIP ", "gzip"), true, "Content-Encoding is case and space tolerant")
eq(C.encoding_acceptable("gzip", "gzip;q=0"), false, "q=0 refuses")
eq(C.encoding_acceptable({ "gzip" }, "gzip"), true, "table Content-Encoding")

-- Vary
eq(C.vary_with_accept_encoding(nil), "Accept-Encoding", "Vary added when missing")
eq(C.vary_with_accept_encoding(""), "Accept-Encoding", "empty Vary")
eq(C.vary_with_accept_encoding("RSC, Next-Router-State-Tree"), "RSC, Next-Router-State-Tree, Accept-Encoding",
    "Accept-Encoding appended")
eq(C.vary_with_accept_encoding("accept-encoding"), "accept-encoding", "not added twice")
eq(C.vary_with_accept_encoding("*"), "*", "Vary * left alone")
eq(C.vary_with_accept_encoding({ "Origin", "Accept" }), "Origin, Accept, Accept-Encoding", "table Vary")

if failures > 0 then
    io.stderr:write(failures .. " failure(s)\n")
    os.exit(1)
end
print("ok: cache_handler Content-Encoding variants")
