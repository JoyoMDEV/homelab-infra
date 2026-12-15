# Role: k3s_server

Installs and configures k3s as a single-node control plane. The cluster communicates exclusively over the Tailscale mesh VPN; Cilium is the CNI.

## What this role does

- Writes `/etc/rancher/k3s/config.yaml` (0600) with all server options, and a systemd drop-in (`k3s.service.d/10-config.conf`) that starts `k3s server` without flags. The config file is the only source of options, also on hosts that were installed with flags.
- Options in the config: node IP and TLS SAN on the Tailscale IP, `flannel-backend: none` and `disable-network-policy` (Cilium does both), `servicelb` disabled, kubeconfig mode 0600, node labels, a separate **agent token**, **Secrets encryption** and a Kubernetes **API audit log**.
- Writes the audit policy (`/etc/rancher/k3s/audit-policy.yaml`). Secrets are logged at Metadata level only; reads of other resources are not logged.
- Installs k3s via the official install script on a fresh host.
- Removes leftovers from when the minipc was an agent of the Hetzner server (`k3s-agent.service`, `k3s-agent-uninstall.sh`).
- Restarts k3s when the config changes (the API is unavailable for a few seconds, workloads keep running).
- Fetches the kubeconfig and rewrites the server address to the Tailscale IP.

## Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `k3s_server_version` | `{{ k3s_version }}` | Pinned k3s version |
| `k3s_server_disable` | `[servicelb]` | k3s components to disable |
| `k3s_server_node_labels` | `[role=server, location=…]` | Node labels, set per host in the inventory |
| `k3s_server_agent_token` | `{{ vault_k3s_agent_token }}` | Secret part of the agent join token |
| `k3s_server_secrets_encryption` | `true` | Encrypt Secrets in the datastore |
| `k3s_server_audit_log_path` | `/var/lib/rancher/k3s/server/logs/audit.log` | API audit log |
| `k3s_server_audit_log_maxage` / `_maxbackup` / `_maxsize` | `30` / `10` / `100` | Rotation: days, files, MB per file |

## Vault variables required

```yaml
vault_k3s_agent_token: "..."  # openssl rand -hex 32
```

The **server token** (`/var/lib/rancher/k3s/server/token`) stays on the server and is not in Ansible. It is full cluster admin and decrypts the bootstrap data; keep a copy offline together with the datastore backups.

## Tokens

- Agents join with the agent token, `K10<sha256 of server-ca.crt>::node:<vault_k3s_agent_token>`. It cannot be used to join as a server. The `k3s_agent` role builds it.
- Rotate the server token: `k3s token rotate --new-token "$(openssl rand -hex 32)"` on the server, then restart k3s. Datastore backups taken before need the old token.
- Rotate the agent token: change `vault_k3s_agent_token`, run this role (restarts k3s), then the `k3s_agent` role.

## Secrets encryption on an existing server

`secrets-encryption: true` alone does not encrypt an existing datastore. One-time procedure (k3s docs, "Enable Secrets Encryption on an Existing Cluster"), on the server:

1. `k3s secrets-encrypt status` → `Disabled, no configuration file found`
2. `k3s secrets-encrypt enable`
3. Run this role (config with `secrets-encryption: true`, restarts k3s)
4. `k3s secrets-encrypt status` → stage `start`, `All hashes match`
5. `k3s secrets-encrypt rotate-keys`, then `systemctl restart k3s`
6. `k3s secrets-encrypt status` → `Enabled`, stage `reencrypt_finished`

The key is in `/var/lib/rancher/k3s/server/cred/encryption-config.json`. A datastore backup without it cannot be read.

## Dependencies

- `common` — base packages and UFW
- `tailscale` — Tailscale IP must be available before k3s installation

## Output

After the role runs, the kubeconfig is written to `kubeconfig` in the repo root with the Tailscale IP as the server address. Set `KUBECONFIG` or copy it to `~/.kube/config`.
