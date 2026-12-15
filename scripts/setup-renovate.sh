#!/bin/bash
set -euo pipefail

# =============================================================================
#  setup-renovate.sh
#  Writes Renovate's GitHub credentials to Vault (homelab/context-hub#86):
#
#  1. GitHub App for the GitHub run (CronJob 'renovate'):
#     GITHUB_APP_ID and GITHUB_APP_PRIVATE_KEY (the .pem downloaded from the
#     app settings) -> homelab/automation/renovate-secret.
#     The CronJob mints a 1-hour installation token from them before each
#     run. Renovate acts as the app, not as JoyoMDEV, so the admin bypass of
#     the "Main Protect" ruleset does not apply.
#  2. RENOVATE_GITHUB_COM_TOKEN for the Forgejo run (CronJob
#     'renovate-forgejo'), only to read release notes from github.com:
#     fine-grained PAT, "Public repositories (read-only)", no permissions.
#     -> homelab/automation/renovate-forgejo-secret (vault kv patch, the
#        Forgejo token RENOVATE_TOKEN there stays as it is)
#
#  The private key and the token go to vault via stdin, so they do not
#  show up in the shell history or the process list.
#
#  REQUIREMENTS:
#  - VAULT_TOKEN set as env var
#
#  USAGE:
#    export VAULT_TOKEN="..."
#    ./scripts/setup-renovate.sh <app-id> <path-to-private-key.pem>
# =============================================================================

VAULT_NS="security"
VAULT_POD="vault-0"
NAMESPACE="automation"

: "${VAULT_TOKEN:?Please set VAULT_TOKEN as env var}"
APP_ID="${1:?Usage: $0 <app-id> <path-to-private-key.pem>}"
KEY_FILE="${2:?Usage: $0 <app-id> <path-to-private-key.pem>}"

[[ "${APP_ID}" =~ ^[0-9]+$ ]] || { echo "ERROR: app id must be a number." >&2; exit 1; }
grep -Eq -- "-----BEGIN (RSA )?PRIVATE KEY-----" "${KEY_FILE}" \
  || { echo "ERROR: ${KEY_FILE} is not a PEM private key." >&2; exit 1; }

# vault_kv <put|patch> <path below secret/homelab/> <args...>, "key=-" reads stdin
vault_kv() {
  local cmd="$1" path="$2"; shift 2
  kubectl exec -i -n "$VAULT_NS" "$VAULT_POD" -c vault -- \
    env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN="$VAULT_TOKEN" \
    vault kv "$cmd" "secret/homelab/${path}" "$@" >/dev/null
}

echo ""
echo "==> 1/2 GitHub App (id ${APP_ID}, key ${KEY_FILE})"
vault_kv put automation/renovate-secret \
  "GITHUB_APP_ID=${APP_ID}" "GITHUB_APP_PRIVATE_KEY=-" < "${KEY_FILE}"
echo "    Written: homelab/automation/renovate-secret GITHUB_APP_ID, GITHUB_APP_PRIVATE_KEY"

echo ""
echo "==> 2/2 Read-only github.com token for renovate-forgejo"
read -rsp "    Token (hidden): " GH_READ_TOKEN
echo ""
[[ -n "${GH_READ_TOKEN}" ]] || { echo "ERROR: no token given." >&2; exit 1; }
printf '%s' "${GH_READ_TOKEN}" | vault_kv patch automation/renovate-forgejo-secret "RENOVATE_GITHUB_COM_TOKEN=-"
unset GH_READ_TOKEN
echo "    Written: homelab/automation/renovate-forgejo-secret RENOVATE_GITHUB_COM_TOKEN"

echo ""
echo "==> Forcing a sync of the ExternalSecrets..."
for es in renovate-secret renovate-forgejo-secret; do
  kubectl annotate externalsecret "$es" -n "${NAMESPACE}" \
    force-sync="$(date +%s)" --overwrite >/dev/null 2>&1 || \
    echo "    ($es not deployed yet, picked up on the next ArgoCD sync)"
done

echo ""
echo "Done. Delete the downloaded key file now: rm ${KEY_FILE}"
