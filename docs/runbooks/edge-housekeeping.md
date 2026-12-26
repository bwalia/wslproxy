# Edge housekeeping (hourly)

[`.github/workflows/edge-housekeeping.yml`](../../.github/workflows/edge-housekeeping.yml) runs at :47 every hour, with one job per host: **lon1, lon2, bru1, cloud001**. Each job connects over SSH and runs [`infra/housekeeping/wslproxy-housekeeping`](../../infra/housekeeping/wslproxy-housekeeping).

**`check` mode** reports:
- root disk usage;
- the last logrotate result;
- the last disk-guard result;
- every expected timer, and the last result of the service behind it;
- every expected service;
- the host's failed units.

**`fix` mode** (the default) also repairs what is safe to repair:
- it reruns a failed `logrotate.service`;
- it starts an expected timer that has stopped;
- it runs `wslproxy-disk-guard` when `/` is at 80% or more.

It never restarts a service that serves traffic. A job fails when its host is still degraded afterwards, or when the host can't be reached. That failure is the alert: GitHub emails you, and Slack gets a message.

The disk guard itself runs on each edge at :37 (see `infra/edge-disk-guard/`). This workflow is the external check that the on-host jobs are actually running, and it feeds the reliability metrics.

## Reliability metrics

The SRE exporter (diy-tax-return-uk `devops/k8s-business-dashboard/sre-exporter`) reads the latest completed run of each workflow in `HOUSEKEEPING_WF_FILES`:

| Metric | Labels | Meaning |
|---|---|---|
| `diytaxreturn_housekeeping_last_run_status` | `workflow` | 2 = success, 0 = failure |
| `diytaxreturn_housekeeping_last_run_timestamp_seconds` | `workflow` | When that run finished. Use it for staleness. |
| `diytaxreturn_housekeeping_job_status` | `workflow`, `job` | One per host job: 2 or 0 |

They appear on **DIY Tax Return SRE / Reliability**, in the "L7 Housekeeping" row.

## Access: a key that can only run housekeeping

Each host's `authorized_keys` has this line:

```
command="/usr/local/sbin/wslproxy-housekeeping",restrict ssh-ed25519 … housekeeping@github
```

- **lon1, cloud001:** root's `authorized_keys`.
- **lon2:** `administrator`'s.
- **bru1:** `bwalia`'s. Non-root owners re-run the command under `sudo -n`.

`restrict` means no shell, pty or forwarding. The forced command accepts only `check` or `fix` and refuses anything else (`status=refused`). The private key is the `HOUSEKEEPING_SSH_KEY` secret. The host keys are pinned in `HOUSEKEEPING_KNOWN_HOSTS`, checked against keys this Mac already trusted.

Each host's expected timers and services are listed in `/etc/default/wslproxy-housekeeping` (`TIMERS=`, `SERVICES=`, `DISK_WARN_PCT=85`, `DISK_FIX_PCT=80`).

**Rotating the key:**
1. Generate a new ed25519 key.
2. Replace the `housekeeping@github` line on all four hosts.
3. Run `gh secret set HOUSEKEEPING_SSH_KEY -R bwalia/wslproxy < key`, then delete the local key file.

**A rebuilt host has a new host key.** Rebuild the known_hosts secret:

```bash
for h in lon1.pop0.uk 85.190.106.189 bru1.pop0.uk 72.62.211.28; do ssh-keyscan -t ed25519 "$h"; done \
  | gh secret set HOUSEKEEPING_KNOWN_HOSTS -R bwalia/wslproxy
```

Do this only after checking the fingerprints out of band. If you skip that check, pinning protects nothing.

## Installed by hand (2026-12-26)

```bash
install -m 0755 infra/housekeeping/wslproxy-housekeeping /usr/local/sbin/
# then /etc/default/wslproxy-housekeeping with TIMERS= and SERVICES= for the host
```

Running it by hand: `sudo wslproxy-housekeeping check`.
