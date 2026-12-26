# bru1 auto-recovery

`bru1.pop0.uk` is a **GCP Spot VM** (europe-west1, instance `bru1-wslproxy-vpn-belgium`).
GCP can stop a Spot VM whenever it needs the capacity, and nothing starts it again.

**What happened (2026-12-25/26).**
- bru1 stopped at about 22:28 UTC and came back on a new ephemeral IP: 207.175.19.167 became 130.211.80.36.
- DNS was updated by hand. Two things still named the old IP, so they broke silently:
  - lon1's edge-sync allowlist, so bru1 stopped receiving site updates;
  - the nebuladns failover's bru1 serve checks on cloud001.
- Separately, bru1's 10 GB disk was 100% full (see [Disk guard](#disk-guard-all-edges)).

**What the workflow does.**
[`.github/workflows/edge-recover-bru1.yml`](../../.github/workflows/edge-recover-bru1.yml)
runs every hour at :23, and Ring Promoter can also dispatch it. It runs
[`scripts/edge-recover/edge-recover.sh`](../../scripts/edge-recover/edge-recover.sh):

| Step | What it does |
|---|---|
| 1. probe | Checks `https://bru1.pop0.uk/healthz` and the serve checks, pinned to the IP that DNS holds. Each must answer `x-wsl-pop: bru1`. If they pass, it skips to step 5. |
| 2. gcp | Describes the VM. `TERMINATED`/`STOPPED` → start it. `SUSPENDED` → resume it. Then waits for `RUNNING`. **Deleted → fails**, and you rebuild by hand. A start that fails for lack of Spot capacity is retried at the next hourly run. |
| 3. dns | If the VM's external IP is not the one Cloudflare holds, rewrites every A record in `pop0.uk` that held the old IP (TTL 60). |
| 4. serve | Waits up to 10 min for the probes to pass. With SSH, restarts openresty halfway through. A VM that was already `RUNNING` but not serving gets one `gcloud ... reset`. |
| 5. deep | With SSH, checks: openresty is active, `openresty -t` passes, the edge-sync/cert-sync/IP2Location timers, the last edge-sync result (a failed sync is re-run once), the site count, and that the IP2Location DB exists. |

It also warns about:
- a Spot termination action of `DELETE`;
- an ephemeral external IP;
- a TLS certificate expiring within 7 days;
- an IP that differs from `BRU1_EXPECTED_IP`. This one fails the run, because lon1's allowlist and the failover config then need changing by hand.

**How you hear about it.**
- A failed run is the alert: GitHub emails the repo owner.
- Slack (`SLACK_WEBHOOK`) gets a message when a run changed something or failed.
- `MODE=check` only reports. `DRY_RUN=true` prints the changes instead of making them.

## One-time setup: secrets and variables

All of these go in **bwalia/wslproxy → Settings → Secrets and variables → Actions**. Once set, they stay set: they don't expire unless the token or key you created does.

### 1. GCP service-account key → secret `GCP_SA_KEY`

Run these in a terminal where `gcloud auth login` has been done. `PROJECT` is the project that holds bru1.

```bash
PROJECT=<gcp-project-id>
SA=wslproxy-edge-recover

# A custom role with exactly what the script calls: describe, start, resume, reset, list addresses.
gcloud iam roles create edgeRecover --project "$PROJECT" \
  --title "wslproxy edge recover" \
  --permissions compute.instances.get,compute.instances.start,compute.instances.resume,compute.instances.reset,compute.addresses.list,compute.zoneOperations.get

gcloud iam service-accounts create "$SA" --project "$PROJECT" \
  --display-name "wslproxy bru1 auto-recovery (GitHub Actions)"

gcloud projects add-iam-policy-binding "$PROJECT" \
  --member "serviceAccount:$SA@$PROJECT.iam.gserviceaccount.com" \
  --role "projects/$PROJECT/roles/edgeRecover"

# Create a key and pipe it straight into the GitHub secret, so it never sits in a file.
gcloud iam service-accounts keys create /dev/stdout \
  --iam-account "$SA@$PROJECT.iam.gserviceaccount.com" \
  | gh secret set GCP_SA_KEY -R bwalia/wslproxy
```

If your organisation policy blocks service-account keys (`iam.disableServiceAccountKeyCreation`), use Workload Identity Federation instead. You would then swap `credentials_json` in the workflow for `workload_identity_provider` and `service_account`.

### 2. Repository variables: where the VM is

```bash
gh variable set BRU1_GCP_PROJECT  -R bwalia/wslproxy -b "<gcp-project-id>"
gh variable set BRU1_GCP_ZONE     -R bwalia/wslproxy -b "<zone, e.g. europe-west1-b>"
gh variable set BRU1_GCP_INSTANCE -R bwalia/wslproxy -b "bru1-wslproxy-vpn-belgium"
# The IP that lon1's allowlist and the failover config name. Update it when they change.
gh variable set BRU1_EXPECTED_IP  -R bwalia/wslproxy -b "<bru1 external IP>"
```

To find the zone, run `gcloud compute instances list --filter=name=bru1-wslproxy-vpn-belgium`.

### 3. Cloudflare token → secret `EDGE_RECOVER_CLOUDFLARE_TOKEN`

1. Go to Cloudflare dashboard → My Profile → **API Tokens** → *Create Token* → *Create Custom Token*.
2. Permissions: **Zone → DNS → Edit** and **Zone → Zone → Read**.
3. Zone Resources: *Include → Specific zone → `pop0.uk`*. Leave it limited to this zone.
4. Optional: under *Client IP Address Filtering*, leave it open. GitHub runners have no fixed IPs.
5. TTL: leave it with no expiry, or set a date and diarise renewing it.
6. Create it, then copy the token straight into GitHub. Don't paste it anywhere else:

```bash
gh secret set EDGE_RECOVER_CLOUDFLARE_TOKEN -R bwalia/wslproxy   # paste at the prompt
```

### 4. Optional: SSH for host checks and openresty restarts → `BRU1_SSH_KEY`, `BRU1_KNOWN_HOSTS`

Without these, steps 4 and 5 skip SSH. Use a key just for this job.

```bash
ssh-keygen -t ed25519 -N '' -C edge-recover@github -f /tmp/edge-recover
ssh-copy-id -i /tmp/edge-recover.pub bwalia@bru1.pop0.uk    # bwalia needs passwordless sudo, which it has
gh secret set BRU1_SSH_KEY -R bwalia/wslproxy < /tmp/edge-recover
ssh-keyscan -t ed25519 bru1.pop0.uk 2>/dev/null | gh secret set BRU1_KNOWN_HOSTS -R bwalia/wslproxy
rm -f /tmp/edge-recover /tmp/edge-recover.pub
```

The known_hosts entry is checked with `HostKeyAlias=bru1.pop0.uk`, so it still matches after an IP change. A rebuilt VM has a new host key: run `ssh-keyscan` again.

### 5. Test

```bash
gh workflow run edge-recover-bru1.yml -R bwalia/wslproxy -f MODE=check
gh workflow run edge-recover-bru1.yml -R bwalia/wslproxy -f MODE=recover -f DRY_RUN=true
```

## Ring Promoter

The workflow accepts the standard `ENV` / `DEPLOY_BRANCH` / `DEPLOY_MODE` inputs and ignores them, so it can be added like `diytaxreturn-dns`:

```yaml
  - name: bru1-recover
    display_name: "bru1 edge recover"
    deployer: github
    github:
      owner: bwalia
      repo: wslproxy
      workflow: edge-recover-bru1.yml
      ref: main
      deploy_mode: full
      token_env: RP_GITHUB_TOKEN
      poll_interval: 15s
      run_lookup_timeout: 90s
    rings:
      prod: { target_env: prod, health_url: "https://bru1.pop0.uk/healthz" }
```

## When the IP changed

The run fails with `serving-ip-changed` or `recovered-ip-changed` until these are updated:
1. lon1 `/root/.ssh/authorized_keys`: the `from="<ip>"` on the `edge-sync@bru1` line. Until then lon1 refuses bru1's sync (`not from a permitted host`).
2. cloud001 `/etc/nebuladns/dns-failover-cloudflare-pop0-uk.toml`: `[pops.bru1] public_ipv4`, then `systemctl restart nebula-dns-failover-cloudflare@pop0-uk`. Change it in diy-tax-return-infra `ansible/files/nebuladns/` too.
3. diy-tax-return-infra `ansible/inventory.yml`: bru1's `public_ip`.
4. The repo variable `BRU1_EXPECTED_IP`.

**Stop this happening again:** promote the current address to a static one. It keeps the same IP and costs nothing while it's attached to a running VM:

```bash
gcloud compute addresses create bru1-edge --project <project> --region europe-west1 --addresses <current-ip>
```

Also make sure a preemption only stops the VM: `scheduling.instanceTerminationAction` must be `STOP`, not `DELETE`.

## Disk guard (all edges)

lon1, lon2 and bru1 run `wslproxy-disk-guard.timer` (hourly at :37) and rotate their logs hourly. These are installed by the Ansible role (`tasks/disk_guard.yml`, files in `infra/edge-disk-guard/`). See [`infra/edge-disk-guard/README.md`](../../infra/edge-disk-guard/README.md).
