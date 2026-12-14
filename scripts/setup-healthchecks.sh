#!/bin/bash
set -euo pipefail

# =============================================================================
#  setup-healthchecks.sh
#  Schreibt den healthchecks.io Ping-Key nach Vault. Das ExternalSecret
#  'healthchecks-secret' (Namespace infrastructure) übernimmt von dort die
#  Pflege des Kubernetes Secrets für den CronJob 'homelab-healthcheck'
#  (k8s/infrastructure/homelab-healthcheck.yaml, context-hub#84).
#
#  Ping-Key erzeugen: healthchecks.io → Projekt → Settings → "Ping Key" →
#  "Create Ping Key". Der Key erlaubt nur Pings an dieses Projekt, kein Lesen
#  oder Ändern von Checks.
#
#  VORAUSSETZUNGEN:
#  - VAULT_TOKEN als Env-Var gesetzt
#
#  USAGE:
#    export VAULT_TOKEN="..."
#    ./scripts/setup-healthchecks.sh
# =============================================================================

VAULT_NS="security"
VAULT_POD="vault-0"
VAULT_PATH="infrastructure/healthchecks-secret"
NAMESPACE="infrastructure"

: "${VAULT_TOKEN:?Bitte VAULT_TOKEN als Env-Var setzen}"

vault_kv_put() {
  local path="$1"; shift
  kubectl exec -n "$VAULT_NS" "$VAULT_POD" -c vault -- \
    env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN="$VAULT_TOKEN" \
    vault kv put "secret/homelab/${path}" "$@" >/dev/null
}

echo ""
echo "============================================"
echo "  healthchecks.io – Vault Secret Setup"
echo "============================================"
echo ""

echo "==> healthchecks.io Ping-Key"
echo "    healthchecks.io → Projekt → Settings → Ping Key → Create Ping Key"
echo ""
read -rsp "    Ping-Key eingeben (wird nicht angezeigt): " PING_KEY
echo ""

if [[ -z "${PING_KEY}" ]]; then
  echo "FEHLER: Kein Ping-Key angegeben."
  exit 1
fi

echo ""
echo "==> Schreibe Ping-Key nach Vault ('homelab/${VAULT_PATH}')..."
vault_kv_put "${VAULT_PATH}" "ping-key=${PING_KEY}"
echo "    Geschrieben mit Key: ping-key"

echo ""
echo "==> ExternalSecret sofort synchronisieren (falls schon deployt)..."
kubectl -n "${NAMESPACE}" annotate externalsecret healthchecks-secret \
  force-sync="$(date +%s)" --overwrite 2>/dev/null \
  || echo "    ExternalSecret existiert noch nicht, wird beim Deploy angelegt."

echo ""
echo "Fertig."
