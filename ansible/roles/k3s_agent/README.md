# Role: k3s_agent

Installs k3s as a worker node and joins it to the existing control plane over the Tailscale mesh VPN.

## What this role does

- Writes `/etc/rancher/k3s/config.yaml` (0600) with server URL, join token, node IP, labels and taints, and a systemd drop-in (`k3s-agent.service.d/10-config.conf`) that starts `k3s agent` without flags. The token is not in the unit file anymore, which is world-readable.
- Builds the join token from the server's CA (`K10<sha256 of server-ca.crt>::node:<vault_k3s_agent_token>`): the agent token, which cannot be used to join as a server.
- Installs k3s via the official install script in agent mode on a fresh host
- Connects to the k3s server via Tailscale IP on port 6443
- Labels the node with `role=worker` and `location` (cloud or home)
- Waits until the node appears as Ready in the cluster

## Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `k3s_agent_version` | `{{ k3s_version }}` | Pinned k3s version, must match the server |
| `k3s_agent_server_url` | `https://<tailscale-ip-of-server>:6443` | k3s API server URL |
| `k3s_agent_token_secret` | `{{ vault_k3s_agent_token }}` | Secret part of the agent token, same value as in `k3s_server` |
| `k3s_agent_extra_labels` | `[]` | Extra node labels (`key=value`), set per host in the inventory |
| `k3s_agent_taints` | `[]` | Node taints (`key=value:Effect`), set per host in the inventory |

## Vault variables required

```yaml
vault_k3s_agent_token: "..."  # openssl rand -hex 32, shared with the k3s_server role
```

## Dependencies

- `common` — base packages and UFW
- `tailscale` — Tailscale IP must be available and the node must be reachable from the server
- `k3s_server` must have run on the server host before agents can join

## Usage

```yaml
- hosts: workers
  roles:
    - common
    - tailscale
    - k3s_agent
```

## Notes

- Home nodes (`location=home`) join via Tailscale — no public IP needed
- The `k3s_agent_server_url` is automatically derived from the server's Tailscale IP via `hostvars`
- Labels and taints are applied when the node registers. To change them on an existing node, use `kubectl label`/`kubectl taint` as well.
