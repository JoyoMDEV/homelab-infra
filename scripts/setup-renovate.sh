#!/bin/bash
set -euo pipefail

# =============================================================================
#  setup-renovate.sh
#  Writes the two GitHub tokens Renovate needs to Vault
#  (homelab/context-hub#86):
#
#  1. RENOVATE_TOKEN for the GitHub Renovate run (CronJob 'renovate'):
#     classic PAT of the bot account (NOT JoyoMDEV: an admin's token can
#     bypass the "Main Protect" ruleset). The bot is a collaborator with
#     Write on JoyoMDEV/homelab-infra. Scopes: public_repo, workflow.
#     -> homelab/automation/renovate-secret
#  2. RENOVATE_GITHUB_COM_TOKEN for the Forgejo run (CronJob
#     'renovate-forgejo'), only to read release notes from github.com:
#     fine-grained PAT, "Public repositories (read-only)", no permissions.
#     -> homelab/automation/renovate-forgejo-secret (vault kv patch, the
#        Forgejo token RENOVATE_TOKEN there stays as it is)
#
#  The ExternalSecrets 'renovate-secret' and 'renovate-forgejo-secret'
#  (namespace automation) sync them into Kubernetes.
#
#  Tokens are read silently and passed to vault via stdin, so they do not
#  show up in the shell history or the process list.
#
#  REQUIREMENTS:
#  - VAULT_TOKEN set as env var
#
#  USAGE:
#    export VAULT_TOKEN="..."
#    ./scripts/setup-renovate.sh
# =============================================================================

VAULT_NS="security"
VAULT_POD="vault-0"
NAMESPACE="automation"

: "${VAULT_TOKEN:?Please set VAULT_TOKEN as env var}"

# vault_kv <put|patch> <path below secret/homelab/> <key>, value on stdin
vault_kv() {
  local cmd="$1" path="$2" key="$3"
  kubectl exec -i -n "$VAULT_NS" "$VAULT_POD" -c vault -- \
    env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN="$VAULT_TOKEN" \
    vault kv "$cmd" "secret/homelab/${path}" "${key}=-" >/dev/null
}

read_token() {
  local prompt="$1" token
  read -rsp "    ${prompt} (hidden): " token
  echo "" >&2
  if [[ -z "${token}" ]]; then
    echo "ERROR: no token given." >&2
    exit 1
  fi
  printf '%s' "${token}"
}

echo ""
echo "==> 1/2 Classic PAT of the Renovate bot account (public_repo, workflow)"
BOT_TOKEN=$(read_token "Bot token")
printf '%s' "${BOT_TOKEN}" | vault_kv put automation/renovate-secret RENOVATE_TOKEN
unset BOT_TOKEN
echo "    Written: homelab/automation/renovate-secret RENOVATE_TOKEN"

echo ""
echo "==> 2/2 Read-only github.com token for renovate-forgejo"
GH_READ_TOKEN=$(read_token "Read-only token")
printf '%s' "${GH_READ_TOKEN}" | vault_kv patch automation/renovate-forgejo-secret RENOVATE_GITHUB_COM_TOKEN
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
echo "Next step, trigger a manual run:"
echo "  kubectl create job renovate-test-\$(date +%s) --from=cronjob/renovate -n ${NAMESPACE}"
