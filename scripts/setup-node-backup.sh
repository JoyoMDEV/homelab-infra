#!/bin/bash
set -euo pipefail

# =============================================================================
#  setup-node-backup.sh
#  Seeds the volume backup of the minipc (CronJob node-data-backup,
#  k8s/infrastructure/node-data-backup.yaml, context-hub#64):
#
#  - Garage bucket 'node-backups' and key 'node-backup-key' (read+write, only
#    on that bucket)
#  - read access for the offsite backup key 'offsite-backup-reader', so the
#    bucket goes to the Storage Box every night
#  - random restic repository password
#
#  Writes to Vault (values via stdin, never as arguments):
#    homelab/backup/node-backup-secret  garage-access-key-id,
#                                       garage-secret-access-key,
#                                       restic-password
#
#  Prints nothing secret. The restic password must ALSO go into the password
#  manager: without it the backup cannot be restored.
#
#  IDEMPOTENT: if the Vault path already exists, nothing is changed.
#
#  VORAUSSETZUNGEN:
#  - kubectl konfiguriert, Garage und Vault laufen
#  - VAULT_TOKEN als Env-Var gesetzt
#
#  USAGE:
#    export VAULT_TOKEN="..."
#    ./scripts/setup-node-backup.sh
# =============================================================================

VAULT_NS="security"
VAULT_POD="vault-0"
VAULT_PATH="homelab/backup/node-backup-secret"
GARAGE_NS="infrastructure"
GARAGE_POD="garage-0"
BUCKET="node-backups"
KEY_NAME="node-backup-key"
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

RESTIC_PASSWORD=$(openssl rand -base64 32)

AK="${ACCESS_KEY_ID}" SK="${SECRET_ACCESS_KEY}" RP="${RESTIC_PASSWORD}" python3 -c '
import json, os
print(json.dumps({
    "garage-access-key-id": os.environ["AK"],
    "garage-secret-access-key": os.environ["SK"],
    "restic-password": os.environ["RP"],
}))
' | vault_kv_put_json "${VAULT_PATH}"

echo ""
echo "============================================"
echo "  Fertig. Bucket: ${BUCKET}, Vault: ${VAULT_PATH}"
echo ""
echo "  WICHTIG: Das restic-Passwort zusaetzlich im Passwortmanager ablegen."
echo "  Ohne es ist das Backup nicht wiederherstellbar:"
echo "    kubectl exec -n ${VAULT_NS} ${VAULT_POD} -- env VAULT_ADDR=http://127.0.0.1:8200 \\"
echo "      VAULT_TOKEN=\"\$VAULT_TOKEN\" vault kv get -field=restic-password secret/${VAULT_PATH}"
echo "============================================"
