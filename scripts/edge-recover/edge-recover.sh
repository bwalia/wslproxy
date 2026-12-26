#!/usr/bin/env bash
# edge-recover.sh: check one GCP-hosted edge (bru1 by default) and, if it is
# broken, bring it back step by step.
#
# Why: bru1 is a GCP Spot VM. When GCP reclaims it, the VM stops (or, with
# instanceTerminationAction=DELETE, disappears) and nothing starts it again.
# It went dark at ~22:28 UTC on 2026-12-25 and stayed dark until someone noticed.
#
# Steps, each only if the one before did not already prove the edge healthy:
#   1. probe   https://<edge>/healthz plus the serve checks, pinned to the IP
#              that DNS holds, each must answer with x-wsl-pop: <pop>
#   2. gcp     describe the instance; start (TERMINATED/STOPPED) or resume
#              (SUSPENDED) it, wait for RUNNING. Deleted = fail: rebuild by hand.
#   3. dns     if the VM's external IP is not what Cloudflare holds, rewrite
#              every A record in the zone that held the old IP.
#   4. serve   wait for the probes to pass on the VM's IP. With SSH, restart
#              openresty once halfway through if they still fail. A VM that is
#              RUNNING but dead gets one `gcloud ... reset` (ALLOW_RESET).
#   5. deep    with SSH: openresty active + `openresty -t`, the sync timers,
#              last edge-sync result, site count, IP2Location DB. Kicks a
#              failed edge-sync once.
#
# MODE=check never changes anything. DRY_RUN=true runs every step but prints
# the changes instead of making them. Exit 0 = healthy (or recovered), 1 =
# still broken or needs a manual step, 2 = misconfigured.
set -euo pipefail

EDGE_HOST="${EDGE_HOST:-bru1.pop0.uk}"
EDGE_POP="${EDGE_POP:-bru1}"
CF_ZONE="${CF_ZONE:-pop0.uk}"
MODE="${MODE:-recover}"             # check | recover
DRY_RUN="${DRY_RUN:-false}"
ALLOW_RESET="${ALLOW_RESET:-true}"
BOOT_WAIT="${BOOT_WAIT:-600}"        # seconds to wait for the edge to serve after start
SERVE_CHECKS="${SERVE_CHECKS:-https://workstation.co.uk/ https://www.workstation.co.uk/ https://shop.workstation.co.uk/api/health}"
GCP_PROJECT="${GCP_PROJECT:-}"
GCP_ZONE="${GCP_ZONE:-}"
GCP_INSTANCE="${GCP_INSTANCE:-}"
CLOUDFLARE_API_TOKEN="${CLOUDFLARE_API_TOKEN:-}"
EXPECTED_IP="${EXPECTED_IP:-}"       # IP the rest of the config names (lon1 allowlist, failover)
SSH_USER="${SSH_USER:-bwalia}"
SSH_KEY_FILE="${SSH_KEY_FILE:-}"     # private key file; SSH steps are skipped without it
SSH_KNOWN_HOSTS="${SSH_KNOWN_HOSTS:-}" # known_hosts file holding the key for $EDGE_HOST
UA="wslproxy-edge-recover/1.0"
CF_API=https://api.cloudflare.com/client/v4

ACTIONS=()   # what this run changed
PROBLEMS=()  # what is still wrong / needs a person
STATUS=unknown

ts()     { date -u +%H:%M:%SZ; }
log()    { echo "[$(ts)] $*"; }
notice() { echo "::notice::$*"; }
warn()   { echo "::warning::$*"; PROBLEMS+=("$*"); }
err()    { echo "::error::$*"; PROBLEMS+=("$*"); }
act()    { ACTIONS+=("$*"); log "ACTION: $*"; }
is_true() { case "$(printf %s "$1" | tr "[:upper:]" "[:lower:]")" in 1|true|yes) return 0 ;; esac; return 1; }
dry()    { is_true "$DRY_RUN"; }

finish() {
  local rc=$1
  {
    echo "## Edge recover: \`$EDGE_HOST\` ($EDGE_POP), result **$STATUS**"
    echo
    echo "Mode \`$MODE\`$(dry && echo ', dry run')."
    if ((${#ACTIONS[@]})); then echo; echo "### Changed"; printf -- '- %s\n' "${ACTIONS[@]}"; fi
    if ((${#PROBLEMS[@]})); then echo; echo "### Needs attention"; printf -- '- %s\n' "${PROBLEMS[@]}"; fi
  } >>"${GITHUB_STEP_SUMMARY:-/dev/stdout}"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    {
      echo "status=$STATUS"
      echo "changed=$( ((${#ACTIONS[@]})) && echo true || echo false)"
      echo "actions=$(IFS=';'; echo "${ACTIONS[*]:-}")"
      echo "problems=$(IFS=';'; echo "${PROBLEMS[*]:-}")"
    } >>"$GITHUB_OUTPUT"
  fi
  exit "$rc"
}

# ---------------------------------------------------------------- probes
# probe_ip IP: healthz + every serve check, pinned to IP. 0 = all good.
probe_ip() {
  local ip=$1 ok=0 url host code pop
  code=$(curl -sS -o /dev/null -m 10 -A "$UA" -w '%{http_code}' \
    --resolve "$EDGE_HOST:443:$ip" "https://$EDGE_HOST/healthz" 2>/dev/null) || code=000
  log "  healthz $EDGE_HOST@$ip -> $code"
  [ "$code" = 200 ] || ok=1
  for url in $SERVE_CHECKS; do
    host=${url#https://}; host=${host%%/*}
    local hdr
    hdr=$(curl -sS -o /dev/null -D - -m 15 -A "$UA" -w '%{http_code}' \
      --resolve "$host:443:$ip" "$url" 2>/dev/null) || hdr=000
    code=${hdr##*$'\n'}
    pop=$(printf '%s' "$hdr" | tr -d '\r' | awk -F': ' 'tolower($1)=="x-wsl-pop"{print $2}' | tail -1)
    log "  serve   $url@$ip -> $code pop=${pop:-none}"
    [[ "$code" =~ ^[23] ]] && [ "$pop" = "$EDGE_POP" ] || ok=1
  done
  return $ok
}

cert_check() {
  local ip=$1 end
  end=$(echo | timeout 10 openssl s_client -connect "$ip:443" -servername "$EDGE_HOST" 2>/dev/null \
    | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2) || true
  if [ -z "$end" ]; then warn "could not read the TLS certificate of $EDGE_HOST at $ip"; return; fi
  if ! echo | timeout 10 openssl s_client -connect "$ip:443" -servername "$EDGE_HOST" 2>/dev/null \
       | openssl x509 -noout -checkend 604800 >/dev/null 2>&1; then
    warn "TLS certificate for $EDGE_HOST expires within 7 days ($end)"
  else
    log "  cert    $EDGE_HOST valid until $end"
  fi
}

# --------------------------------------------------------------- cloudflare
cf() { curl -sS -m 20 -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" -H 'Content-Type: application/json' "$@"; }
CF_ZONE_ID=""
cf_zone_id() {
  [ -n "$CF_ZONE_ID" ] && return 0
  CF_ZONE_ID=$(cf "$CF_API/zones?name=$CF_ZONE" | jq -r '.result[0].id // empty')
  [ -n "$CF_ZONE_ID" ] || { err "Cloudflare: zone $CF_ZONE not found or token lacks Zone:Read"; return 1; }
}

# dns_ip: the A record Cloudflare holds for EDGE_HOST (public resolver without a token).
dns_ip() {
  if [ -n "$CLOUDFLARE_API_TOKEN" ] && cf_zone_id; then
    cf "$CF_API/zones/$CF_ZONE_ID/dns_records?type=A&name=$EDGE_HOST" | jq -r '.result[0].content // empty'
  else
    dig +short A "$EDGE_HOST" @1.1.1.1 | grep -E '^[0-9.]+$' | tail -1
  fi
}

# repoint_dns OLD NEW: every A record in the zone that held OLD now holds NEW.
repoint_dns() {
  local old=$1 new=$2 recs n
  [ -n "$CLOUDFLARE_API_TOKEN" ] || { err "IP changed $old -> $new but CLOUDFLARE_API_TOKEN is not set: update DNS by hand"; return 1; }
  cf_zone_id || return 1
  recs=$(cf "$CF_API/zones/$CF_ZONE_ID/dns_records?type=A&content=$old&per_page=100")
  # Always include EDGE_HOST itself, even if it no longer holds OLD.
  recs=$(jq -c --argjson b "$(cf "$CF_API/zones/$CF_ZONE_ID/dns_records?type=A&name=$EDGE_HOST")" \
    '[.result[], $b.result[]] | unique_by(.id) | .[]' <<<"$recs")
  n=0
  while read -r r; do
    [ -n "$r" ] || continue
    local id name content
    id=$(jq -r .id <<<"$r"); name=$(jq -r .name <<<"$r"); content=$(jq -r .content <<<"$r")
    [ "$content" = "$new" ] && continue
    if dry; then
      log "DRY RUN: would set A $name $content -> $new"
    else
      cf -X PATCH "$CF_API/zones/$CF_ZONE_ID/dns_records/$id" --data "$(jq -nc --arg c "$new" '{content:$c,ttl:60}')" \
        | jq -e '.success' >/dev/null || { err "Cloudflare: updating A $name failed"; return 1; }
      act "DNS: A $name $content -> $new"
    fi
    n=$((n+1))
  done <<<"$recs"
  log "DNS: $n record(s) repointed to $new"
}

# --------------------------------------------------------------------- gcp
have_gcp() { [ -n "$GCP_PROJECT" ] && [ -n "$GCP_ZONE" ] && [ -n "$GCP_INSTANCE" ] && command -v gcloud >/dev/null; }
gc() { gcloud --quiet --project "$GCP_PROJECT" compute instances "$@" "$GCP_INSTANCE" --zone "$GCP_ZONE"; }
VM_JSON=""
vm_describe() { VM_JSON=$(gc describe --format=json 2>/dev/null) || VM_JSON=""; }
vm_field()    { jq -r "$1 // empty" <<<"$VM_JSON"; }
vm_status()   { vm_field .status; }
vm_ip()       { vm_field '.networkInterfaces[0].accessConfigs[0].natIP'; }

wait_status() { # wait_status WANTED SECONDS
  local want=$1 limit=$2 t=0 s
  while :; do
    vm_describe; s=$(vm_status)
    [ "$s" = "$want" ] && return 0
    ((t >= limit)) && { log "VM still $s after ${limit}s"; return 1; }
    log "VM is ${s:-gone}, waiting for $want"; sleep 10; t=$((t+10))
  done
}

vm_report() {
  log "VM $GCP_INSTANCE: status=$(vm_status) ip=$(vm_ip) model=$(vm_field .scheduling.provisioningModel) on_preempt=$(vm_field .scheduling.instanceTerminationAction) last_stop=$(vm_field .lastStopTimestamp) last_start=$(vm_field .lastStartTimestamp)"
  if [ "$(vm_field .scheduling.provisioningModel)" = SPOT ] && [ "$(vm_field .scheduling.instanceTerminationAction)" = DELETE ]; then
    warn "Spot termination action is DELETE: the next preemption deletes the VM. Set it to STOP."
  fi
  local ip; ip=$(vm_ip)
  if [ -n "$ip" ]; then
    local kind
    kind=$(gcloud --quiet --project "$GCP_PROJECT" compute addresses list --filter="address=$ip" --format='value(addressType)' 2>/dev/null | head -1)
    [ -n "$kind" ] || warn "External IP $ip is ephemeral: every stop/start can change it. Reserve it as a static address."
  fi
}

# --------------------------------------------------------------------- ssh
have_ssh() { [ -n "$SSH_KEY_FILE" ] && [ -s "$SSH_KEY_FILE" ] && [ -n "$SSH_KNOWN_HOSTS" ] && [ -s "$SSH_KNOWN_HOSTS" ]; }
# HostKeyAlias: the host key is checked against $EDGE_HOST's entry, whatever IP the VM has now.
rsh() { local ip=$1; shift
  ssh -i "$SSH_KEY_FILE" -o UserKnownHostsFile="$SSH_KNOWN_HOSTS" -o StrictHostKeyChecking=yes \
      -o HostKeyAlias="$EDGE_HOST" -o BatchMode=yes -o ConnectTimeout=10 "$SSH_USER@$ip" "$@"; }

restart_openresty() {
  local ip=$1
  have_ssh || return 1
  if dry; then log "DRY RUN: would restart openresty on $ip"; return 0; fi
  if rsh "$ip" 'sudo -n /usr/local/openresty/bin/openresty -t -q && sudo -n systemctl restart openresty'; then
    act "restarted openresty on $EDGE_POP"
  else
    err "openresty restart on $EDGE_POP failed (config test or ssh)"; return 1
  fi
}

deep_checks() {
  local ip=$1 out
  have_ssh || { log "SSH key not configured: skipping host checks"; return 0; }
  out=$(rsh "$ip" 'set +e
    echo "openresty=$(systemctl is-active openresty)"
    sudo -n /usr/local/openresty/bin/openresty -t -q >/dev/null 2>&1 && echo conftest=ok || echo conftest=fail
    for t in wslproxy-edge-sync wslproxy-cert-sync wslproxy-ip2location-refresh; do echo "timer_$t=$(systemctl is-active $t.timer)"; done
    echo "edgesync_result=$(systemctl show -p Result --value wslproxy-edge-sync.service)"
    echo "edgesync_last=$(systemctl show -p ExecMainExitTimestamp --value wslproxy-edge-sync.service)"
    echo "sites=$(ls /opt/nginx/data/servers/prod 2>/dev/null | wc -l)"
    echo "ip2location=$(stat -L -c %s /tmp/IP2LOCATION-LITE-DB11.IPV6.BIN 2>/dev/null || echo 0)"
    echo "uptime=$(uptime -p)"' 2>&1) || { warn "SSH to $EDGE_POP at $ip failed: $(tail -1 <<<"$out")"; return 0; }
  log "host checks:"; sed 's/^/  /' <<<"$out"
  v() { sed -n "s/^$1=//p" <<<"$out"; }
  [ "$(v openresty)" = active ] || warn "openresty is $(v openresty) on $EDGE_POP"
  [ "$(v conftest)" = ok ]      || warn "openresty -t fails on $EDGE_POP"
  for t in wslproxy-edge-sync wslproxy-cert-sync wslproxy-ip2location-refresh; do
    [ "$(v "timer_$t")" = active ] || warn "$t.timer is $(v "timer_$t") on $EDGE_POP"
  done
  [ "$(v sites)" -ge 100 ] 2>/dev/null || warn "only $(v sites) prod sites on $EDGE_POP"
  [ "$(v ip2location)" -gt 1000000 ] 2>/dev/null || warn "IP2Location DB missing on $EDGE_POP"
  if [ "$(v edgesync_result)" != success ]; then
    if is_true "$MODE_RECOVER" && ! dry; then
      if rsh "$ip" 'sudo -n systemctl start wslproxy-edge-sync.service' && \
         [ "$(rsh "$ip" 'systemctl show -p Result --value wslproxy-edge-sync.service')" = success ]; then
        act "re-ran edge-sync on $EDGE_POP (last result was $(v edgesync_result))"
      else
        warn "edge-sync on $EDGE_POP fails ($(v edgesync_result)). If bru1's IP changed, lon1's from= allowlist for edge-sync@bru1 still names the old IP."
      fi
    else
      warn "last edge-sync on $EDGE_POP: $(v edgesync_result)"
    fi
  fi
}

# wait_serving IP: poll the probes until they pass or BOOT_WAIT runs out.
# Halfway, with SSH, restart openresty once.
wait_serving() {
  local ip=$1 limit=${2:-$BOOT_WAIT} t=0 kicked=0
  while :; do
    probe_ip "$ip" && return 0
    ((t >= limit)) && return 1
    if ((kicked == 0 && t >= limit / 2)) && have_ssh; then
      kicked=1; restart_openresty "$ip" || true
    fi
    sleep 15; t=$((t+15))
  done
}

# ip_followups IP: the edge works on IP, but other config still names EXPECTED_IP.
ip_followups() {
  local ip=$1
  [ -n "$EXPECTED_IP" ] && [ "$ip" != "$EXPECTED_IP" ] || return 0
  warn "$EDGE_POP now has IP $ip, but config still names $EXPECTED_IP: lon1 /root/.ssh/authorized_keys from= for edge-sync@$EDGE_POP, nebuladns pops.$EDGE_POP.public_ipv4 on cloud001 (serve checks probe that IP), diy-tax-return-infra ansible/inventory.yml, then repo variable BRU1_EXPECTED_IP. Reserving the IP as static stops this happening again."
  return 1
}

# -------------------------------------------------------------------- main
case "$MODE" in check) MODE_RECOVER=false ;; recover) MODE_RECOVER=true ;; *) echo "MODE must be check or recover"; exit 2 ;; esac
command -v jq >/dev/null || { echo "jq is required"; exit 2; }

log "edge $EDGE_HOST pop=$EDGE_POP mode=$MODE dry_run=$DRY_RUN"
OLD_IP=$(dns_ip)
[ -n "$OLD_IP" ] || { err "no A record for $EDGE_HOST"; }
log "DNS holds ${OLD_IP:-nothing}"

# 1. probe
if [ -n "$OLD_IP" ] && probe_ip "$OLD_IP"; then
  STATUS=healthy
  cert_check "$OLD_IP"
  if have_gcp; then
    vm_describe
    if [ -n "$VM_JSON" ]; then
      vm_report
      [ "$(vm_ip)" = "$OLD_IP" ] || warn "edge answers on $OLD_IP but the VM's IP is $(vm_ip): DNS may point at someone else"
    fi
  fi
  deep_checks "$OLD_IP"
  log "edge is serving"
  ip_followups "$OLD_IP" || { STATUS=serving-ip-changed; finish 1; }
  finish 0
fi

STATUS=broken
log "edge is NOT serving on ${OLD_IP:-?}"
if ! is_true "$MODE_RECOVER"; then err "$EDGE_HOST is not serving (check mode: no action taken)"; finish 1; fi
have_gcp || { err "GCP not configured (GCP_PROJECT/GCP_ZONE/GCP_INSTANCE + credentials): cannot recover"; finish 2; }

# 2. gcp
vm_describe
if [ -z "$VM_JSON" ]; then
  err "VM $GCP_INSTANCE not found in $GCP_PROJECT/$GCP_ZONE: deleted (Spot DELETE?) or no access. Rebuild needed, see docs/runbooks/edge-recover.md"
  finish 1
fi
vm_report
S=$(vm_status)
# A VM part-way through stopping must finish before it can be started.
for _ in $(seq 30); do
  case "$S" in STOPPING|SUSPENDING) log "VM is $S, waiting"; sleep 10; vm_describe; S=$(vm_status) ;; *) break ;; esac
done
case "$S" in
  TERMINATED|STOPPED)
    if dry; then log "DRY RUN: would start $GCP_INSTANCE"; else
      # A Spot start can fail for lack of capacity (ZONE_RESOURCE_POOL_EXHAUSTED); the next hourly run retries.
      out=$(gc start 2>&1) || { err "starting $GCP_INSTANCE failed: $(tail -2 <<<"$out" | tr '\n' ' ')"; finish 1; }
      act "started VM $GCP_INSTANCE (was $S, last stop $(vm_field .lastStopTimestamp))"; fi ;;
  SUSPENDED)
    if dry; then log "DRY RUN: would resume $GCP_INSTANCE"; else
      out=$(gc resume 2>&1) || { err "resuming $GCP_INSTANCE failed: $(tail -2 <<<"$out" | tr '\n' ' ')"; finish 1; }
      act "resumed VM $GCP_INSTANCE"; fi ;;
  PROVISIONING|STAGING|REPAIRING|RUNNING) : ;;
  *) err "VM in unexpected state $S"; finish 1 ;;
esac
if ! dry; then
  wait_status RUNNING 300 || { err "VM did not reach RUNNING"; finish 1; }
fi
NEW_IP=$(vm_ip)
[ -n "$NEW_IP" ] || { err "VM has no external IP"; finish 1; }

# 3. dns
if [ "$NEW_IP" != "$OLD_IP" ]; then
  log "IP changed: ${OLD_IP:-none} -> $NEW_IP"
  repoint_dns "${OLD_IP:-0.0.0.0}" "$NEW_IP" || true
fi

# 4. serve
dry && { log "DRY RUN: probing current IP once"; probe_ip "$NEW_IP" && STATUS=healthy; finish 0; }
# A VM that was already RUNNING has booted: give it 3 minutes, not BOOT_WAIT, before a reset.
FIRST_WAIT=$BOOT_WAIT; [ "$S" = RUNNING ] && FIRST_WAIT=180
if ! wait_serving "$NEW_IP" "$FIRST_WAIT"; then
  if [ "$S" = RUNNING ] && is_true "$ALLOW_RESET"; then
    log "VM was RUNNING but not serving: resetting it"
    out=$(gc reset 2>&1) || { err "reset of $GCP_INSTANCE failed: $(tail -2 <<<"$out" | tr '\n' ' ')"; finish 1; }
    act "reset VM $GCP_INSTANCE (was RUNNING but not serving)"
    wait_status RUNNING 300 || true
    NEW_IP=$(vm_ip)
    [ "$NEW_IP" = "$(dns_ip)" ] || repoint_dns "$(dns_ip)" "$NEW_IP" || true
    wait_serving "$NEW_IP" || { err "$EDGE_HOST still not serving after reset"; deep_checks "$NEW_IP"; finish 1; }
  else
    err "$EDGE_HOST not serving ${FIRST_WAIT}s after the VM was $S -> RUNNING"
    deep_checks "$NEW_IP"; finish 1
  fi
fi

# 5. deep
STATUS=recovered
cert_check "$NEW_IP"
deep_checks "$NEW_IP"
notice "$EDGE_HOST is serving again on $NEW_IP"
# A changed IP still needs the manual follow-ups: report that as a failure.
ip_followups "$NEW_IP" || { STATUS=recovered-ip-changed; finish 1; }
finish 0
