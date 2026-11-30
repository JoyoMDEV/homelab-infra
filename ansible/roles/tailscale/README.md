# Role: tailscale

Installs and authenticates Tailscale on each host to form the Tailscale mesh VPN that connects cloud nodes and home nodes.

## What this role does

- Adds the official Tailscale apt repository and GPG key
- Installs the `tailscale` package
- Enables and starts `tailscaled`
- Authenticates the host with `tailscale up` using the provided auth key
- On workers: accepts Tailscale DNS
- Opens the `tailscale0` interface in UFW
- Installs `tailscale-no-podcidr.service`, which drops Tailscale traffic to the k3s pod CIDR in the iptables `raw` table. Without it Tailscale picks another node's `cilium_host` address as a direct path, which loops back through Tailscale and causes ~6 s outages every ~69 s. It sits in `raw` because ufw accepts ESTABLISHED traffic before any filter rule.
- Registers the Tailscale IP for use by subsequent roles (k3s)

## Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `tailscale_auth_key` | `{{ vault_tailscale_auth_key }}` | Tailscale auth key (from Vault) |
| `tailscale_hostname_prefix` | `k3s` | Prefix for the Tailscale hostname |
| `tailscale_blocked_pod_cidr` | `10.42.0.0/16` | k3s pod CIDR that Tailscale must not use as a peer endpoint |
| `tailscale_port` | `41641` | Tailscale's UDP port |

## Vault variables required

```yaml
vault_tailscale_auth_key: "tskey-auth-..."
```

## Dependencies

- `common` must run first (UFW must be configured)

## Usage

```yaml
- hosts: all
  roles:
    - common
    - tailscale
```

## Notes

- Auth keys should be reusable and ephemeral — generate them in the Tailscale admin panel
