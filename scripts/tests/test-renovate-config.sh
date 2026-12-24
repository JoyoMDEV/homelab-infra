#!/bin/bash
# Checks that Renovate actually finds the dependencies we care about with
# renovate.json (context-hub#56). Runs Renovate locally in extract-only mode:
# no token, no lookups, no PRs.
#
# Run: scripts/tests/test-renovate-config.sh   (exit 0 = all found)
# Needs: Node >= 24.23 (or 26.14) with npx on PATH (Renovate 45 requires it; with nvm:
# `nvm exec 24 scripts/tests/test-renovate-config.sh`). RENOVATE_VERSION
# should match the in-cluster Renovate (appVersion of the chart in
# k8s/argocd/applications/renovate.yaml).

set -uo pipefail

RENOVATE_VERSION="${RENOVATE_VERSION:-45.50.0}"
NPX=(npx --yes --package "renovate@${RENOVATE_VERSION}" --)
node -e 'const [a,b]=process.versions.node.split(".").map(Number); process.exit((a==24&&b>=23)||(a==26&&b>=14)?0:1)' || {
  echo "FAIL: Node >= 24.23 or >= 26.14 needed, have $(node --version)"; exit 1; }
REPO_DIR=$(cd "$(dirname "$0")/../.." && pwd)
OUT=$(mktemp)
trap 'rm -f "$OUT"' EXIT

echo "==> RE2 compatibility"
# The in-cluster Renovate uses RE2, which has no lookaround. Locally RE2 often
# fails to load ("RE2 not usable, falling back to RegExp"), and then a
# pattern with (?! ...) passes here but breaks the real run (2026-12-03).
python3 - "$REPO_DIR/renovate.json" <<'PY' || exit 1
import json, re, sys
bad = []
def walk(v, path):
    if isinstance(v, dict):
        for k, x in v.items(): walk(x, f"{path}.{k}")
    elif isinstance(v, list):
        for i, x in enumerate(v): walk(x, f"{path}[{i}]")
    elif isinstance(v, str) and re.search(r"\(\?<?[=!]", v):
        bad.append(f"{path}: {v}")
walk(json.load(open(sys.argv[1])), "renovate.json")
for b in bad: print("FAIL: lookaround is not supported by RE2:", b)
sys.exit(1 if bad else 0)
PY

echo "==> renovate-config-validator"
(cd "$REPO_DIR" && "${NPX[@]}" renovate-config-validator --strict renovate.json) || {
  echo "FAIL: renovate.json is not valid"; exit 1; }

echo "==> renovate --platform=local --dry-run=extract"
(cd "$REPO_DIR" && LOG_LEVEL=debug LOG_FORMAT=json RENOVATE_CONFIG_FILE=renovate.json \
  "${NPX[@]}" renovate --platform=local --dry-run=extract) > "$OUT" 2>&1 || {
  echo "FAIL: renovate run failed"; tail -20 "$OUT"; exit 1; }

# depName/manager pairs Renovate must find. Format: <manager>|<depName>|<file>
EXPECTED=(
  "argocd|external-secrets|k8s/argocd/applications/external-secrets.yaml"
  "regex|hashicorp/vault|k8s/argocd/applications/vault.yaml"
  "regex|velero/velero-plugin-for-aws|k8s/argocd/applications/velero.yaml"
  "regex|gotenberg/gotenberg|k8s/argocd/applications/paperless.yaml"
  "regex|ghcr.io/paperless-ngx/paperless-ngx|k8s/argocd/applications/paperless.yaml"
  "kubernetes|restic/restic|k8s/infrastructure/node-data-backup.yaml"
  "kubernetes|rclone/rclone|k8s/infrastructure/offsite-backup.yaml"
  "kubernetes|keinos/sqlite3|k8s/infrastructure/node-data-backup.yaml"
  "kubernetes|coredns/coredns|k8s/homelab-dns/deployment.yaml"
  "kubernetes|mongo|k8s/overleaf/mongo.yaml"
  "kubernetes|overleafcep/sharelatex|k8s/overleaf/overleaf.yaml"
  "argocd|cert-manager|k8s/argocd/applications/cert-manager.yaml"
  "argocd|argo-cd|k8s/argocd/applications/argocd.yaml"
  "regex|cilium|ansible/playbooks/migrate-to-cilium.yml"
  "regex|k3s-io/k3s|ansible/inventory/group_vars/all/vars.yml"
  "regex|ghcr.io/cloudnative-pg/postgresql|k8s/infrastructure/postgres-cluster.yaml"
)

python3 - "$OUT" "${EXPECTED[@]}" <<'PY'
import json, sys
log, expected = sys.argv[1], sys.argv[2:]
found = set()
for line in open(log):
    try:
        rec = json.loads(line)
    except ValueError:
        continue
    pf = rec.get("packageFiles") or rec.get("config")
    if not isinstance(pf, dict):
        continue
    for manager, files in pf.items():
        if not isinstance(files, list):
            continue
        for f in files:
            for d in f.get("deps", []) if isinstance(f, dict) else []:
                found.add((manager, d.get("depName"), f.get("packageFile")))
                if d.get("depName") == "k3s-io/k3s":
                    print("k3s currentValue:", d.get("currentValue"))
missing = []
for e in expected:
    m, dep, path = e.split("|")
    if (m, dep, path) not in found:
        missing.append(e)
print(f"found {len(found)} deps in total")
for e in expected:
    print(("MISSING " if e in missing else "ok      ") + e)
sys.exit(1 if missing else 0)
PY
