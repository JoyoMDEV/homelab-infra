#!/bin/bash
set -euo pipefail

# =============================================================================
#  setup-office.sh
#  Erzeugt das gemeinsame JWT-Secret von Nextcloud und dem Euro-Office
#  Document Server und schreibt es nach Vault. Das ExternalSecret
#  'office-secret' (Namespace productivity) übernimmt es von dort.
#  Ein vorhandenes Secret bleibt unverändert.
#
#  USAGE:
#    export VAULT_TOKEN="..."
#    ./scripts/setup-office.sh
# =============================================================================

VAULT_NS="security"
VAULT_POD="vault-0"
VAULT_PATH="secret/homelab/productivity/office-secret"
NAMESPACE="productivity"

: "${VAULT_TOKEN:?Bitte VAULT_TOKEN als Env-Var setzen}"

vault_cmd() {
  kubectl exec -n "$VAULT_NS" "$VAULT_POD" -c vault -- \
    env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN="$VAULT_TOKEN" vault "$@"
}

# Bricht hier ab, wenn das Token ungültig oder Vault versiegelt ist. Sonst
# sähe das unten so aus, als gäbe es das Secret noch nicht.
vault_cmd token lookup >/dev/null

if vault_cmd kv get "$VAULT_PATH" >/dev/null 2>&1; then
  echo "==> Secret existiert schon in Vault, nichts zu tun."
else
  vault_cmd kv put "$VAULT_PATH" "jwt-secret=$(openssl rand -hex 32)" >/dev/null
  echo "==> Secret erzeugt und nach Vault geschrieben (Key: jwt-secret)."
fi

kubectl -n "$NAMESPACE" annotate externalsecret office-secret \
  force-sync="$(date +%s)" --overwrite 2>/dev/null \
  || echo "    ExternalSecret existiert noch nicht, wird beim Deploy angelegt."
