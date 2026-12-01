#!/bin/bash
# Tests for setup-tofu-state.sh and setup-keycloak-opentofu-client.sh.
# Hermetic: a stub `kubectl` first in PATH logs every call's arguments and
# fakes Vault, Garage and Keycloak; nothing touches the cluster.
#
# Run: scripts/tests/test-tofu-setup-scripts.sh   (exit 0 = all passed)

set -uo pipefail

SCRIPTS=$(cd "$(dirname "$0")/.." && pwd)
PASSED=0
FAILED=0
pass() { echo "PASS $1"; PASSED=$((PASSED + 1)); }
fail() { echo "FAIL $1: $2"; FAILED=$((FAILED + 1)); }

KC_SECRET="kc-secret-Zx81"
GARAGE_SECRET="garage-secret-Qp27"

# $1 = "exists" if the Vault path should already exist.
make_sandbox() {
  SB=$(mktemp -d)
  mkdir -p "$SB/bin"
  cat > "$SB/bin/kubectl" <<EOF
#!/bin/bash
echo "\$*" >> "$SB/argv.log"
case "\$*" in
  *"vault kv get"*) [[ "${1:-}" == exists ]] && exit 0 || exit 2 ;;
  *"vault kv put"*) cat > "$SB/vault-put.stdin" ;;
  *"bash -s"*) if grep -q client-secret; then echo "$KC_SECRET"; else echo "uuid-1234"; fi ;;
  *"key info"*) printf 'Key ID: GKabc\nSecret key: $GARAGE_SECRET\n' ;;
  *) : ;;
esac
EOF
  chmod +x "$SB/bin/kubectl"
}

run_script() { # script name
  (cd "$SB" && VAULT_TOKEN=x PATH="$SB/bin:$PATH" "$SCRIPTS/$1") >"$SB/out.log" 2>&1
}

test_client_secret_written_even_if_vault_path_exists() {
  make_sandbox exists
  run_script setup-keycloak-opentofu-client.sh; local rc=$?
  if [[ $rc -eq 0 ]] && grep -q "$KC_SECRET" "$SB/vault-put.stdin" 2>/dev/null; then pass "${FUNCNAME[0]}"
  else fail "${FUNCNAME[0]}" "rc=$rc, secret not written to Vault; out: $(tail -2 "$SB/out.log")"; fi
  rm -rf "$SB"
}

test_client_secret_not_in_argv() {
  make_sandbox
  run_script setup-keycloak-opentofu-client.sh; local rc=$?
  if [[ $rc -eq 0 ]] && ! grep -q "$KC_SECRET" "$SB/argv.log" && grep -q client-id "$SB/vault-put.stdin" 2>/dev/null; then pass "${FUNCNAME[0]}"
  else fail "${FUNCNAME[0]}" "rc=$rc, secret in argv or not written via stdin"; fi
  rm -rf "$SB"
}

test_state_secrets_not_in_argv() {
  make_sandbox
  run_script setup-tofu-state.sh; local rc=$?
  local stdin_ok=0
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert {"access-key-id","secret-access-key","encryption-passphrase"} <= d.keys() and len(d["encryption-passphrase"]) >= 32' "$SB/vault-put.stdin" 2>/dev/null && stdin_ok=1
  if [[ $rc -eq 0 && $stdin_ok -eq 1 ]] && ! grep -qE "$GARAGE_SECRET|encryption-passphrase=" "$SB/argv.log"; then pass "${FUNCNAME[0]}"
  else fail "${FUNCNAME[0]}" "rc=$rc stdin_ok=$stdin_ok argv: $(grep 'kv put' "$SB/argv.log")"; fi
  rm -rf "$SB"
}

test_client_secret_written_even_if_vault_path_exists
test_client_secret_not_in_argv
test_state_secrets_not_in_argv

echo "$PASSED passed, $FAILED failed"
[[ $FAILED -eq 0 ]]
