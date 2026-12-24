# Role: common

Base hardening and configuration applied to every host in the inventory.

## What this role does

- Updates apt cache and upgrades all packages
- Installs base packages (curl, git, vim, htop, ufw, fail2ban, etc.)
- Sets the timezone to `Europe/Berlin`
- Sets the hostname from `inventory_hostname`
- Hardens SSH (key-only auth, no root password login, max 3 auth tries)
- Configures UFW firewall (default deny incoming). SSH (22) and the k3s API (6443) are allowed on `tailscale0` only; rules that opened 22/6443/80/443/25565 to everyone are removed. It refuses to run if Tailscale is not up, unless `common_bootstrap_open_ports=true` (first run on a new host only). Only the firewall part: `--tags firewall`
- Allows Forgejo SSH on port 2223 via Tailscale interface only (and removes the old GitLab 2222 rule)
- Enables unattended-upgrades for automatic security patches, never with an automatic reboot
- Keeps needrestart from restarting k3s/k3s-agent after library updates
- Removes `avahi-daemon`
- Turns off WLAN power saving where set per host (minipc)
- Writes the SMART state of the disks to the node's annotations every 6 h (`smart-report.timer`), read by the `homelab-healthcheck` CronJob
- Reports a pending reboot; reboots only with `common_reboot_if_required=true` (a server reboot seals Vault)

## Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `timezone` | `Europe/Berlin` | System timezone |
| `ssh_port` | `22` | SSH port |
| `common_pod_cidr` | `10.42.0.0/16` | Pod network allowed to reach the host (k8s API, hostNetwork services); empty = no rule |
| `common_ssh_lan_cidrs` | `[]` | IPv4 networks allowed to reach SSH directly (break-glass if Tailscale is down); set in `group_vars` |
| `common_data_mounts` | `[]` | Data disks to mount (`src`, `path`, optional `fstype`), always with `nofail`. Set per host in the inventory |
| `common_wifi_powersave_off_interface` | `""` | WLAN interface to turn power saving off for (Realtek `rtw88`). Partly active at once, the module options after a reboot |
| `common_smart_expected_disks` | `0` | Number of physical disks the SMART report expects, fewer = alert; 0 = no SMART monitoring. Set per host in the inventory |
| `common_smart_max_bad_sectors` | `0` | Bad sectors tolerated per disk |
| `common_reboot_if_required` | `false` | Reboot when a reboot is pending. Off: a server reboot seals Vault, so reboots are done by hand |
| `common_bootstrap_open_ports` | `false` | First run on a new host only: keep 22/6443 open to everyone until Tailscale is up |

## Dependencies

None — this role runs first on every host.

## Usage

```yaml
- hosts: all
  roles:
    - common
```

## Tags

The role always runs in full by default. Single parts:

| Tag | What |
|-----|------|
| `firewall` | UFW rules |
| `mounts` | Data disks |
| `network` | WLAN power saving |
| `smart` | SMART report of the disks |
| `sysctl` | Unprivileged ports sysctl |
| `updates` | No automatic reboots, needrestart exclusion for k3s, no avahi (with the `tailscale` role: Tailscale auto-update) |
