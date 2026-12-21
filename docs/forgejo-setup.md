# Forgejo

Git hosting for the homelab; replaced GitLab in 2026-11 (see context-hub: `homelab-infra/ideas/cluster-shrink-local-only`).
Single pod, SQLite on a 20 Gi PVC, chart in `k8s/charts/forgejo`, ArgoCD app
`forgejo`, namespace `forgejo`, UI at `https://forgejo.homelab.local`.

## Erstinstallation

1. Namespace-Label/DNS: `scripts/setup-coredns.sh` erneut ausführen, damit `forgejo.homelab.local` im Cluster auflöst. Für Clients außerhalb des Clusters reicht der Wildcard-Eintrag für `*.homelab.local` in `k8s/homelab-dns`, ein eigener Eintrag ist nicht nötig.
2. Secrets nach Vault (generiert `SECRET_KEY` und `INTERNAL_TOKEN`):
   ```bash
   export VAULT_TOKEN="..."
   ./scripts/setup-forgejo.sh
   ```
3. Warten, bis der Pod läuft: `kubectl -n forgejo rollout status deploy/forgejo`.
4. Admin-User anlegen (Registrierung ist deaktiviert):
   ```bash
   kubectl exec -it -n forgejo deploy/forgejo -- forgejo admin user create \
     --admin --username <name> --email <mail> --must-change-password=false
   ```

## SSH

Git über SSH läuft über Port **2223** (`ssh://git@forgejo.homelab.local:2223/<owner>/<repo>.git`):

- Traefik-Entrypoint `forgejo-ssh` in `k8s/traefik/helmchartconfig.yaml`, gebunden an die Tailscale-IP jedes Nodes. Die HelmChartConfig synct die ArgoCD-App `traefik-config`. Jede Änderung rollt den Traefik-DaemonSet neu aus (Node für Node, kurze Unterbrechung pro Node).
- `IngressRouteTCP` `forgejo-ssh` im Chart (`templates/ssh-ingressroute.yaml`) auf den Service `forgejo`, Port 22 (Pod: 2222).
- Eigenen SSH-Key in Forgejo unter Einstellungen -> SSH-Schlüssel hinterlegen.

## Migration von GitLab (abgeschlossen 2026-11)

Alle 15 GitLab-Repos sind per Forgejo-Migrations-API importiert (mit Issues, Labels und MRs) und gegen GitLab geprüft. GitLab ist danach abgeschaltet worden. Zwei Lehren daraus:

- Der GitLab-Importer ruft die API über `clone_addr` auf, klont aber über die `http_url_to_repo`, die GitLab meldet. Forgejo muss diesem Host also per TLS vertrauen (dafür das CA-Bundle im Init-Container) und ihn in `migrations.allowedDomains` haben.
- In GitLab als „hidden“ markierte CI-Variablen gibt die API nicht heraus. Die müssen von Hand übertragen werden.

Für einen künftigen Import aus einem internen Dienst: `migrations` in `values.yaml` vorübergehend öffnen.

## Actions-Runner

`templates/runner.yaml`: ein Runner (`k8s-runner`, global für alle Repos) mit Docker-in-Docker-Sidecar, gepinnt auf `k3s-worker-minipc`. Jobs laufen als Container im dind, nicht als Kubernetes-Pods.

- Labels: `ubuntu-latest` und `docker`, beide auf `node:24-bookworm`. Weitere Labels in `values.yaml` (`runner.labels`).
- Registrierung offline: `scripts/setup-forgejo-runner.sh` registriert den Runner per `forgejo-cli actions register` und legt uuid + token in Vault ab (`homelab/forgejo/forgejo-runner-secret`). Kein State im Pod.
- Der dind-Daemon ist privileged und nur über einen Unix-Socket in einem gemeinsamen emptyDir erreichbar (kein TCP). Job-Container bekommen den Socket nicht.
- `CiliumNetworkPolicy` `forgejo-runner` (`k8s/security/network-policies/forgejo.yaml`): Jobs erreichen nur DNS, Forgejo, Traefik (443 auf den Nodes) und das Internet, nicht Vault, Garage oder die Kube-API. Andere Tailnet-Geräte zählen für Cilium vermutlich als `world` und bleiben erreichbar.
- Workflows aus Fork-PRs brauchen in Forgejo eine Freigabe. Das so lassen: Der Runner ist global und privileged.
- `/var/lib/docker` ist auf 30 Gi begrenzt (emptyDir `sizeLimit`), damit CI nicht die Platte des minipc füllt.
- MTU 1280 (Cilium über Tailscale). Jobs nutzen das Default-Bridge-Netz, damit die MTU greift.
- Homelab-CA: Der Namespace braucht das Label `homelab.local/inject-ca=true`, dann kopiert der `cert-sync`-CronJob (täglich 03:00) das Secret `homelab-ca` hinein. Jobs bekommen es unter `/etc/homelab-ca/homelab-ca.crt`, mit `NODE_EXTRA_CA_CERTS` und `http.https://forgejo.homelab.local/.sslCAInfo` für git.

## Backup

CronJob `forgejo-backup` (`templates/backup-cronjob.yaml`), täglich 02:30 UTC: `forgejo dump` (Repos, SQLite, Config, Anhänge) als `forgejo-dump-<zeit>.tar.gz` in den Garage-Bucket `forgejo-backups`, Aufbewahrung 14 Tage. Bucket und Key legt `scripts/setup-forgejo-backup.sh` an.

Testlauf: `kubectl -n forgejo create job --from=cronjob/forgejo-backup forgejo-backup-test`

Wiederherstellen (getestet am 2026-12-21 im DR-Probelauf, context-hub#104):

1. `kubectl -n forgejo scale deploy forgejo forgejo-runner --replicas=0`
2. Einen Pod mit dem PVC `forgejo-data` an `/var/lib/gitea` und dem Dump starten (ein Image mit `sqlite3`, z. B. `keinos/sqlite3`, als root). Darin:

   ```bash
   tar -xzf forgejo-dump-*.tar.gz -C /tmp/x
   G=/var/lib/gitea
   cp -a /tmp/x/data/. $G/
   mkdir -p $G/git/repositories $G/config
   cp -a /tmp/x/repos/. $G/git/repositories/
   cp /tmp/x/app.ini $G/config/app.ini     # /etc/gitea ist subPath config des PVC
   # die mitkopierte Live-DB (mit -wal/-shm) durch den konsistenten SQL-Dump ersetzen
   rm -f $G/data/gitea.db*
   sqlite3 $G/data/gitea.db < /tmp/x/forgejo-db.sql
   chown -R 1000:1000 $G
   ```

3. Forgejo (und den Runner) wieder auf 1 skalieren, dann `forgejo admin user list` und `git fsck` in einem Repo.

Die Konfiguration liegt im selben PVC wie die Daten: Ohne Restore startet Forgejo nicht nur leer, sondern ohne `app.ini`. Ablauf im Zusammenhang: context-hub-Runbook `homelab-infra/runbooks/bare-metal-restore.md`, Schritt 7.

Offsite: Garage liegt auf demselben minipc wie Forgejo. Der nächtliche `offsite-backup`-CronJob kopiert den Bucket `forgejo-backups` mit allen anderen Buckets auf die Hetzner Storage Box (restic, siehe `docs/backup-strategy.md`).
