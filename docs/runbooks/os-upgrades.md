# OS package upgrades on the edges

Releases do not upgrade OS packages. They install packages that are missing
and leave installed ones alone. Upgrades are a separate, planned job, one host
at a time.

## Why

lon1 went offline twice after a `libc6` upgrade:

| Date (UTC) | What upgraded `libc6` |
|---|---|
| 2026-11-22 06:52 | `unattended-upgrades` (since disabled on lon1) |
| 2026-12-16 19:00 | a `full` release (`apt upgrade` in the Ansible roles) |

Debian's `systemd` package reacts to a `libc6` upgrade by restarting
`systemd-networkd` (`libc-upgrade` trigger in `systemd.postinst`). On lon1 that
restart fails:

```
ens6: Could not fill netlink message: Operation not supported
ens6: The interface entered the failed state frequently, refusing to reconfigure it automatically.
```

Existing connections keep working until the DHCP lease (about 10 minutes)
lapses, and then the host is unreachable until it is rebooted from the IONOS
console. The needrestart override on lon1 (`50-lon1-no-networkd.conf`) does not
prevent this: the restart comes from the package script, not from needrestart.

**Cause, found and fixed 2026-12-18:** a hand-made route to the k3s origin
(`193.237.176.232`, `mtu lock 1340 advmss 1300`, set by two unit files since
Aug 2026). networkd treated it as foreign, failed to remove it on restart and
marked `ens6` failed. The route is now in networkd's own config, managed by
`diy-tax-return-infra/ansible/lon1-hardening.yml`, and a networkd restart on
lon1 was tested clean. Record:
`diy-tax-return-infra/docs/incidents/2026-12-18-lon1-networkd-foreign-route.md`.
Releases still don't upgrade OS packages, and network changes on lon1 still
belong in a failover window.

## Upgrading a host

1. Have the provider console open. Make sure the other edge is healthy and DNS
   has failed over to it.
2. Upgrade one host:

   ```bash
   cd infra/ansible
   ansible-playbook wslproxy-ops.yml -i hosts -l <host> \
     --tags base_packages -e target_env=prod -e os_upgrade_packages=true
   ```

3. Reboot it straight away, before the network drops.
4. Check `networkctl status`, `systemctl is-active openresty` and
   `https://<host>/healthz` before starting on the next host.
