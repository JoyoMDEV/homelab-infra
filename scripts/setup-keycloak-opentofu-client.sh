#!/bin/bash
set -euo pipefail

# =============================================================================
#  setup-keycloak-opentofu-client.sh
#  Bootstrap for OpenTofu's access to Keycloak (repo homelab/tofu, ADR
#  context-hub homelab-infra/decisions/0005-keycloak-config-with-opentofu.md).
#  OpenTofu cannot create the client it logs in with, so this one is set up
#  here, outside of OpenTofu:
#
#  - client 'opentofu' in realm 'homelab': confidential, service account
#    only (no browser login, no password grant)
#  - service-account roles from 'realm-management': manage-realm,
#    manage-clients, manage-users, view-realm, view-clients, view-users
#
#  Writes to Vault:
#    homelab/tofu/keycloak-secret  client-id, client-secret
#
#  Uses kcadm.sh inside the Keycloak pod with the admin credentials from the
#  pod's own environment. Prints nothing secret.
#
#  IDEMPOTENT: an existing client is reused and its roles re-applied; an
#  existing Vault path is left alone.
#
#  VORAUSSETZUNGEN:
#  - kubectl konfiguriert, Keycloak und Vault laufen
#  - VAULT_TOKEN als Env-Var gesetzt
#
#  USAGE:
#    export VAULT_TOKEN="..."
#    ./scripts/setup-keycloak-opentofu-client.sh
# =============================================================================

VAULT_NS="security"
VAULT_POD="vault-0"
VAULT_PATH="homelab/tofu/keycloak-secret"
KC_NS="auth"
KC_POD="keycloak-keycloakx-0"
REALM="homelab"
CLIENT_ID="opentofu"
ROLES=(manage-realm manage-clients manage-users view-realm view-clients view-users)

: "${VAULT_TOKEN:?Bitte VAULT_TOKEN als Env-Var setzen}"

vault_kv_path_exists() {
  kubectl exec -n "$VAULT_NS" "$VAULT_POD" -- \
    env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN="$VAULT_TOKEN" \
    vault kv get "secret/$1" &>/dev/null
}

vault_kv_put() {
  local path="$1"; shift
  kubectl exec -n "$VAULT_NS" "$VAULT_POD" -- \
    env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN="$VAULT_TOKEN" \
    vault kv put "secret/${path}" "$@" >/dev/null
}

# Runs a bash snippet inside the Keycloak pod. 'kcadm' in the snippet is
# kcadm.sh, already logged in as the master-realm admin (--config has to come
# after the subcommand, hence the function). The kcadm config
# (holds a token) lives in /tmp and is deleted afterwards.
kc_run() {
  kubectl exec -i -n "$KC_NS" "$KC_POD" -- bash -s <<EOF
set -euo pipefail
kcadm() { /opt/keycloak/bin/kcadm.sh "\$@" --config /tmp/kcadm-opentofu.config; }
trap 'rm -f /tmp/kcadm-opentofu.config' EXIT
kcadm config credentials --server http://localhost:8080 --realm master \
  --user "\$KEYCLOAK_ADMIN" --password "\$KEYCLOAK_ADMIN_PASSWORD" >/dev/null 2>&1
$1
EOF
}

echo "==> Stelle Client '${CLIENT_ID}' im Realm '${REALM}' sicher..."
role_args=""
for r in "${ROLES[@]}"; do role_args+=" --rolename $r"; done

CLIENT_UUID=$(kc_run "
id=\$(kcadm get clients -r ${REALM} -q clientId=${CLIENT_ID} --fields id --format csv --noquotes)
if [ -z \"\$id\" ]; then
  id=\$(kcadm create clients -r ${REALM} -i \
    -s clientId=${CLIENT_ID} -s enabled=true -s publicClient=false \
    -s serviceAccountsEnabled=true -s standardFlowEnabled=false \
    -s directAccessGrantsEnabled=false -s implicitFlowEnabled=false \
    -s 'description=OpenTofu (homelab/tofu), managed by scripts/setup-keycloak-opentofu-client.sh')
fi
kcadm add-roles -r ${REALM} --uusername service-account-${CLIENT_ID} \
  --cclientid realm-management${role_args} >/dev/null
echo \"\$id\"
")

if [[ -z "${CLIENT_UUID}" ]]; then
  echo "    FEHLER: Keine Client-ID von kcadm erhalten."
  exit 1
fi
echo "    Client-UUID: ${CLIENT_UUID}, Rollen: ${ROLES[*]}"

if vault_kv_path_exists "${VAULT_PATH}"; then
  echo "==> Vault-Pfad ${VAULT_PATH} existiert bereits - Secret nicht neu geschrieben."
  exit 0
fi

echo "==> Lese Client-Secret aus (wird nicht ausgegeben) und schreibe nach Vault..."
CLIENT_SECRET=$(kc_run "kcadm get clients/${CLIENT_UUID}/client-secret -r ${REALM} --fields value --format csv --noquotes")
if [[ -z "${CLIENT_SECRET}" ]]; then
  echo "    FEHLER: Leeres Client-Secret."
  exit 1
fi

vault_kv_put "${VAULT_PATH}" "client-id=${CLIENT_ID}" "client-secret=${CLIENT_SECRET}"

echo ""
echo "============================================"
echo "  Fertig. Client: ${CLIENT_ID}, Vault: ${VAULT_PATH}"
echo "============================================"
