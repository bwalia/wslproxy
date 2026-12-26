# Edge disk guard

Keeps an edge's root disk from filling with logs. It is installed on every edge by the wslproxy role (`tasks/disk_guard.yml`).

## Why (2026-12-26)

| Edge | Disk | What filled it |
|---|---|---|
| lon1 | 100%, 802 MB free of 118 GB | `/usr/local/openresty/nginx/logs/error.log` 42 GB (auto-ssl OCSP-stapling warnings), `/var/log/nginx/access.log` 54 GB, plus 1.5 GB + 3 GB more |
| bru1 | 100%, 0 free of 10 GB | `/var/log/syslog` 1.9 GB of Google Ops Agent (`otelopscol`) export errors |
| lon2 | 9% | (large disk; the same bug, just slower) |

The cause was the same on all three edges:
- **logrotate couldn't write openresty's log directory.** Debian's `logrotate.service` runs with `ProtectSystem=full`, which makes `/usr` read-only. Rotating `/usr/local/openresty/nginx/logs` failed with `Read-only file system`, and that one failure made the whole run fail. **Nothing on the host was rotated**, syslog included.
- **`/var/log/nginx` had no rotation rule at all.** The http block's geo logs in `nginx.conf.j2` write there.
- **logrotate only ran daily**, so `maxsize 500M` could only take effect once a day.

## What is installed

| File | Installed as | Does |
|---|---|---|
| `logrotate.service.conf` | `/etc/systemd/system/logrotate.service.d/wslproxy.conf` | `ReadWritePaths=/usr/local/openresty/nginx/logs`, the actual fix |
| `logrotate.timer.conf` | `/etc/systemd/system/logrotate.timer.d/wslproxy.conf` | Runs logrotate hourly, so `maxsize` takes effect within the hour |
| (role template) | `/etc/logrotate.d/openresty` | Now also covers `/var/log/nginx/*.log` |
| `wslproxy-disk-guard` | `/usr/local/sbin/` | The hourly safety net, below |
| `wslproxy-disk-guard.{service,timer}` | `/etc/systemd/system/` | Hourly at :37, low I/O priority |

What `wslproxy-disk-guard` does:
- **Every run:**
  - removes rotated logs (`*.gz`, `*.N`, `*.old`) older than 14 days from `/var/log` and the openresty log dir;
  - vacuums the journal to 500 MB.
- **Only when `/` is at 80% or more:**
  1. runs logrotate;
  2. truncates any live log over 1 GB, after keeping its last 50 MB as a `.gz` in `/var/log/wslproxy-log-tails/`. It never touches the journal, lastlog, wtmp or btmp.
  3. runs `apt-get clean`.
- **If `/` is still at 90% or more**, the unit fails. You see it in `systemctl --failed`, and `CRITICAL` appears in the log.

Each truncation empties the file in place. nginx and rsyslog open their logs with `O_APPEND`, so they carry on writing at the start of the emptied file. Nothing needs restarting.

You can override any of these values in `/etc/default/wslproxy-disk-guard`: `THRESHOLD`, `CRITICAL`, `BIG_MB`, `TAIL_MB`, `RETAIN_DAYS`, `JOURNAL_MAX`, `LOG_DIRS`.

## Operating it

```bash
sudo DRY_RUN=1 wslproxy-disk-guard          # show what it would do
sudo systemctl start wslproxy-disk-guard    # run now
journalctl -t wslproxy-disk-guard -n 50     # what it did
systemctl list-timers logrotate.timer wslproxy-disk-guard.timer
systemctl show -p Result --value logrotate.service   # should be "success"
```

Still open:
- **Noise at the source.** OCSP-stapling `[warn]` lines are most of lon1's error.log.
- **bru1's Ops Agent** fails to export and floods syslog. Either fix its credentials, or stop and disable it.
