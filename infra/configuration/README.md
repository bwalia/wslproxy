# Control plane → git → POP configuration

Customers enter servers, rules, WAF, and `api_gw` on the **control plane**
portal at [`cp.pop0.uk`](https://cp.pop0.uk) (k3s). That is the source of
truth. Traffic POPs (`lon1.pop0.uk`, etc.) are bare-metal edges.

Records are tagged with a POP via server `pop_ids` (see `data/pops/` and
`api/pops.lua`). A GitHub Actions workflow runs a **Go** tool that pulls the
latest POP-filtered snapshot from the CP API into this repo’s `data/` tree,
opens a PR, and merges to `main`.

Related: SOPS secrets [`../secrets/README.md`](../secrets/README.md);
edge failover mirror [`../edge-sync/README.md`](../edge-sync/README.md).

---

## How CP → git sync works

### At rest

| What | Where |
|------|--------|
| Desired config (SoT) | Customer portal on `cp.pop0.uk` |
| POP tag | Server `pop_ids` (e.g. `["lon1"]`) |
| Git mirror of SoT | `data/servers\|rules\|waf_*\|secrets\|access_profiles/<env>/` + `data/cache/` on `main` |
| Live POP | `/opt/nginx/data/…` on bare metal (deployed separately) |

### Sync flow (Go + PR)

```mermaid
flowchart TD
  subgraph atRest [At rest]
    Portal["Customer portal cp.pop0.uk"]
    CPAPI["GET /api/configuration/export?pop_id="]
    Main["Git main: data/servers + data/rules"]
  end

  subgraph gha [GitHub Actions]
    Checkout["checkout latest main"]
    Go["go run ./cmd/cp-sync-pop"]
    PR["Open PR cp-sync/POP-env"]
    Merge["gh pr merge --admin"]
  end

  Portal --> CPAPI
  Checkout --> Go
  CPAPI --> Go
  Go -->|"write/update/prune POP servers"| Main
  Go --> PR --> Merge --> Main
```

### Operator path

```mermaid
flowchart LR
  Edit["Portal: edit config"]
  Tag["pop_ids includes lon1"]
  Dispatch["Actions: Sync POP config from CP"]
  GoTool["cmd/cp-sync-pop"]
  PR["PR into main"]
  Done["data/ matches CP for that POP"]
  Edit --> Tag --> Dispatch --> GoTool --> PR --> Done
```

### ASCII

```
  Customer enters config on cp.pop0.uk
              │  pop_ids: ["lon1"]
              ▼
  workflow: cp-sync-pop-to-git.yml
              │  checkout main
              ▼
  go run ./cmd/cp-sync-pop -pop lon1 -env prod
              │  GET /api/configuration/export?pop_id=lon1&env=prod
              ▼
  write data/{servers,rules,waf_*,secrets}/prod/
              │  prune servers tagged lon1 but missing from export
              ▼
  PR → merge → main
```

---

## Cache configs and access profiles (2026-11-22)

The export also carries `access_profiles` (named by exported servers) and
`cache` (per-host static cache configs, `cache/<host-without-www>.json`). Edges
used to derive cache configs only from admin-API saves made **on that edge**, so
a server delivered from CP never cached. `deploy-pop-config.yml` applies both
add/update only.

## Tooling

| Piece | Role |
|-------|------|
| [`cmd/cp-sync-pop`](../../cmd/cp-sync-pop) | Go client: fetch CP export → write `data/` |
| [`cp-sync-pop-to-git.yml`](../../.github/workflows/cp-sync-pop-to-git.yml) | Checkout main → Go sync → PR → merge (daily + dispatch) |
| `GET /api/configuration/export` | CP API ([`api/configuration_export.lua`](../../api/configuration_export.lua)) |
| Secrets `CP_API_USER` + `CP_API_PASSWD` | Preferred — workflow mints a fresh JWT via `POST /api/user/login` before each sync |
| Secret `CP_API_TOKEN` | Optional static JWT fallback |

Local dry-run:

```bash
# Mint once, or use a long-lived token:
export CP_TOKEN="$(curl -sS -X POST https://cp.pop0.uk/api/user/login \
  -H 'Content-Type: application/json' \
  -d '{"email":"…","password":"…"}' | jq -r '.data.accessToken')"
go run ./cmd/cp-sync-pop -pop lon1 -env prod -dry-run
```

---

## Race guards

- Concurrency group `cp-sync-pop-<pop>-<env>` — one sync at a time per POP.
- Always starts from latest `main` before writing.
- PR branch `cp-sync/<pop>-<env>` replaced each run; merge is explicit.
- Servers tagged with the POP but absent from the CP export are **removed** from `data/servers/<env>/`. Shared rules are not deleted if other servers still need them.
- **Mass-prune stop:** a run that would remove more than `max_prune` servers (default 10) removes none, labels its PR `do-not-merge`, lists them in the PR body and never auto-merges. A large gap almost always means the CP export is incomplete: #1412 removed 65 live diytaxreturn/cognoai servers that are imported from the app repo and were never on the CP. Fix it on the CP (it is the source of truth), or re-run with `allow_mass_prune` if they really are retired.
- **Schedule:** daily at 06:17 UTC for `vars.CP_SYNC_SCHEDULED_POP` (default `pop0`) / `prod`, updating the one rolling PR. It merges itself only when `vars.CP_SYNC_SCHEDULED_AUTO_MERGE` is `true` and the stop did not trip.
- Delivery `push_repo_data: auto` still skips lon1/pop0 so routine code deploys do not clobber live edges; use **Deploy POP config** (or `push_repo_data=always`) when applying git → edge.

---

## Stopped: lon1/S3 → CP contamination

| Workflow | Change |
|----------|--------|
| `restore-prod-data-from-s3-to-git.yml` | Manual DR only (`confirm_dr=RESTORE-FROM-S3`); no auto-run after Sync Prod→S3 |
| Delivery `push_repo_data: auto` | Skips lon1 and pop0 |

---

## Optional POP artifact tree

`infra/configuration/pops/<pop>/` remains available for edge-only artifact
deploys (`export-pop-config` / `deploy-pop-config`). The **primary** SoT mirror
in git is now `data/` via `cmd/cp-sync-pop`.

---

## Status

- CP export API + Go sync + PR workflow: **in place**
- Portal “Publish” button can dispatch `cp-sync-pop-to-git.yml` via GitHub API

---

## CP → edge GitOps (lon1, mirrored to lon2) — 2026-11-28

Nothing pushed CP to the POPs: `cp-sync-pop-to-git.yml` stops at its PR (main needs an approving review, which
the workflow's token can't give), and `deploy-pop-config.yml` swaps whole trees with `rsync --delete`. A plan on
2026-11-28 showed that swap would have deleted 8 live vhosts and 34 rules lon1 has but CP doesn't, and changed
headers or routing on 92 vhosts.

[`cp-edge-gitops.yml`](../../.github/workflows/cp-edge-gitops.yml) runs
[`scripts/cp-edge-sync/cp_edge_sync.py`](../../scripts/cp-edge-sync/cp_edge_sync.py) on the in-cluster `k3s-linux`
runners, record by record:

| Trigger | Does |
|---|---|
| every 10 min, `repository_dispatch: cp-changed` | plan; **apply new vhosts and rules only**; wait until lon2 serves them |
| dispatch `level=changes` (environment `edge-prod`, reviewer required) | also make edited vhosts/rules match CP (rule membership is merged, never replaced) |
| dispatch `allow_delete` (environment `edge-prod`) | also delete what lon1 has and CP doesn't |

- **lon2** is not written: pop0 mirrors lon1 every 5 minutes (`../edge-sync/README.md`); the job HTTP-probes pop0
  until each new host is served there.
- **Safety:** snapshot of lon1 `servers/` + `rules/` before every apply (`/opt/nginx/data/.backups/cp-edge-sync-<ts>.tgz`,
  last 40 kept); atomic writes (owner 33); `openresty -t`; reload only when a vhost is new (auto-ssl learns
  hostnames at worker start); unattended applies refuse more than 40 additions.
- **Access:** secret `EDGE_SYNC_SSH_KEY`, on lon1 as
  `from="193.237.176.232",restrict ssh-ed25519 … cp-edge-sync@wslproxy-ci` (office / k3s1 egress only);
  `EDGE_SYNC_KNOWN_HOSTS` pins lon1's host key. Revoke by deleting that line from `/root/.ssh/authorized_keys`.
- **Drift:** each run's summary lists what waits for a person. Fix it on CP (it is the source of truth), or accept
  CP's version with `level=changes`.

Local plan (read-only): `CP_API_USER=… CP_API_PASSWD=… python3 scripts/cp-edge-sync/cp_edge_sync.py plan`.

---

## Edge guard (drift + "Host not configured" alarm)

[`edge-guard.yml`](../../.github/workflows/edge-guard.yml) runs every 15 minutes
on the prod self-hosted runner. It reports only; it never writes to an edge.

- **Probe:** every server CP exports for `lon1` and `pop0` is requested on both
  edges by IP ([`scripts/edge-guard/probe-host.sh`](../../scripts/edge-guard/probe-host.sh)).
  It fails if an edge answers "Host not configured" for a host CP says it
  serves, or if `www`/apex `workstation.co.uk` is not a 200 with the real page.
- **Drift:** the routing of each CP rule (`match`, `routing`, `priority`) and
  server (`rules`, `match_cases`) must equal the live JSON on each edge. A
  workflow that writes a stale rule straight to an edge (10 Nov 2026: the
  website repo's register job re-applied an old `wsw-k3s1-s3-failover`) fails
  here within 15 minutes.
- **S3 failover origin** must answer 200.

The "Host not configured" page (`no_server`) is a **503 with
`Cache-Control: no-store`**, never a 200, so neither the edge cache nor a
failover rule chaining through another vhost can mistake it for a healthy
origin.
