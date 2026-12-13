#!/usr/bin/env bash
# Tests wslproxy-cert-sync with a throwaway CA: what it applies, what it
# refuses, that --dry-run writes nothing, that replaced records are backed up
# and that a second run changes nothing. Needs python3 and OpenSSL 3 (on macOS:
# OPENSSL=/opt/homebrew/opt/openssl@3/bin/openssl).
#   infra/edge-sync/test-cert-sync.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
script="$here/wslproxy-cert-sync"
t="$(mktemp -d)"
trap 'rm -rf "$t"' EXIT
mkdir -p "$t/bin" "$t/ca" "$t/store"
ln -s "$(command -v "${OPENSSL:-openssl}")" "$t/bin/openssl"
export PATH="$t/bin:$PATH"
openssl version | grep -q '^OpenSSL 3' || { echo "needs OpenSSL 3 (set OPENSSL=)"; exit 2; }

cd "$t/ca"
ec=(-newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes)
openssl req -x509 "${ec[@]}" -keyout ca.key -out ca.pem -days 60 -subj /CN=TestCA 2>/dev/null
issue() { # name days san
  openssl req "${ec[@]}" -keyout "$1.key" -out "$1.csr" -subj "/CN=$1" 2>/dev/null
  printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\n' "$3" > "$1.ext"
  openssl x509 -req -in "$1.csr" -CA ca.pem -CAkey ca.key -CAcreateserial \
    -days "$2" -extfile "$1.ext" -out "$1.crt" 2>/dev/null
}
issue good 20 DNS:good.test
issue older 10 DNS:older.test
issue older_here 25 DNS:older.test
issue newer 25 DNS:newer.test
issue newer_here 10 DNS:newer.test
issue short 3 DNS:short.test
issue wrongsan 20 DNS:other.test
issue badkey 20 DNS:badkey.test
issue wild 20 'DNS:*.wild.test'
openssl req -x509 "${ec[@]}" -keyout selfsigned.key -out selfsigned.crt -days 20 \
  -subj /CN=s -addext subjectAltName=DNS:selfsigned.test 2>/dev/null

python3 - <<'EOF'
import io, json, tarfile
def rec(c, k=None):
    return json.dumps({"fullchain_pem": open(c + ".crt").read() + open("ca.pem").read(),
                       "privkey_pem": open((k or c) + ".key").read()}).encode()
items = [
    ("./good.test%3Alatest", rec("good")),          # new here: apply
    ("./older.test%3Alatest", rec("older")),        # here is newer: skip
    ("./newer.test%3Alatest", rec("newer")),        # here is older: replace
    ("./a.wild.test%3Alatest", rec("wild")),        # wildcard SAN: apply
    ("./short.test%3Alatest", rec("short")),        # < 7 days left
    ("./wrongsan.test%3Alatest", rec("wrongsan")),  # SAN is another name
    ("./badkey.test%3Alatest", rec("badkey", "good")),  # key of another cert
    ("./selfsigned.test%3Alatest", rec("selfsigned")),  # not from a trusted CA
    ("./notjson.test%3Alatest", b"{nope"),
    ("./UPPER.test%3Alatest", rec("good")),         # not a plain lower-case name
    ("./good.test%3Achallenge%3Ax", rec("good")),   # ACME challenge, not a cert
    ("../evil.test%3Alatest", rec("good")),         # path escape
]
buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w:gz") as tar:
    for name, data in items:
        info = tarfile.TarInfo(name); info.size = len(data)
        tar.addfile(info, io.BytesIO(data))
open("export.tgz", "wb").write(buf.getvalue())
open("../store/older.test%3Alatest", "wb").write(rec("older_here"))
open("../store/newer.test%3Alatest", "wb").write(rec("newer_here"))
EOF

run() {
  SSL_CERT_FILE="$t/ca/ca.pem" CERT_SYNC_STORE="$t/store" CERT_SYNC_STATE_DIR="$t/state" \
  CERT_SYNC_LOCK="$t/lock" CERT_SYNC_OWNER="$(id -un)" CERT_SYNC_GROUP="$(id -gn)" \
    python3 "$script" --archive "$t/ca/export.tgz" "$@"
}
fail() { echo "FAIL: $*"; exit 1; }
sum() { find "$t/store" -type f -print0 | sort -z | xargs -0 cat | shasum | cut -c1-12; }

before="$(sum)"
out="$(run --dry-run)"
[ "$(sum)" = "$before" ] || fail "--dry-run changed the store"
echo "$out" | head -1 | grep -qx '9 from lon1: would update 3, 1 same or newer here, 8 rejected' \
  || fail "dry run summary: $out"

out="$(run)"
echo "$out"
echo "$out" | head -1 | grep -qx '9 from lon1: updated 3, 1 same or newer here, 8 rejected' || fail "summary"
for d in good.test newer.test a.wild.test; do
  echo "$out" | grep -q "updated: $d:" || fail "$d not applied"
done
for r in 'short.test: expires' 'wrongsan.test: subjectAltName' 'badkey.test: private key' \
         'selfsigned.test: chain does not verify' 'notjson.test: not JSON' \
         'UPPER.test%3Alatest: unexpected' 'challenge%3Ax: unexpected' 'evil.test%3Alatest: unexpected'; do
  echo "$out" | grep -q "rejected .*$r" || fail "not rejected: $r"
done
grep -q "$(sed -n 2p "$t/ca/older_here.crt")" "$t/store/older.test%3Alatest" || fail "older.test replaced by an older cert"
grep -q "$(sed -n 2p "$t/ca/newer.crt")" "$t/store/newer.test%3Alatest" || fail "newer.test not replaced"
compgen -G "$t/state/replaced/newer.test%3Alatest.*" >/dev/null || fail "no backup of the replaced record"
[ ! -e "$t/evil.test%3Alatest" ] && [ ! -e "$t/store/UPPER.test%3Alatest" ] || fail "wrote an unexpected entry"
[ "$(python3 -c 'import os,sys;print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$t/store/good.test%3Alatest")" = 0o660 ] \
  || fail "mode is not 0660"
[ -s "$t/state/last-success" ] || fail "no last-success"

after="$(sum)"
out="$(run)"
echo "$out" | head -1 | grep -qx '9 from lon1: updated 0, 4 same or newer here, 8 rejected' || fail "second run: $out"
[ "$(sum)" = "$after" ] || fail "second run changed the store"
echo "PASS"
