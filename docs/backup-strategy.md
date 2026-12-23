# Backup-Strategie

Dieses Dokument beschreibt die Backup-Strategie für das Homelab-Setup bestehend aus einem k3s-Cluster mit CloudNativePG, Forgejo, Keycloak und Nextcloud.

**Infrastruktur:** Ziel sind nur noch die zwei Home-Nodes, der Hetzner-Server wurde am 2026-11-27 abgebaut. Geblieben ist die Hetzner Storage Box: Sie hält die **einzige Offsite-Kopie** (siehe "Offsite") und darf nicht entfernt werden.

- `k3s-worker-minipc`: Live-Daten auf der internen SSD (PVCs, Postgres). Dazu Garage auf der 1-TB-USB-HDD (`/mnt/data`), Ziel für alle Backups (Velero, CNPG, Forgejo-Dumps, node-data).
- `k3s-worker-pi`: Seit 2026-12-14 ohne Garage. Die Platte hing bis dahin am Pi und ist nach dem Ausfall seiner SD-Karte an den minipc umgezogen (context-hub#97). Die künftige Rolle des Pi ist offen.

Live-Daten und Backups liegen damit auf demselben Rechner, aber auf getrennten Datenträgern. Das ist bewusst so: Fällt der minipc aus, lässt sich die HDD an jeden anderen Rechner hängen. Brand oder Diebstahl hätten auch vorher beide Geräte getroffen, dafür gibt es die Offsite-Kopie. Offsite: nächtlich eine verschlüsselte restic-Kopie aller Garage-Buckets auf der Hetzner Storage Box (context-hub#36, siehe "Offsite").

---

## Übersicht: Was wird gesichert?

| Komponente | Typ | Kritikalität | Sicherung |
|---|---|---|---|
| PostgreSQL (CNPG) | Datenbank | 🔴 Kritisch | ✅ Barman-Cloud-Plugin nach Garage, offsite per restic |
| Kubernetes Cluster State | K8s-Ressourcen | 🟠 Hoch | ✅ Velero (täglich 02:00, 14 Tage Retention) |
| Nextcloud, Paperless, Vault, Vaultwarden, Overleaf | Dateien auf dem minipc (Overleaf-Mongo per `mongodump`) | 🔴 Kritisch | ✅ CronJob `node-data-backup` (restic nach Garage `node-backups`, täglich 03:30), offsite per restic |
| Forgejo (Repos, Issues, SQLite) | Git-Daten | 🟠 Hoch | ✅ Nächtlicher `forgejo dump` nach Garage (`forgejo-backups`) |
| Kubernetes Secrets | Credentials | 🔴 Kritisch | ⚠️ Teilweise (Ansible Vault) |
| TLS / CA | Zertifikate | 🟡 Mittel | ⚠️ Nur im Cluster-Secret |

---

## Backup-Ebenen

### Ebene 1 – PostgreSQL ✅ Implementiert

**Architektur:**
```
CNPG + Barman-Cloud-Plugin (Sidecar im Postgres-Pod, ObjectStore garage-store)
  → WAL-Archivierung (kontinuierlich) → Garage (s3://cnpg-backups/)
  → Base-Backup (täglich 03:00)       → Garage (s3://cnpg-backups/)

```

**Details:**
- WAL-Archivierung: kontinuierlich, gzip-komprimiert
- Base-Backup: täglich 03:00 Uhr via ScheduledBackup CRD
- Retention CNPG: 30 Tage (am ObjectStore `garage-store`)
- Seit 2026-12-03 über das Barman-Cloud-Plugin (`k8s/infrastructure/postgres-objectstore.yaml`, ArgoCD-App `cnpg-plugin-barman-cloud`) statt `barmanObjectStore`, das CNPG in 1.32 entfernt. Gleicher Pfad und `serverName`, die älteren Backups bleiben nutzbar (context-hub#57).
- Offsite über die restic-Kopie der Garage-Buckets (siehe "Offsite")

**Recovery:**
```bash
# Recovery-Test ausführen (einmal pro Quartal empfohlen)
make recovery-test

# Manuellen Backup triggern. Über das Plugin: ohne method: plugin nimmt CNPG
# die alte barmanObjectStore-Methode und scheitert.
kubectl apply -f - <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: homelab-pg-manual-$(date +%s)
  namespace: infrastructure
spec:
  cluster: {name: homelab-pg}
  method: plugin
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
YAML

# Backup Status prüfen
kubectl get backup -n infrastructure
kubectl get cluster homelab-pg -n infrastructure -o jsonpath='{range .status.conditions[*]}{.type}={.status}{"\n"}{end}'
kubectl get objectstore garage-store -n infrastructure -o jsonpath='{.status.serverRecoveryWindow}'
```

**Recovery Zeit (getestet):** ~1 Minute für ~190 MB
**RPO:** ~1 Stunde (WAL-Archivierung)
**RTO:** ~5 Minuten

---

### Ebene 2 – Kubernetes Cluster State ✅ Implementiert

**Architektur:**
```
Velero (täglich 02:00)
  → Backup aller Namespaces (außer kube-system) → Garage (velero-backups/)
  → Retention: 14 Tage (ttl: 336h)

```

**Details:**
- Cluster-State (Secrets, Deployments, ConfigMaps, Services, CRDs): täglich gesichert
- PVC-Backup: nicht aktiv (k3s local-path Storage Class nicht unterstützt)
- Retention Velero: 14 Tage
- Kritische Secrets zusätzlich in Ansible Vault gesichert:
  - `homelab-ca-keypair` ✅

**Recovery:**
```bash
# Recovery-Test ausführen (einmal pro Quartal empfohlen)
make velero-recovery-test

# Manuellen Backup triggern
kubectl apply -f - <<YAML
apiVersion: velero.io/v1
kind: Backup
metadata:
  name: manual-backup
  namespace: backup
spec:
  ttl: 336h
  storageLocation: default
  excludedNamespaces:
    - kube-system
  defaultVolumesToFsBackup: false
YAML

# Backup Status prüfen
kubectl get backup.velero.io -n backup
kubectl describe backup.velero.io <name> -n backup
```

**Recovery Zeit:** ~2-5 Minuten für Cluster-State
**RPO:** ~24 Stunden
**RTO:** ~30 Minuten (neuer Cluster + Velero + Restore)

---

### Ebene 3 – Nextcloud Nutzerdaten ✅

Seit 2026-12-01 im CronJob `node-data-backup` (restic nach Garage `node-backups`, täglich 03:30) und damit auch in der nächtlichen Offsite-Kopie auf der Storage Box.

---

### Ebene 4 – Kubernetes Secrets ⚠️ Partial

**Aktuell:** Teile in Ansible Vault. Kubernetes Secrets nur im Cluster.

**Kritische Secrets die in Ansible Vault gesichert werden müssen:**
- `homelab-ca-keypair` (cert-manager Namespace)

```bash
# Secret exportieren und in Ansible Vault sichern
kubectl get secret homelab-ca-keypair -n cert-manager \
  -o jsonpath='{.data}' | python3 -m json.tool
# → Werte in ansible/inventory/group_vars/all/vault.yml eintragen
make vault-edit
```

---

## Backup-Zeitplan

| Zeit | Job | Ziel | Status |
|---|---|---|---|
| 02:00 | Velero Cluster-Backup | Garage (USB-HDD am minipc) | ✅ |
| 02:30 | Forgejo-Dump | Garage (USB-HDD am minipc) | ✅ |
| 03:00 | CNPG Base-Backup (ScheduledBackup, Plugin) | Garage (USB-HDD am minipc) | ✅ |
| 03:30 | `node-data-backup` (Vault, Vaultwarden, Paperless, Nextcloud, Overleaf) | Garage (USB-HDD am minipc) | ✅ |
| 04:30 | Offsite-Kopie aller Buckets | Hetzner Storage Box | ✅ |

---

## Bekannte Lücken (Stand 2026-12-14)

- **Offsite erst seit 2026-11 wieder.** Vorher gab es seit dem 2026-10-18 keine Kopie außerhalb des Hauses (der alte Restic-Job scheiterte am nicht eingetragenen SSH-Key). Der Restore aus der Storage Box ist im Runbook beschrieben und sollte regelmäßig geprobt werden.
- **Velero sichert keine Volume-Inhalte.** Es läuft ohne node-agent, und die Daten-PVs auf dem minipc sind `hostPath`-PVs, die Velero nicht per Dateisicherung kann. Die Lücke schließt seit 2026-12-01 der CronJob `node-data-backup` (Runbook context-hub `homelab-infra/runbooks/node-data-backup.md`); Umstellung auf `local`-PVs + Velero: context-hub#69. Overleaf ist seit 2026-12-21 dabei (Mongo-Dump plus `data/` ohne Kompilate).
- MinIO ist entfernt, die alten Backups dort sind weg. CNPG hat in Garage eine neue Backup-Linie begonnen (erstes Base-Backup am 2026-10-20).
- Die Storage Box (`hcloud_storage_box.main` in `homelab/tofu`, Projekt `hetzner/`, `prevent_destroy`) ist das Ziel der Offsite-Kopie. **Nicht entfernen.** Der frühere Nextcloud-Mount darauf ist weg, die Box selbst wird jede Nacht beschrieben.

## Notfall-Zugänge

Was bei einem Totalverlust des Homelabs nötig ist, liegt seit 2026-12-14 zusätzlich in einer **separaten KeePassXC-Datenbank außerhalb des Homelabs** (lokal auf Johannes' Mac, getrennt von Vaultwarden; context-hub#85):

- restic-Passwörter (node-data und offsite)
- Storage-Box-Login
- `ansible/.vault_password`
- Vault-Unseal-Keys und Root-Token

Das Master-Passwort dieser Datenbank liegt nicht in Vaultwarden. Hier steht bewusst nur der Ort, keine Inhalte.

---

## Monitoring

Seit 2026-12-14 meldet der CronJob `homelab-healthcheck` alle 15 Minuten an healthchecks.io, ob die Backups (node-data, offsite, Forgejo, Velero, CNPG-Basisbackup und WAL) aktuell sind. Bei einem Fehler kommt eine Mail (context-hub ADR-0006, Runbook `homelab-infra/runbooks/healthchecks-alerts.md`). Von Hand prüfen:

```bash
# Backup Status prüfen
kubectl get backup -n infrastructure
kubectl get cluster homelab-pg -n infrastructure   # ContinuousArchiving, LastBackupSucceeded in .status.conditions

# Backups im Bucket (Größe/Objekte)
kubectl exec -n infrastructure garage-0 -c garage -- /garage bucket info cnpg-backups
```

---

## Recovery-Szenarien

### Szenario A: Einzelne Datenbank korrumpiert
```bash
make recovery-test   # Verifiziert dass Backup funktioniert
# Dann CNPG Recovery auf gewünschten Zeitpunkt
```
**RTO:** ~5 Minuten | **RPO:** ~1 Stunde

### Szenario B: Kompletter Cluster-Verlust
1. Home-Nodes neu aufsetzen: `make ansible-run`
2. CNPG aus Garage/Barman-Backup wiederherstellen (setzt voraus, dass die Garage-HDD überlebt hat; bei Ausfall des minipc an einen anderen Rechner hängen)
3. Velero Cluster-State wiederherstellen

**RTO:** ~2-4 Stunden | **RPO:** ~24 Stunden

---

## Offene Punkte / ToDos

- [x] **Dateien auf dem minipc sichern**: `node-data-backup` (context-hub#64)
- [x] **Offsite-Kopie** der Garage-Buckets (context-hub#36)
- [ ] **Recovery-Tests** einmal pro Quartal: `make recovery-test`

## Offsite

CronJob `backup/offsite-backup` (`k8s/infrastructure/offsite-backup.yaml`), täglich 04:30:

1. `rclone sync` spiegelt `velero-backups`, `cnpg-backups`, `forgejo-backups`, `archive`, `tofu-state` und `node-backups` mit einem reinen Lese-Key als Dateien in das Staging-Volume `offsite-staging` (minipc-SSD).
2. `restic backup` sichert das Staging-Volume nach `sftp:<storage-box>:restic-homelab` (Port 23). Clientseitig verschlüsselt, dedupliziert, Aufbewahrung 7 täglich / 4 wöchentlich / 6 monatlich, danach `restic check`.

Zugangsdaten: Vault `homelab/backup/offsite-backup-secret`, angelegt von `scripts/setup-offsite-backup.sh`. **Das Restic-Passwort muss zusätzlich außerhalb des Clusters liegen**, sonst ist das Backup bei Totalverlust wertlos. Es liegt in der Notfall-Datenbank, siehe "Notfall-Zugänge".

Testlauf: `kubectl -n backup create job --from=cronjob/offsite-backup offsite-backup-test`

Restore: siehe context-hub `homelab-infra/runbooks/offsite-backup-restore.md`.
