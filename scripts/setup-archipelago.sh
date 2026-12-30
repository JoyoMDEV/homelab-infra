#!/bin/bash
set -euo pipefail

# =============================================================================
#  setup-archipelago.sh  (homelab/context-hub#162)
#  Schreibt die Secrets des Archipelago-Trackers nach Vault. Die
#  ExternalSecrets im Namespace archipelago übernehmen sie von dort.
#  Ein vorhandenes Secret bleibt unverändert.
#
#  Fragt verdeckt ab:
#    - Client-Secret: Keycloak, Clients -> archipelago -> Credentials
#    - Forgejo-Token nur mit dem Recht read:package (zieht das Image)
#  Cookie-Secret und Upload-Token werden erzeugt. Das Upload-Token landet auch
#  im macOS-Schlüsselbund (archipelago-upload-token), für `make aktivieren`
#  in archipelago-deck.
#
#  USAGE:
#    export VAULT_TOKEN="..."
#    ./scripts/setup-archipelago.sh
# =============================================================================

VAULT_PATH="secret/homelab/archipelago/archipelago-secret"
NAMESPACE="archipelago"
KEYCHAIN="archipelago-upload-token"

: "${VAULT_TOKEN:?Bitte VAULT_TOKEN als Env-Var setzen}"

vault_cmd() {
  kubectl exec -i -n security vault-0 -c vault -- \
    env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN="$VAULT_TOKEN" vault "$@"
}

# Bricht hier ab, wenn das Token ungültig oder Vault versiegelt ist.
vault_cmd token lookup </dev/null >/dev/null

if vault_cmd kv get "$VAULT_PATH" </dev/null >/dev/null 2>&1; then
  echo "==> Secret existiert schon in Vault, nichts geändert."
else
  read -rp "Forgejo-Benutzer des Tokens: " REGISTRY_USER
  read -rsp "Forgejo-Token (read:package): " REGISTRY_TOKEN; echo
  read -rsp "Keycloak Client-Secret: " CLIENT_SECRET; echo
  for wert in "$REGISTRY_USER" "$REGISTRY_TOKEN" "$CLIENT_SECRET"; do
    [[ "$wert" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "Eingabe leer oder mit unerwarteten Zeichen" >&2; exit 1; }
  done
  UPLOAD_TOKEN=$(openssl rand -hex 32)
  printf '{"oidc-client-secret":"%s","cookie-secret":"%s","upload-token":"%s","registry-user":"%s","registry-token":"%s"}' \
    "$CLIENT_SECRET" "$(openssl rand -hex 16)" "$UPLOAD_TOKEN" "$REGISTRY_USER" "$REGISTRY_TOKEN" |
    vault_cmd kv put "$VAULT_PATH" - >/dev/null
  echo "==> Secrets nach Vault geschrieben."
  if command -v security >/dev/null; then
    security add-generic-password -U -a "$USER" -s "$KEYCHAIN" -w "$UPLOAD_TOKEN"
    echo "==> Upload-Token im Schlüsselbund gespeichert ($KEYCHAIN)."
  fi
fi

for es in archipelago-secret archipelago-registry; do
  kubectl -n "$NAMESPACE" annotate externalsecret "$es" \
    force-sync="$(date +%s)" --overwrite 2>/dev/null \
    || echo "    ExternalSecret $es existiert noch nicht, wird beim Deploy angelegt."
done
