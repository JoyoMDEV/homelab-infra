#!/bin/bash
set -euo pipefail
# =============================================================================
#  setup-forgejo-oidc.sh  (homelab/context-hub#115)
#
#  Creates or updates the Forgejo auth source "keycloak" (OpenID Connect).
#  - login only for members of the Keycloak group forgejo-users
#  - members of forgejo-admins become Forgejo admins, everyone else loses
#    admin at the next login
#
#  Prerequisites:
#  - Keycloak client "forgejo" with a groups mapper (OpenTofu, homelab/tofu)
#  - its client secret in Vault: homelab/forgejo/forgejo-secret, property
#    oidc-client-secret, and the forgejo pod restarted with that env var
#
#  The client secret never leaves the pod: the command reads it from the
#  container's env FORGEJO_OIDC_CLIENT_SECRET.
#
#  USAGE: ./scripts/setup-forgejo-oidc.sh
# =============================================================================

NAME="keycloak"
DISCOVERY="https://auth.homelab.local/realms/homelab/.well-known/openid-configuration"

fj_exec() {
  kubectl -n forgejo exec deploy/forgejo -c forgejo -- sh -c "$1"
}

# shellcheck disable=SC2016 # expands inside the pod, on purpose
fj_exec 'test -n "${FORGEJO_OIDC_CLIENT_SECRET:-}"' \
  || { echo "FORGEJO_OIDC_CLIENT_SECRET is empty in the forgejo pod" >&2; exit 1; }

ID=$(fj_exec 'forgejo admin auth list' | awk -v n="${NAME}" '$2 == n {print $1}')

OPTS="--name ${NAME} --provider openidConnect --key forgejo \
  --secret \"\${FORGEJO_OIDC_CLIENT_SECRET}\" \
  --auto-discover-url ${DISCOVERY} \
  --scopes openid --scopes email --scopes profile \
  --required-claim-name groups --required-claim-value forgejo-users \
  --group-claim-name groups --admin-group forgejo-admins \
  --skip-local-2fa"

if [[ -z "${ID}" ]]; then
  fj_exec "forgejo admin auth add-oauth ${OPTS}"
  echo "auth source ${NAME} created"
else
  fj_exec "forgejo admin auth update-oauth --id ${ID} ${OPTS}"
  echo "auth source ${NAME} (id ${ID}) updated"
fi
fj_exec 'forgejo admin auth list'
