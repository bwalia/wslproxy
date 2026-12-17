#!/usr/bin/env bash
# The IP2Location DB must survive a release. Runs the real pieces (the block in
# cdn-dependencies.sh.j2, the refresh script, the rsync excludes) in a temp
# dir with stand-ins for the download and chown.
set -euo pipefail
cd "$(dirname "$0")/../.."
ROLE=infra/ansible/roles/wslproxy
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
DB="$T/openresty/nginx/IP2LOCATION-LITE-DB11.IPV6.BIN"
LINK="$T/tmp/IP2LOCATION-LITE-DB11.IPV6.BIN"
mkdir -p "$T/bin" "$T/tmp" "$T/openresty/nginx"

# wget/curl stand-in: copies $FAKE_SRC to the output path, or fails.
cat > "$T/bin/wget" <<'S'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in -O|-o) out="$2"; shift ;; esac; shift; done
: > "$out"
[ -n "${FAKE_SRC:-}" ] || exit 4
cat "$FAKE_SRC" > "$out"
S
cp "$T/bin/wget" "$T/bin/curl"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/chown"; cp "$T/bin/chown" "$T/bin/logger"
chmod +x "$T"/bin/*
export PATH="$T/bin:$PATH"

render() { sed -e "s#{{ ip2location_db_path }}#$DB#g" -e "s#{{ ip2location_download_url }}#http://db.invalid/x#g" -e "s#/tmp/IP2LOCATION#$T/tmp/IP2LOCATION#g"; }
sed -n '/^# BEGIN ip2location/,/^# END ip2location/p' "$ROLE/templates/cdn-dependencies.sh.j2" | render > "$T/install.sh"
render < "$ROLE/templates/wslproxy-ip2location-refresh.sh.j2" > "$T/refresh.sh"
[ -s "$T/install.sh" ] || { echo "FAIL: install block not found"; exit 1; }

big() { head -c 11000000 /dev/zero > "$T/$1"; echo "$1" >> "$T/$1"; }
big v1; big v2; big v3; echo '<Error/>' > "$T/errorpage"
check() { if cmp -s "$2" "$3"; then echo "ok: $1"; else echo "FAIL: $1"; exit 1; fi; }
no_tmp() { if ls "$DB".tmp.* >/dev/null 2>&1; then echo "FAIL: temp file left behind"; exit 1; fi; }

FAKE_SRC="$T/v1" bash "$T/install.sh" >/dev/null
check "first install" "$DB" "$T/v1"; check "/tmp path resolves to the DB" "$LINK" "$T/v1"
FAKE_SRC="$T/v2" bash "$T/install.sh" >/dev/null
check "second release, /tmp symlink already there" "$DB" "$T/v2"
FAKE_SRC='' bash "$T/install.sh" >/dev/null
check "failed download keeps the DB" "$DB" "$T/v2"
FAKE_SRC="$T/errorpage" bash "$T/install.sh" >/dev/null
check "error page is not installed" "$DB" "$T/v2"
FAKE_SRC="$T/v3" bash "$T/refresh.sh" >/dev/null
check "monthly refresh replaces the DB" "$DB" "$T/v3"
if FAKE_SRC="$T/errorpage" bash "$T/refresh.sh" >/dev/null; then echo "FAIL: refresh accepted an error page"; exit 1; fi
check "refresh keeps the DB on a bad download" "$DB" "$T/v3"
no_tmp

# Both rsync --delete calls (local and remote) must protect the DB.
F="$ROLE/tasks/openresty_prebuilt.yml"
[ "$(grep -cE -- 'rsync -az? --delete' "$F")" = "$(grep -c -- "--exclude='/nginx/IP2LOCATION-\*.BIN'" "$F")" ] \
  || { echo "FAIL: an rsync --delete does not exclude the DB"; exit 1; }
EXCLUDES=(); while IFS= read -r e; do EXCLUDES+=("--exclude=$e"); done < <(sed -n "s/.*--exclude='\([^']*\)'.*/\1/p" "$F" | sort -u)
mkdir -p "$T/staging/nginx/sbin"; touch "$T/staging/nginx/sbin/nginx" "$T/openresty/nginx/stale"
rsync -a --delete "${EXCLUDES[@]}" "$T/staging/" "$T/openresty/"
[ ! -e "$T/openresty/nginx/stale" ] || { echo "FAIL: rsync --delete did not run"; exit 1; }
check "OpenResty rsync --delete keeps the DB" "$DB" "$T/v3"
