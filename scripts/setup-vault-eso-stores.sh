#!/bin/bash
set -euo pipefail
# =============================================================================
#  setup-vault-eso-stores.sh  (homelab/context-hub#92)
#
#  Vault side of the per-namespace SecretStores
#  (k8s/security/vault-secret-stores.yaml) and of the OIDC login.
#
#  apply (default):
#    - policy ns-<ns>: read secret/homelab/<ns>/* only
#    - Kubernetes auth role eso-<ns>: ServiceAccount <ns>/vault-eso,
#      audience "vault", policy ns-<ns>
#    - OIDC role homelab-user (the default role of the UI login): only
#      members of the Keycloak group homelab-admins may log in, and the role
#      itself grants nothing beyond "default". Admin rights keep coming from
#      the external identity group homelab-admins. Before, every Keycloak
#      user got "reader" = read access to all secrets.
#
#  --cleanup (after all ExternalSecrets use the per-namespace stores):
#    - delete the Kubernetes auth role external-secrets and the policy
#      reader (both read all of Vault)
#
#  Asks for a Vault token with admin rights (input hidden). The token goes
#  to the pod via stdin, never on a command line.
#
#  USAGE:
#    ./scripts/setup-vault-eso-stores.sh
#    ./scripts/setup-vault-eso-stores.sh --cleanup
# =============================================================================

NAMESPACES=(archipelago argocd auth automation backup forgejo infrastructure overleaf productivity security)
MODE=apply
case "${1:-}" in
  "") ;;
  --cleanup) MODE=cleanup ;;
  *) echo "Usage: $0 [--cleanup]" >&2; exit 1 ;;
esac

VAULT_POD=$(kubectl -n security get pods -l app.kubernetes.io/name=vault,component=server \
  --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')
[[ -n "${VAULT_POD}" ]] || { echo "Vault pod not running" >&2; exit 1; }

read -rsp "Vault token (admin): " VAULT_TOKEN
echo

# Builds the shell script that runs inside the Vault pod.
inner_script() {
  echo 'set -eu'
  echo 'export VAULT_ADDR=http://127.0.0.1:8200'
  if [[ "${MODE}" == apply ]]; then
    for ns in "${NAMESPACES[@]}"; do
      cat <<EOF
vault policy write ns-${ns} - <<'POLICY'
path "secret/data/homelab/${ns}/*" {
  capabilities = ["read"]
}
path "secret/metadata/homelab/${ns}/*" {
  capabilities = ["list", "read"]
}
POLICY
vault write auth/kubernetes/role/eso-${ns} \
  bound_service_account_names=vault-eso \
  bound_service_account_namespaces=${ns} \
  audience=vault \
  token_policies=ns-${ns} \
  token_ttl=1h >/dev/null
echo "eso-${ns}: ok"
EOF
    done
    cat <<'EOF'
# Guard: admin rights must come from the external group homelab-admins
# (policy admin, alias on the OIDC mount). Without it, changing the role
# would lock the admins out of Vault.
grp=$(vault read -format=json identity/group/name/homelab-admins 2>/dev/null || true)
oidc_acc=$(vault auth list -format=json | sed -n '/"oidc\/"/,/accessor/p' | sed -n 's/.*"accessor": "\([^"]*\)".*/\1/p' | head -1)
if ! printf '%s' "$grp" | grep -q '"admin"' || ! printf '%s' "$grp" | grep -q "\"$oidc_acc\""; then
  echo "SKIPPED oidc role homelab-user: group homelab-admins has no admin policy or no OIDC alias" >&2
  exit 0
fi
cat > /tmp/homelab-user-role.json <<'JSON'
{
  "bound_audiences": "vault",
  "allowed_redirect_uris": [
    "https://hcvault.homelab.local/ui/vault/auth/oidc/oidc/callback",
    "https://hcvault.homelab.local/oidc/callback"
  ],
  "user_claim": "preferred_username",
  "groups_claim": "groups",
  "bound_claims": {"groups": ["homelab-admins"]},
  "token_policies": ["default"],
  "token_ttl": "8h"
}
JSON
vault write auth/oidc/role/homelab-user @/tmp/homelab-user-role.json >/dev/null
rm -f /tmp/homelab-user-role.json
echo "oidc role homelab-user: only homelab-admins, no reader policy"
EOF
  else
    cat <<'EOF'
vault delete auth/kubernetes/role/external-secrets >/dev/null && echo "role external-secrets deleted"
vault policy delete reader >/dev/null && echo "policy reader deleted"
EOF
  fi
}

# First line of stdin is the token, the rest is the script.
{ printf '%s\n' "${VAULT_TOKEN}"; inner_script; } | kubectl exec -i -n security "${VAULT_POD}" -c vault -- \
  sh -c 'read -r VAULT_TOKEN; export VAULT_TOKEN; sh -s'
