#!/usr/bin/env bash
# Failover of non-idempotent requests, with the edge template's own balancer.
#
#   test/edge_proxy/send_once.sh
#
# OpenResty runs the balancer_by_lua_block and proxy_next_upstream line copied
# from nginx.conf.j2, and an access phase that does what gateway_resp.lua does for
# a two-backend failover rule. Both backends answer 502 and count what they get.
# Checks:
#   - by default a POST is sent to both backends (docker pushes fail over)
#   - with "retry_non_idempotent": false a POST or PATCH reaches one backend only,
#     and the client gets that backend's own answer; GET and PUT still fail over
#   - with the first backend down, such a POST fails instead of failing over
# Needs docker and curl; pulls prod's openresty/openresty:<version>-alpine if missing.
set -euo pipefail
# Prod's OpenResty (infra/ansible/roles/wslproxy/defaults/main.yml openresty_expected_version):
# nginx's resend rules differ between versions.
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
IMAGE="openresty/openresty:$(sed -nE 's/^openresty_expected_version: "?([0-9.]+)"?.*/\1/p' "$ROOT/infra/ansible/roles/wslproxy/defaults/main.yml")-alpine"
[ "$IMAGE" != "openresty/openresty:-alpine" ] || { echo "FAIL: openresty_expected_version not found"; exit 1; }
TEMPLATE="$ROOT/infra/ansible/roles/wslproxy/templates/nginx.conf.j2"
P="wslp-send-once-$$"; NET="$P"
W="$(mktemp -d)"
cleanup() { docker rm -f "$P-a" "$P-b" "$P-edge" >/dev/null 2>&1 || true; docker network rm "$NET" >/dev/null 2>&1 || true; rm -rf "$W"; }
trap cleanup EXIT

# The template's balancer (first block) and failover directive, verbatim.
BALANCER="$(awk '/^    balancer_by_lua_block \{$/ {on=1} on {print} on && /^    }$/ {exit}' "$TEMPLATE")"
NEXT="$(grep -m1 -E '^\s*proxy_next_upstream ' "$TEMPLATE" | sed 's/^ *//')"
[ -n "$BALANCER" ] && [ -n "$NEXT" ] || { echo "FAIL: balancer or proxy_next_upstream not found in $TEMPLATE"; exit 1; }
[ "$(grep -E '^\s*proxy_next_upstream ' "$TEMPLATE" | sed 's/^ *//' | sort -u | wc -l)" -eq 1 ] ||
  { echo "FAIL: the template's proxy_next_upstream lines differ; test each"; exit 1; }
# The access phase below copies gateway_resp.lua: it must still set the retry
# cache only behind may_resend.
[ "$(grep -c '_router_response_cache = ' "$ROOT/api/gateway_resp.lua")" = 1 ] &&
  grep -B3 '_router_response_cache = ' "$ROOT/api/gateway_resp.lua" | grep -q 'may_resend(proxyServer' ||
  { echo "FAIL: gateway_resp.lua sets _router_response_cache outside may_resend"; exit 1; }

cat > "$W/up.conf" <<'CONF'
worker_processes 1;
events { worker_connections 64; }
http {
  lua_shared_dict hits 1m;
  server {
    listen 80;
    location = /hits { content_by_lua_block { local h = ngx.shared.hits
      ngx.print((h:get("POST") or 0) .. " " .. (h:get("PATCH") or 0) .. " " .. (h:get("PUT") or 0) .. " " .. (h:get("GET") or 0)) } }
    location = /reset { content_by_lua_block { ngx.shared.hits:flush_all(); ngx.print("ok") } }
    location / { content_by_lua_block {
      ngx.req.read_body()
      ngx.shared.hits:incr(ngx.req.get_method(), 1, 0)
      ngx.status = 502
      ngx.print("answer from " .. ngx.var.server_addr) } }
  }
}
CONF

docker network create "$NET" >/dev/null
for b in a b; do
  docker run -d --name "$P-$b" --network "$NET" -v "$W/up.conf:/usr/local/openresty/nginx/conf/nginx.conf:ro" \
    "$IMAGE" >/dev/null
done
ip() { docker inspect -f "{{(index .NetworkSettings.Networks \"$NET\").IPAddress}}" "$1"; }
A="$(ip "$P-a")"; B="$(ip "$P-b")"

cat > "$W/edge.conf" <<CONF
worker_processes 1;
events { worker_connections 64; }
http {
  lua_package_path "/usr/local/openresty/nginx/html/api/?.lua;;";
  lua_shared_dict router_state 1m;
  upstream global_backend {
    server 0.0.0.1:1000;
$BALANCER
    keepalive 10;
  }
  server {
    listen 80;
    location / {
      set \$proxy_host "";
      set \$proxy_port "";
      set \$proxy_host_override "edge.test";
      access_by_lua_block {
        -- gateway_resp.lua for a failover rule with two backends.
        local TR = require("traffic_router")
        local response = { rule_id = "send-once", routing = { mode = "failover" }, backends = {
          { address = "http://$A:80", label = "a", weight = 2 },
          { address = "http://$B:80", label = "b", weight = 1 } } }
        local server = {}
        if ngx.var.arg_send_once == "1" then server.retry_non_idempotent = false end
        local ctx = { remote_addr = ngx.var.remote_addr, headers = ngx.req.get_headers() }
        local backend = TR.select_backend(response, ctx)
        ngx.ctx._selected_backend_address = backend.address
        if TR.may_resend(server, ngx.req.get_method()) then
          ngx.ctx._router_response_cache = response
          ngx.ctx._router_ctx_cache = ctx
        end
        TR.resolve_backends(response)
        ngx.var.proxy_host, ngx.var.proxy_port = TR.peer_for(backend.address)
      }
      $NEXT
      proxy_connect_timeout 2s;
      proxy_http_version 1.1;
      proxy_set_header Host \$proxy_host_override;
      proxy_set_header Connection "";
      proxy_pass http://global_backend;
    }
  }
}
CONF

docker run -d --name "$P-edge" --network "$NET" -p 127.0.0.1::80 \
  -v "$W/edge.conf:/usr/local/openresty/nginx/conf/nginx.conf:ro" \
  -v "$ROOT/api:/usr/local/openresty/nginx/html/api:ro" "$IMAGE" >/dev/null
EDGE="http://127.0.0.1:$(docker port "$P-edge" 80/tcp | head -1 | sed 's/.*://')"
for _ in $(seq 1 30); do [ "$(curl -s -o /dev/null -w '%{http_code}' "$EDGE/" 2>/dev/null)" = 502 ] && break; sleep 1; done

fails=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (got '$2', want '$3')"; fails=$((fails+1)); fi; }
# hits <container>: "POST PATCH PUT GET" counts, read from inside the network.
hits() { docker exec "$P-edge" sh -c "wget -q -O - http://$1/hits"; }
reset() { for x in "$A" "$B"; do docker exec "$P-edge" sh -c "wget -q -O /dev/null http://$x/reset"; done; }
req() { curl -s -o "$W/body" -w '%{http_code}' -X "$1" --data 'lead' "$EDGE/form${2:-}"; }

echo "== default: a POST fails over (both backends get it)"
reset; check "status" "$(req POST)" "502"
check "first backend got the POST" "$(hits "$A")" "1 0 0 0"
check "second backend got it too" "$(hits "$B")" "1 0 0 0"

echo "== retry_non_idempotent false: POST and PATCH are sent once"
reset; check "POST status" "$(req POST '?send_once=1')" "502"
check "the client gets the backend's own answer" "$(cat "$W/body")" "answer from $A"
check "first backend got the POST" "$(hits "$A")" "1 0 0 0"
check "second backend never saw it" "$(hits "$B")" "0 0 0 0"
reset; req PATCH '?send_once=1' >/dev/null
check "PATCH: one backend only" "$(hits "$A") / $(hits "$B")" "0 1 0 0 / 0 0 0 0"

echo "== retry_non_idempotent false: GET and PUT still fail over"
reset; req GET '?send_once=1' >/dev/null; req PUT '?send_once=1' >/dev/null
check "both backends got the GET and the PUT" "$(hits "$A") / $(hits "$B")" "0 0 1 1 / 0 0 1 1"

echo "== first backend down"
reset; docker stop "$P-a" >/dev/null
# 502 if refused, 504 if the address no longer answers: either way, not failed over.
r="$(req POST '?send_once=1')"; [ "$r" = 504 ] && r=502
check "send-once POST fails, not failed over" "$r" "502"
check "second backend never saw it" "$(hits "$B")" "0 0 0 0"
req GET '?send_once=1' >/dev/null; req POST >/dev/null
check "GET, and a default POST, fail over" "$(hits "$B")" "1 0 0 1"

[ "$fails" = 0 ] && echo "send_once: all checks passed" || { echo "send_once: $fails check(s) failed"; exit 1; }
