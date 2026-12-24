# homelab-infra

Always read this import first:
@~/Code/gitlab/context-hub/CLAUDE.md

k3s cluster on two home nodes (mini PC = server, Raspberry Pi = agent) managed with Ansible and ArgoCD. The Hetzner `k3s-server` was retired and deleted on 2026-11-27. See `README.md` for the architecture diagram and CI/CD flow.

## Repo layout

- Hetzner (Storage Box, DNS zone) is not in this repo: OpenTofu project `hetzner/` in `homelab/tofu`. The Storage Box holds the **only offsite copy** of all backups (`offsite-backup` CronJob, nightly) — never remove it.
- `ansible/` — server configuration (`roles/`: `common`, `k3s_server`, `k3s_agent`, `tailscale`).
- `k8s/argocd/applications/` — one ArgoCD `Application` per deployed service. `k8s/argocd/root.yaml` is the app-of-apps that watches this directory.
- `k8s/security/external-secrets/<category>/` — one `ExternalSecret` per service, grouped by category (`auth`, `productivity`, `infrastructure`, `automation`, `backup`, `forgejo`, `security`).
- `k8s/charts/` — local Helm charts for services not available upstream.
- `k8s/values/` — standalone Helm values files referenced by ArgoCD apps.
- `scripts/` — one-off `setup-<service>.sh` bootstrap scripts (Vault secret seeding, storage provisioning, etc.) run manually, not by CI.

## Conventions

**Secrets always flow through Vault.** Never put a real secret value in a `Secret`, `ConfigMap`, or Helm `values:` block. Every service instead gets an `ExternalSecret` under `k8s/security/external-secrets/<category>/<service>-secret.yaml`, pointing at a Vault path `homelab/<k8s-namespace>/<service>-secret` via the namespace's own `vault` `SecretStore` (`kind: SecretStore`), which can only read `homelab/<namespace>/*`. A new namespace needs an entry in `k8s/security/vault-secret-stores.yaml` and `scripts/setup-vault-eso-stores.sh`. Seed the actual values into Vault with a `scripts/setup-<service>.sh` script — never inline them in the repo.

**One ArgoCD Application per service**, in `k8s/argocd/applications/<service>.yaml`: `spec.project: default`, `syncPolicy.automated: {prune: true, selfHeal: true}`, `syncOptions: [CreateNamespace=true]`. `spec.destination.namespace` is the service's k8s namespace (matches its `external-secrets` category in most cases). Always pin `targetRevision` to a real chart/tag version — never leave a placeholder.

**Ingress**: Traefik (`ingressClassName: traefik`), host `<service>.homelab.local`, TLS via the `homelab-wildcard-tls` secret (cert-manager internal CA). DNS for `*.homelab.local` is a wildcard served by the `homelab-dns` CoreDNS (`k8s/homelab-dns/`, hostNetwork on the minipc, Tailscale split DNS); new services need no DNS change.

**Never edit directly**: `kubeconfig`, `certs/**` — these are gitignored, high-blast-radius files (cluster credentials, internal CA cert). A project hook in `.claude/settings.json` blocks edits to these paths.

## Version bumps

Some versions are held with `allowedVersions` in `renovate.json`, because the app that uses them does not support newer ones yet. Renovate never lifts these limits itself. **Whenever you review or merge version bumps, also go through every `allowedVersions` rule**: its `description` says when the limit can be raised. Check that against the current upstream docs, then raise the limit or say why it stays. The list with sources is in context-hub `homelab-infra/runbooks/renovate.md` ("Zurückgehaltene Versionen"), it also covers the Forgejo repos.

## Linting

`pre-commit` runs `yamllint`, `shellcheck`, and `gitleaks` on commit — see `.pre-commit-config.yaml`. CI (`.github/workflows/lint.yml`) runs on every PR: yamllint, shellcheck, the Renovate config test (`scripts/tests/test-renovate-config.sh`), ansible-lint (config `ansible/.ansible-lint`) and kubeconform on `k8s/` plus the rendered Forgejo chart. Each job's comment has the local command. A project hook auto-runs `yamllint` on file edits when those tools are available locally.
