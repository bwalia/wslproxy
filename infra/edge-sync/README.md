# Edge sync: lon1 → pop0

pop0 (85.190.106.189) is the failover edge for lon1 (lon1.pop0.uk,
195.20.255.201). Every 5 minutes it pulls lon1's
`servers/`, `rules/`, `waf_policies/`, `waf_rules/`, `secrets/`, `access_profiles/` and `cache/` JSON and mirrors them into
its own `/opt/nginx/data`. `settings.json` is **not** synced, because pop0 has
its own `instance_id` (`wslproxy-prod-pop0`).

`secrets/` holds only AES-256-GCM blobs; rules point at them with
`secret://<id>#<key>`. Each edge decrypts with the `SECRETS_ENCRYPTION_KEY` in
its own `settings.json` (from `infra/secrets/prod/settings.sops.json`), so pop0
needs the same key as lon1. Synced secrets are written `0660`, not `0666`.

`waf_rules/` and `access_profiles/` were added on 2026-11-22. Before that, lon2
had the `payments-secure.fictionally.org` WAF policy but none of its 37 rules
(its WAF inspected nothing), and it lacked the `jobshout-preprod` access profile,
so six jobshout pre-prod hosts answered "VPN required" to everyone on lon2.

**Upgrade order:** install the new `wslproxy-edge-sync` on pop0 *before* the
new `wslproxy-edge-export` on lon1. The old sync refuses any export containing
a directory it doesn't know, and would stop syncing altogether.

**bru1 (bru1.pop0.uk, 207.175.19.167) is a second mirror** since 2026-12-20,
set up exactly like pop0: its own key `edge-sync@bru1` (lon1 `authorized_keys`
line with `from="207.175.19.167"`), the same pinned lon1 host key, the same
scripts and timers. It is interim: step 5 of the git → CP → POPs plan has the
CP push to lon1, lon2 and bru1 directly, and the config mirror goes away then.

## How it works

| Where | File | What |
|---|---|---|
| lon1 | `/usr/local/sbin/wslproxy-edge-export` | Forced command. Writes a tar.gz of `servers|rules|waf_policies/<env>/*.json` to stdout. Editor droppings (`*.json.<pid>.<date>~`) never match. |
| lon1 | `/root/.ssh/authorized_keys` | `from="85.190.106.189",command="/usr/local/sbin/wslproxy-edge-export",restrict ssh-ed25519 … edge-sync@pop0` |
| pop0 | `/root/.ssh/edge-sync_ed25519` | The pull key. It can only run the export: no shell, no PTY, no forwarding, and only from pop0's IP. |
| pop0 | `/root/.ssh/known_hosts_edge-sync` | lon1's ed25519 host key, pinned (`SHA256:tSQL4VBfhq1k37lpqgJ5c00wuN8G6PH5cjla3hOh8cY`) |
| pop0 | `/usr/local/sbin/wslproxy-edge-sync` | Pull, validate, mirror, reload |
| pop0 | `wslproxy-edge-sync.{service,timer}` | Every 5 min (`OnCalendar=*:0/5`, 30s jitter, `Persistent`) |
| pop0 | `/usr/local/sbin/wslproxy-cert-sync` + `.{service,timer}` | Hourly: copy lon1's newer, valid certificates (see below) |

A run applies **nothing** if any of these is true:
- any file fails to parse as JSON, or has an unexpected path
- any directory's file count drops below `EDGE_SYNC_MIN_PERCENT` (80) of what pop0 has now
- the servers export is empty

`cache/` holds the per-host static content cache configs (`cache/<host>.json`,
keyed by host without `www.`). Without it pop0 cached nothing, whatever the
servers said. Like rules, cache configs are read per request and need no reload.

Only `*.json` is copied or deleted; other files and directories on pop0 are
kept. OpenResty is reloaded (after `openresty -t`) only when servers or WAF
policies changed. Rules are read per request and need no reload. The reload
goes through `/usr/local/sbin/wslproxy-reload` when it is installed
(`infra/edge-reload/`, role task `reload_guard.yml`): at most one reload per
180 s, a sooner one applied by `wslproxy-reload-pending.timer`. This script is
installed by hand (see above), so copy the new version to pop0 when it changes.
See `docs/runbooks/edge-memory.md`.

## Operating it

```sh
# on pop0
systemctl list-timers wslproxy-edge-sync.timer
journalctl -u wslproxy-edge-sync -n 50 -o cat
cat /var/lib/wslproxy-edge-sync/last-success   # UTC; alert if > 15 min old
sudo systemctl start wslproxy-edge-sync        # run now

# deliberately apply a big deletion that the guard refuses:
sudo EDGE_SYNC_MIN_PERCENT=0 /usr/local/sbin/wslproxy-edge-sync
```

Check that the two edges are identical (same hash and count on both):

```sh
cd /opt/nginx/data && find servers rules waf_policies -mindepth 2 -maxdepth 2 \
  -type f -name '*.json' -print0 | sort -z | xargs -0 sha256sum | sha256sum
```

## Certificates: lon1 → pop0

Let's Encrypt only ever reaches lon1: every host is a CNAME to `edge.pop0.uk`,
which points at lon1 unless lon1 is down. So lon1 is the edge that renews, and
pop0 could not renew on its own (its HTTP-01 challenges land on lon1; the
`acme_peers` forward helps only while pop0 is still asked). Before this, pop0
served whatever it had issued for itself, and on 2026-12-13 it had no
certificate for 67 hosts and an expired one for the bare `workstation.co.uk`.

`wslproxy-cert-sync` (pop0, `wslproxy-cert-sync.timer`, hourly with up to 5 min
jitter) copies lon1's issued certificates into pop0's auto-ssl store. It pulls
with the same edge-sync key: `ssh <lon1> certs` makes `wslproxy-edge-export`
send a tar.gz of `ssl-certs/storage/file/<domain>%3Alatest` (chain and private
key) instead of the config export; nothing else in that directory (ACME
challenges, locks, account keys) is sent.

A certificate is written on pop0 only if **all** of these hold, else it is
listed as rejected and pop0 keeps what it has:
- its name is `<domain>%3Alatest` with a plain lower-case domain, and it is a
  regular file under 64 KiB (no paths, links or other entries)
- it is JSON with `fullchain_pem` and `privkey_pem`
- the leaf is valid now and for at least `CERT_SYNC_MIN_DAYS_LEFT` (7) more days
- its subjectAltName covers the domain (or a matching wildcard)
- the private key belongs to the certificate
- the chain verifies against pop0's CA store for TLS server use
- it expires **later** than pop0's own copy (or pop0 has none)

Nothing is ever deleted. A replaced record goes to
`/var/lib/wslproxy-cert-sync/replaced/` (0600, kept 30 days). The archive is
read in memory, never unpacked; private keys touch disk only in a 0700
temporary directory while openssl checks them. Records are written atomically,
`0660 www-data:root`. No reload: auto-ssl keeps a certificate in shared memory
for up to an hour, then reads the store.

```sh
# on pop0
sudo wslproxy-cert-sync --dry-run              # what would change, writes nothing
journalctl -u wslproxy-cert-sync -n 50 -o cat
cat /var/lib/wslproxy-cert-sync/last-success   # UTC; alert if > 3 h old
# undo one record
sudo cp -p /var/lib/wslproxy-cert-sync/replaced/<domain>%3Alatest.<stamp> \
  /opt/nginx/data/ssl-certs/storage/file/<domain>%3Alatest
```

`infra/edge-sync/test-cert-sync.sh` tests every rule above with a throwaway CA
(OpenSSL 3; on macOS `OPENSSL=/opt/homebrew/opt/openssl@3/bin/openssl`).

## Host list for edge-cert-check (cloud001)

`wslproxy-edge-hosts` is the forced command of cloud001's `edge-cert-check`
key on lon1 (`from="72.62.211.28",command="/usr/local/sbin/wslproxy-edge-hosts",restrict`).
It prints the hosts lon1 holds a certificate for, one per line, and nothing
else. edge-cert-check (diy-tax-return-infra, `ansible/edge-cert-check.yml`)
handshakes with each on lon1 and lon2 and alerts on expiring or invalid
certificates.

## Delivery-pipeline deploys overwrite edge data

Every `deploy-wslproxy-delivery-pipeline.yml` deploy, in **any** mode except
`permissions` (so `code`, `dashboard-next` and the rest too), runs
`deploy-environment.yml` → "Deploy server configs and rules" →
`infra/ansible/deploy-configs.yml`. That step pushes this repo's
`data/servers/<env>` and `data/rules/<env>` over the target. On pop0 the
timer puts lon1's data back within 5 minutes. **lon1 is skipped**
(`push_repo_data: auto`), so its live config, the source pop0 mirrors, is
never rolled back by a code or dashboard deploy. To push repo data to lon1 on
purpose, use `deploy-wslproxy-virtual-servers.yml`.

## Reinstall

```sh
# lon1
install -m 0755 infra/edge-sync/wslproxy-edge-export /usr/local/sbin/
# pop0
ssh-keygen -t ed25519 -N '' -C edge-sync@pop0 -f /root/.ssh/edge-sync_ed25519
ssh-keyscan -t ed25519 195.20.255.201 > /root/.ssh/known_hosts_edge-sync   # verify the fingerprint!
install -m 0755 infra/edge-sync/wslproxy-edge-sync infra/edge-sync/wslproxy-cert-sync /usr/local/sbin/
install -m 0644 infra/edge-sync/wslproxy-{edge,cert}-sync.{service,timer} /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now wslproxy-edge-sync.timer wslproxy-cert-sync.timer
# then add the authorized_keys line above on lon1 with pop0's new public key
```

## Peer IPs follow DNS (lon1)

Each peer's edge-sync key on lon1 is pinned with `from="<ip>"`. Peers may change IP: bru1 is a GCP Spot VM on an ephemeral IP, and an edge can move to another cloud. So `wslproxy-peer-allowlist` keeps those `from=` values on what DNS says:

- It runs every 5 minutes on lon1, from `wslproxy-peer-allowlist.{service,timer}`.
- For each `name=hostname` in `/etc/default/wslproxy-peer-allowlist` (`PEERS="bru1=bru1.pop0.uk"`), it resolves the hostname at 1.1.1.1 and 8.8.8.8. Both must agree, and the IP must be public.
- It then rewrites the `from=` of the single line ending in `edge-sync@<name>`, atomically and keeping the file's mode and owner.

Anything unexpected means no change, and the reason goes to `journalctl -t wslproxy-peer-allowlist`.

Installed by hand on lon1 (2026-12-26), like the rest of this directory:

```bash
install -m 0755 wslproxy-peer-allowlist /usr/local/sbin/
install -m 0644 wslproxy-peer-allowlist.service wslproxy-peer-allowlist.timer /etc/systemd/system/
echo 'PEERS="bru1=bru1.pop0.uk"' > /etc/default/wslproxy-peer-allowlist
systemctl daemon-reload && systemctl enable --now wslproxy-peer-allowlist.timer
DRY_RUN=1 /usr/local/sbin/wslproxy-peer-allowlist   # show what it would change
```

pop0/lon2 (85.190.106.189) is not listed: its IP is fixed. Add `pop0=lon2.pop0.uk` to the list if that ever changes.
