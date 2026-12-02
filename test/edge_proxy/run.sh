#!/usr/bin/env bash
# The edge in front of a real origin, in Docker: OpenResty with this checkout's
# api/cache_handler.lua, wired up as the edge template does (rewrite → check_cache,
# header_filter → process_response_headers, body_filter → collect_response_body),
# and the proxy buffer directives copied from the prod template's :443 server.
#
#   test/edge_proxy/run.sh
#
# Checks:
#   - an origin 200 whose headers are 4–15 KB reaches the client as a 200, not a 502
#   - a body cached gzip for a browser is never sent to a client that didn't ask
#     for gzip, each encoding has its own cache entry, and responses carry
#     Vary: Accept-Encoding
# Needs docker and curl; pulls openresty/openresty:alpine if missing. Nothing leaves
# the Docker network except the published localhost port.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HERE="$ROOT/test/edge_proxy"
TEMPLATE="$ROOT/infra/ansible/roles/wslproxy/templates/nginx.conf.j2"
P="wslp-edge-test-$$"; NET="$P"
W="$(mktemp -d)"
cleanup() { docker rm -f "$P-up" "$P-edge" >/dev/null 2>&1 || true; docker network rm "$NET" >/dev/null 2>&1 || true; rm -rf "$W"; }
trap cleanup EXIT

# The buffer directives the prod :443 server block carries (first occurrence of each).
BUF="$(grep -m3 -E '^\s*proxy_(buffer_size|buffers|busy_buffers_size) ' "$TEMPLATE" | sed 's/^ *//' | tr '\n' ' ' || true)"
[ -n "$BUF" ] || echo "NOTE: $TEMPLATE sets no proxy buffer sizes; testing nginx's defaults"

cat > "$W/edge.conf" <<CONF
worker_processes 1;
events { worker_connections 64; }
http {
  lua_package_path "/usr/local/openresty/nginx/html/api/?.lua;;";
  lua_shared_dict wsl_cache 10m;
  lua_shared_dict wsl_cache_keys 1m;
  gzip on;
  server {
    listen 80;
    proxy_buffering off;
    $BUF
    proxy_request_buffering off;
    location / {
      rewrite_by_lua_block {
        local C = require("cache_handler")
        if C.check_cache("example.test", { cache_enabled = true, cached_extensions = { "xml" }, cache_ttl = 300 }) then
          return ngx.exit(ngx.OK)
        end
      }
      header_filter_by_lua_block { require("cache_handler").process_response_headers() }
      body_filter_by_lua_block { if ngx.ctx.should_cache then require("cache_handler").collect_response_body() end }
      proxy_http_version 1.1;
      proxy_set_header Host example.test;
      proxy_pass http://up:80;
    }
  }
}
CONF

docker network create "$NET" >/dev/null
docker run -d --name "$P-up" --network "$NET" --network-alias up \
  -v "$HERE/upstream.conf:/usr/local/openresty/nginx/conf/nginx.conf:ro" openresty/openresty:alpine >/dev/null
docker run -d --name "$P-edge" --network "$NET" -p 127.0.0.1::80 \
  -v "$W/edge.conf:/usr/local/openresty/nginx/conf/nginx.conf:ro" \
  -v "$ROOT/api:/usr/local/openresty/nginx/html/api:ro" openresty/openresty:alpine >/dev/null
EDGE="http://127.0.0.1:$(docker port "$P-edge" 80/tcp | head -1 | sed 's/.*://')"
for _ in $(seq 1 30); do curl -fs -o /dev/null "$EDGE/notes/headers-100.html" 2>/dev/null && break; sleep 1; done
fails=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (got '$2', want '$3')"; fails=$((fails+1)); fi; }
hdr() { tr -d '\r' | awk -v h="$1" -F': ' 'tolower($1)==tolower(h) {print $2; exit}'; }

echo "== response headers above 4 KB"
for n in 3000 4300 8000 15000; do
  check "origin 200 with a ${n} B Link header" "$(curl -s -o /dev/null -w '%{http_code}' "$EDGE/notes/headers-$n.html")" "200"
done

BROWSER='gzip, deflate, br'
echo "== cached compression follows Accept-Encoding"
h="$(curl -s -o /dev/null -D - -H "Accept-Encoding: $BROWSER" "$EDGE/sitemap.xml")"
check "browser: not yet cached" "$(echo "$h" | hdr x-wsl-cache)" "MISS"
check "browser: gzip" "$(echo "$h" | hdr content-encoding)" "gzip"
check "browser: Vary" "$(echo "$h" | hdr vary)" "Accept-Encoding"
h="$(curl -s -o "$W/plain" -D - "$EDGE/sitemap.xml")"
check "no Accept-Encoding: not the browser's gzip copy" "$(echo "$h" | hdr x-wsl-cache)" "MISS"
check "no Accept-Encoding: not gzip" "$(echo "$h" | hdr content-encoding)" ""
check "no Accept-Encoding: plain XML" "$(head -c 5 "$W/plain")" "<?xml"
h="$(curl -s -o "$W/plain2" -D - "$EDGE/sitemap.xml")"
check "no Accept-Encoding again: served from cache" "$(echo "$h" | hdr x-wsl-cache)" "HIT"
check "no Accept-Encoding again: still plain XML" "$(head -c 5 "$W/plain2")" "<?xml"
check "cache HIT carries Vary" "$(echo "$h" | hdr vary)" "Accept-Encoding"
h="$(curl -s -o "$W/gz" -D - -H "Accept-Encoding: $BROWSER" "$EDGE/sitemap.xml")"
check "browser again: served from cache" "$(echo "$h" | hdr x-wsl-cache)" "HIT"
check "browser again: gzip" "$(echo "$h" | hdr content-encoding)" "gzip"
check "browser again: body gunzips to XML" "$(gunzip -c "$W/gz" | head -c 5)" "<?xml"

if [ "$fails" != 0 ]; then
  echo "$fails check(s) failed"; docker logs "$P-edge" 2>&1 | tail -20; exit 1
fi
echo "all checks passed"
