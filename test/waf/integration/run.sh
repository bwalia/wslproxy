#!/usr/bin/env bash
# WAF integration harness: the repo's api/waf_*.lua and
# data/waf_{policies,rules}/prod in a real OpenResty (Docker), with the live
# attack matrix (examples/wslproxy-waf-demo/test_waf_live.py) fired at it.
#
#   test/waf/integration/run.sh            # run the matrix, then stop
#   test/waf/integration/run.sh --keep     # leave OpenResty running on :8081/:8082
#
# OPENRESTY_IMAGE overrides the image. Exit status is the matrix's, or 1 if
# the error log has Lua errors.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
IMAGE=${OPENRESTY_IMAGE:-openresty/openresty:1.27.1.2-alpine}
NAME=wslproxy-waf-it-$$
KEEP=${1:-}

cleanup() {
    [ "$KEEP" = "--keep" ] && return
    docker rm -f "$NAME" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker run -d --name "$NAME" \
    -p 127.0.0.1:8081:8081 -p 127.0.0.1:8082:8082 \
    -e NGINX_CONFIG_DIR=/wsl/ \
    -v "$ROOT/api:/api:ro" \
    -v "$ROOT/data/waf_policies:/wsl/data/waf_policies:ro" \
    -v "$ROOT/data/waf_rules:/wsl/data/waf_rules:ro" \
    -v "$ROOT/test/waf/integration/nginx.conf:/harness/nginx.conf:ro" \
    --entrypoint sh "$IMAGE" -c \
    'mkdir -p /tmp/it/logs /tmp/it/body /tmp/it/proxy && exec openresty -p /tmp/it -c /harness/nginx.conf -g "daemon off;"' \
    >/dev/null

for _ in $(seq 1 30); do
    curl -sf -o /dev/null http://127.0.0.1:8081/ && curl -sf -o /dev/null http://127.0.0.1:8082/ && break
    sleep 1
done

rc=0
python3 "$ROOT/examples/wslproxy-waf-demo/test_waf_live.py" \
    --secure http://127.0.0.1:8081 --open http://127.0.0.1:8082 -v || rc=$?

echo "--- error.log problems (Lua errors, crit, alert, emerg):"
if docker exec "$NAME" grep -E "attempt to|runtime error|lua entry thread aborted|\[alert\]|\[crit\]|\[emerg\]" /tmp/it/logs/error.log; then
    rc=1
else
    echo "none"
fi
exit $rc
