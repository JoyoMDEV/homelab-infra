#!/bin/bash
set -euo pipefail

# =============================================================================
#  setup-tofu-state.sh
#  State backend for OpenTofu (repo homelab/tofu, ADR context-hub
#  homelab-infra/decisions/0005-keycloak-config-with-opentofu.md):
#
#  - Garage bucket 'tofu-state' and key 'tofu-state-key' (read+write, only on
#    that bucket)
#  - read access for the offsite backup key 'offsite-backup-reader', so the
#    bucket is part of the nightly copy to the Storage Box
#  - random passphrase for OpenTofu's state encryption
#
#  Writes to Vault:
#    homelab/tofu/state-secret  access-key-id, secret-access-key,
#                               encryption-passphrase
#
#  Prints nothing secret. The passphrase must ALSO go into the password
#  manager: without it the state cannot be decrypted.
#
#  IDEMPOTENT: if the Vault path already exists, nothing is changed.
#
#  VORAUSSETZUNGEN:
#  - kubectl konfiguriert, Garage und Vault laufen
#  - VAULT_TOKEN als Env-Var gesetzt
#
#  USAGE:
#    export VAULT_TOKEN="..."
#    ./scripts/setup-tofu-state.sh
# =============================================================================

VAULT_NS="security"
VAULT_POD="vault-0"
VAULT_PATH="homelab/tofu/state-secret"
GARAGE_NS="infrastructure"
GARAGE_POD="garage-0"
BUCKET="tofu-state"
KEY_NAME="tofu-state-key"
OFFSITE_KEY_NAME="offsite-backup-reader"

: "${VAULT_TOKEN:?Bitte VAULT_TOKEN als Env-Var setzen}"

vault_kv_path_exists() {
  kubectl exec -n "$VAULT_NS" "$VAULT_POD" -- \
    env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN="$VAULT_TOKEN" \
    vault kv get "secret/$1" &>/dev/null
}

# Values go in as JSON on stdin, never as arguments (visible in ps).
vault_kv_put_json() {
  kubectl exec -i -n "$VAULT_NS" "$VAULT_POD" -- \
    env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN="$VAULT_TOKEN" \
    vault kv put "secret/$1" - >/dev/null
}

garage_exec() {
  # Absolute path, no shell in the image.
  kubectl exec -n "${GARAGE_NS}" "${GARAGE_POD}" -- /garage "$@"
}

if vault_kv_path_exists "${VAULT_PATH}"; then
  echo "==> Vault-Pfad ${VAULT_PATH} existiert bereits - nichts zu tun."
  exit 0
fi

echo "==> Lege Garage-Bucket '${BUCKET}' an..."
garage_exec bucket create "${BUCKET}" 2>/dev/null || echo "    Bucket existiert bereits."

echo "==> Lege Access-Key '${KEY_NAME}' an..."
garage_exec key create "${KEY_NAME}" 2>/dev/null || echo "    Key existiert bereits."

echo "==> Erlaube '${KEY_NAME}' Lesen/Schreiben auf '${BUCKET}'..."
garage_exec bucket allow --read --write --key "${KEY_NAME}" "${BUCKET}"

echo "==> Erlaube '${OFFSITE_KEY_NAME}' Lesen auf '${BUCKET}' (Offsite-Backup)..."
garage_exec bucket allow --read --key "${OFFSITE_KEY_NAME}" "${BUCKET}"

echo "==> Lese Access-Key-Details aus (Secret wird nicht ausgegeben)..."
KEY_INFO=$(garage_exec key info "${KEY_NAME}" --show-secret)
ACCESS_KEY_ID=$(echo "${KEY_INFO}" | grep -i "Key ID:" | awk '{print $NF}')
SECRET_ACCESS_KEY=$(echo "${KEY_INFO}" | grep -i "Secret key:" | awk '{print $NF}')

if [[ -z "${ACCESS_KEY_ID}" ]] || [[ -z "${SECRET_ACCESS_KEY}" ]]; then
  echo "    FEHLER: Konnte Key ID/Secret nicht aus 'garage key info' parsen."
  echo "    Pruefe das Output-Format (garage-0: /garage key info ${KEY_NAME} --show-secret)"
  echo "    und passe die grep-Muster in diesem Skript an."
  exit 1
fi

PASSPHRASE=$(openssl rand -base64 32)

AK="${ACCESS_KEY_ID}" SK="${SECRET_ACCESS_KEY}" PP="${PASSPHRASE}" python3 -c '
import json, os
print(json.dumps({
    "access-key-id": os.environ["AK"],
    "secret-access-key": os.environ["SK"],
    "encryption-passphrase": os.environ["PP"],
}))
' | vault_kv_put_json "${VAULT_PATH}"

echo ""
echo "============================================"
echo "  Fertig. Bucket: ${BUCKET}, Vault: ${VAULT_PATH}"
echo ""
echo "  WICHTIG: Die Passphrase zusaetzlich im Passwortmanager ablegen."
echo "  Ohne sie ist der OpenTofu-State nicht mehr lesbar:"
echo "    kubectl exec -n ${VAULT_NS} ${VAULT_POD} -- env VAULT_ADDR=http://127.0.0.1:8200 \\"
echo "      VAULT_TOKEN=\"\$VAULT_TOKEN\" vault kv get -field=encryption-passphrase secret/${VAULT_PATH}"
echo "============================================"
