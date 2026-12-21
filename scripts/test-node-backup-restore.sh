#!/bin/bash
set -euo pipefail

# =============================================================================
#  test-node-backup-restore.sh
#  Prueft, dass das Volume-Backup des minipc (CronJob node-data-backup,
#  context-hub#64) wirklich wiederherstellbar ist.
#
#  Was dieser Test macht:
#  1. Startet einen Job im Namespace backup, der den neuesten restic-Snapshot
#     aus dem Garage-Bucket node-backups in ein leeres Verzeichnis (emptyDir)
#     wiederherstellt. Die echten Daten werden NICHT beruehrt.
#  2. Prueft die wiederhergestellte Vaultwarden-DB mit PRAGMA integrity_check
#     und dass Vault-, Paperless- und Nextcloud-Daten enthalten sind.
#     Prueft, dass der Overleaf-Mongo-Dump ein lesbares gzip ist und die
#     Overleaf-History-Dateien dabei sind.
#     Prueft die k3s-Datenbank (integrity_check, Secrets verschluesselt) und
#     dass Schluessel, CA und Token dabei sind (context-hub#103).
#  3. Loescht den Job wieder.
#
#  USAGE:
#    ./scripts/test-node-backup-restore.sh
#  Exit 0 = Restore ok.
# =============================================================================

NS="backup"
JOB="node-backup-restore-test-$(date +%s)"

# shellcheck disable=SC2329 # invoked via trap
cleanup() { kubectl -n "$NS" delete job "$JOB" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT

kubectl apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: ${JOB}
  namespace: ${NS}
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 600
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      initContainers:
        - name: restore
          image: restic/restic:0.19.1
          command:
            - sh
            - -c
            - |
              set -eu
              restic snapshots --latest 1
              restic restore latest --target /restore
          env:
            - name: RESTIC_REPOSITORY
              value: s3:http://garage.infrastructure.svc.cluster.local:3900/node-backups
            - name: RESTIC_PASSWORD
              valueFrom: {secretKeyRef: {name: node-backup-secret, key: restic-password}}
            - name: AWS_ACCESS_KEY_ID
              valueFrom: {secretKeyRef: {name: node-backup-secret, key: garage-access-key-id}}
            - name: AWS_SECRET_ACCESS_KEY
              valueFrom: {secretKeyRef: {name: node-backup-secret, key: garage-secret-access-key}}
            - name: AWS_DEFAULT_REGION
              value: garage
          volumeMounts:
            - {name: restore, mountPath: /restore}
      containers:
        - name: verify
          image: keinos/sqlite3:3.53.4
          securityContext:
            runAsUser: 0
          command:
            - sh
            - -c
            - |
              set -eu
              S=/restore/storage
              fail() { echo "FAIL: \$*"; exit 1; }
              r=\$(sqlite3 /restore/staging/vaultwarden-db.sqlite3 'PRAGMA integrity_check;') || fail "vaultwarden db not readable"
              [ "\$r" = ok ] || fail "vaultwarden integrity_check: \$r"
              n=\$(sqlite3 /restore/staging/vaultwarden-db.sqlite3 'SELECT count(*) FROM users;')
              [ "\$n" -ge 1 ] || fail "vaultwarden has no users"
              [ -d "\$S/security_data-vault-0/core" ] || fail "vault core/ missing"
              [ ! -e "\$S/security_data-vault-0/audit.log" ] || fail "vault audit.log should be excluded"
              [ -d "\$S/productivity_paperless-paperless-ngx-media" ] || fail "paperless media missing"
              [ -d "\$S/productivity_nextcloud-nextcloud" ] || fail "nextcloud missing"
              [ -f "\$S/security_vaultwarden-data-vaultwarden-0/rsa_key.pem" ] || fail "vaultwarden rsa_key missing"
              gzip -t /restore/staging/overleaf-mongo.archive.gz || fail "overleaf mongo dump missing or corrupt"
              ls -d "\$S"/pvc-*_overleaf_overleaf-data/data/history >/dev/null || fail "overleaf history missing"
              K=/restore/staging/k3s
              r=\$(sqlite3 "\$K/state.db" 'PRAGMA integrity_check;') || fail "k3s db not readable"
              [ "\$r" = ok ] || fail "k3s integrity_check: \$r"
              q="SELECT count(*) FROM kine WHERE deleted=0 AND name LIKE '/registry/secrets/%'"
              total=\$(sqlite3 "\$K/state.db" "\$q")
              enc=\$(sqlite3 "\$K/state.db" "\$q AND substr(value,1,15)=CAST('k8s:enc:aescbc:' AS BLOB)")
              [ "\$total" -ge 1 ] || fail "k3s db has no secrets"
              [ "\$enc" = "\$total" ] || fail "k3s db: only \$enc of \$total secrets encrypted"
              [ -f "\$K/cred/encryption-config.json" ] || fail "k3s encryption key missing"
              [ -f "\$K/tls/server-ca.key" ] || fail "k3s CA key missing"
              [ -s "\$K/token" ] || fail "k3s token missing"
              echo "RESTORE OK: vaultwarden integrity ok, \$n user(s); vault, paperless, nextcloud, overleaf present; k3s db ok, \$total secrets encrypted, key/CA/token present"
          volumeMounts:
            - {name: restore, mountPath: /restore}
      volumes:
        - name: restore
          emptyDir: {}
EOF

echo "==> Job ${JOB} gestartet, warte auf Abschluss (max. 10 min)..."
status=timeout
for _ in $(seq 120); do
  if [[ $(kubectl -n "$NS" get job "$JOB" -o jsonpath='{.status.succeeded}') == 1 ]]; then status=ok; break; fi
  if [[ -n $(kubectl -n "$NS" get job "$JOB" -o jsonpath='{.status.failed}') ]]; then status=failed; break; fi
  # Fail fast on pods that will never start (missing secret, bad image).
  stuck=$(kubectl -n "$NS" get pods -l "job-name=$JOB" -o jsonpath='{.items[*].status.initContainerStatuses[*].state.waiting.reason} {.items[*].status.containerStatuses[*].state.waiting.reason}')
  if [[ $stuck =~ (CreateContainerConfigError|ImagePullBackOff|ErrImagePull|InvalidImageName) ]]; then status="stuck: ${BASH_REMATCH[1]}"; break; fi
  sleep 5
done

if [[ $status == ok ]]; then
  kubectl -n "$NS" logs "job/${JOB}" -c verify
  exit 0
fi
echo "==> Restore-Test FEHLGESCHLAGEN (${status}). Logs:"
kubectl -n "$NS" logs "job/${JOB}" -c restore --tail=20 2>&1 || true
kubectl -n "$NS" logs "job/${JOB}" -c verify --tail=20 2>&1 || true
exit 1
