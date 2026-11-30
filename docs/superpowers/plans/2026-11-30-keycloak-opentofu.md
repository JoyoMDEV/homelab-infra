# Keycloak-Konfiguration mit OpenTofu: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Die bestehende Keycloak-Konfiguration (Realm `homelab`) aus einem privaten Forgejo-Repo mit OpenTofu verwalten, ohne dass ein Login bricht, und danach die Altlasten entfernen.

**Architecture:** Neues Repo `homelab/tofu` mit Root-Modul `keycloak/`. State per S3-Backend in Garage (Bucket `tofu-state`), verschlüsselt mit OpenTofus State-Verschlüsselung. Der Wrapper `tofu.sh` öffnet einen `kubectl port-forward` auf Garage und lädt alle Zugangsdaten aus Vault in Umgebungsvariablen. Bestehende Objekte werden per `import {}` und `-generate-config-out` übernommen.

**Tech Stack:** OpenTofu 1.12, Provider `keycloak/keycloak` 5.11.0, Garage (S3), Vault (KV unter `secret/`), Bash, `kubectl`.

**Spec:** context-hub `homelab-infra/decisions/0005-keycloak-config-with-opentofu.md` (accepted). Tracking: `homelab/context-hub#43`.

## Global Constraints

- Keine Secrets in Git, weder in `homelab-infra` noch in `homelab/tofu`. Vault-Schreibbefehle führt Johannes selbst aus. Skripte geben nichts Geheimes aus.
- Provider-Version exakt gepinnt: `version = "5.11.0"`, `required_version = "~> 1.12"`.
- Der Provider unterstützt offiziell nur Keycloak 26.6 bis 26.8. Im Cluster läuft 26.5.6. Scheitert `init`/`plan`/`import` an der Version, wird **gestoppt** und erst Keycloak aktualisiert (separate Arbeit, nicht Teil dieses Plans).
- Garage bleibt ohne Ingress. Zugriff nur über `kubectl port-forward -n infrastructure svc/garage 3900:3900`.
- Die State-Verschlüsselung ist erzwungen (`enforced = true`): Unverschlüsselter State darf nie geschrieben werden.
- Client-Secrets bestehender Clients werden nie im Code gesetzt und dürfen sich nie ändern.
- Vault-Pfade: `secret/homelab/tofu/state-secret` (`access-key-id`, `secret-access-key`, `encryption-passphrase`) und `secret/homelab/tofu/keycloak-secret` (`client-id`, `client-secret`).
- Keycloak-URL `https://auth.homelab.local`, Realm `homelab`. CA: `homelab-infra/certs/homelab-ca.crt` (lokal, gitignored, nur lesen).

## Review Focus

1. `tofu.sh` wird mit Ctrl-C abgebrochen → der Port-Forward darf nicht weiterlaufen (Task 3).
2. Port 3900 ist schon belegt → `tofu.sh` bricht mit einer klaren Meldung ab, statt gegen einen falschen Dienst zu laufen (Task 3).
3. Passphrase fehlt oder ist falsch → `tofu` bricht ab und schreibt nichts, schon gar keinen unverschlüsselten State (Task 3).
4. Die generierte Konfiguration enthält `client_secret`-Werte → sie dürfen nie committet werden (Task 4).
5. Jemand hat in der UI etwas geändert → `plan` zeigt die Abweichung. Ein blindes `apply` würde sie zurückdrehen, das steht im Runbook (Task 6).

---

### Task 1: Garage-Bucket und Key für den State (homelab-infra)

**Files:**
- Create: `scripts/setup-tofu-state.sh` (Muster: `scripts/setup-garage-backups.sh`, gleiche Helfer `garage_exec`, `vault_kv_put`)
- Modify: `k8s/infrastructure/offsite-backup.yaml:59` (Bucket-Liste um `tofu-state` erweitern)

**Interfaces:**
- Produces: Bucket `tofu-state`, Garage-Key `tofu-state-key` (read+write nur auf `tofu-state`), Vault `secret/homelab/tofu/state-secret` mit `access-key-id`, `secret-access-key`, `encryption-passphrase` (`openssl rand -base64 32`). Der bestehende Offsite-Key `offsite-backup-reader` bekommt `--read` auf `tofu-state`.

- [ ] **Step 1:** Skript schreiben: idempotent wie das Vorbild (Vault-Pfad existiert → nichts tun). Am Ende gibt es den Hinweis aus, die Passphrase zusätzlich im Passwortmanager abzulegen. Ausgegeben wird sie nicht.
- [ ] **Step 2:** `shellcheck scripts/setup-tofu-state.sh` → keine Befunde.
- [ ] **Step 3:** In `offsite-backup.yaml` `tofu-state` in die Schleife `for b in velero-backups cnpg-backups forgejo-backups archive` aufnehmen. `yamllint` → ok.
- [ ] **Step 4:** Johannes führt das Skript aus (`VAULT_TOKEN` gesetzt). Prüfen: `kubectl exec -n infrastructure garage-0 -c garage -- /garage bucket info tofu-state` zeigt beide Keys (`tofu-state-key` RW, `offsite-backup-reader` R).
- [ ] **Step 5:** Branch, Commit `feat(tofu): add Garage bucket for OpenTofu state`, PR (gh mit `GH_TOKEN=$(gh auth token --user JoyoMDEV)`).

### Task 2: Keycloak-Client `opentofu` (homelab-infra)

**Files:**
- Create: `scripts/setup-keycloak-opentofu-client.sh`

**Interfaces:**
- Produces: Client `opentofu` im Realm `homelab` (confidential, `serviceAccountsEnabled=true`, `standardFlowEnabled=false`, `directAccessGrantsEnabled=false`). Service-Account-Rollen aus dem Client `realm-management`: `manage-realm`, `manage-clients`, `manage-users`, `view-realm`, `view-clients`, `view-users`. Secret in Vault `secret/homelab/tofu/keycloak-secret` (`client-id=opentofu`, `client-secret`).

- [ ] **Step 1:** Skript schreiben: `kcadm.sh` im Pod `auth/keycloak-keycloakx-0`, Anmeldung mit `KEYCLOAK_ADMIN`/`KEYCLOAK_ADMIN_PASSWORD` aus der Pod-Umgebung, Konfiguration nach `/tmp` im Pod (`--config /tmp/kcadm.config`, am Ende löschen). Idempotent: Client existiert schon → nur die Rollen sicherstellen. Das Secret wird ohne Ausgabe direkt nach Vault geschrieben.
- [ ] **Step 2:** `shellcheck` → keine Befunde.
- [ ] **Step 3:** Johannes führt das Skript aus. Prüfen: Ein Token-Request mit Client-Credentials gegen `https://auth.homelab.local/realms/homelab/protocol/openid-connect/token` liefert `access_token` (Secret aus Vault, nicht ausgeben).
- [ ] **Step 4:** Commit `feat(keycloak): add opentofu service-account client` (im Branch/PR aus Task 1 oder eigenem PR).

### Task 3: Repo `homelab/tofu` mit Wrapper und leerem Keycloak-Root-Modul

**Files (neues Repo, privat, `fj repo create homelab/tofu --private`):**
- Create: `README.md`, `.gitignore` (`.terraform/`, `*.tfstate*`, `*.tfvars`, `generated*.tf`, `crash.log`)
- Create: `tofu.sh`
- Create: `keycloak/versions.tf` (Provider-Pin, `required_version`), `keycloak/backend.tf`, `keycloak/encryption.tf`, `keycloak/provider.tf`, `keycloak/variables.tf`, `.terraform.lock.hcl` (committen)
- Test: `tests/tofu-sh.bats`, oder ein Bash-Skript `tests/test-tofu-sh.sh`, falls `bats` fehlt

**Interfaces:**
- Produces: `./tofu.sh <projekt> <tofu-args...>`, zum Beispiel `./tofu.sh keycloak plan`. Erwartet `VAULT_TOKEN` und `KUBECONFIG`, setzt `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `TF_VAR_state_passphrase`, `TF_VAR_keycloak_client_id`, `TF_VAR_keycloak_client_secret`, `TF_VAR_keycloak_ca_cert` (Pfad, Default `~/Code/github/homelab-infra/certs/homelab-ca.crt`). Exit-Code = Exit-Code von `tofu`.
- Backend: `s3`, `bucket = "tofu-state"`, `key = "keycloak/terraform.tfstate"`, `region = "garage"`, `endpoints = { s3 = "http://localhost:3900" }`, `use_path_style = true`, `skip_credentials_validation`, `skip_region_validation`, `skip_requesting_account_id`, `skip_metadata_api_check`, `skip_s3_checksum = true`. Locking: `use_lockfile = true`.
- Verschlüsselung: `key_provider "pbkdf2" "main" { passphrase = var.state_passphrase }`, `method "aes_gcm" "main"`, `state { method = method.aes_gcm.main, enforced = true }`, `plan` ebenso.
- Provider: `client_id`, `client_secret` aus Variablen, `url = "https://auth.homelab.local"`, `realm = "homelab"`, `root_ca_certificate = file(var.keycloak_ca_cert)`.

- [ ] **Step 1: Tests schreiben** für `tofu.sh`:
  - `test_requires_vault_token`: Ohne `VAULT_TOKEN` endet das Skript mit Exit ≠ 0 und Meldung `VAULT_TOKEN`.
  - `test_unknown_project`: `./tofu.sh nope plan` endet mit Exit ≠ 0 und `Unbekanntes Projekt`.
  - `test_port_in_use`: Ein Dummy-Listener auf 3900 (`nc -l 3900 &`) führt zu Exit ≠ 0 mit `Port 3900 belegt`. Es wird kein `kubectl` aufgerufen (mit `PATH`-Stub prüfen).
  - `test_cleanup_on_interrupt`: Mit `kubectl`-Stub (schläft) und `tofu`-Stub (schläft) bekommt das Skript `SIGINT`. Danach läuft kein Stub-`kubectl`-Prozess mehr.
- [ ] **Step 2:** Tests ausführen → alle FAIL.
- [ ] **Step 3:** `tofu.sh` implementieren: `set -euo pipefail`, Prüfungen in der Reihenfolge der Tests, Port-Forward im Hintergrund, `trap 'kill $pf_pid' EXIT INT TERM`, warten bis `localhost:3900` antwortet (max. 15 s), Vault-Werte per `kubectl exec -n security vault-0 -- env VAULT_TOKEN=… vault kv get -field=… secret/homelab/tofu/…` lesen (keine Ausgabe), `tofu -chdir=<projekt> "$@"`.
- [ ] **Step 4:** Tests → PASS. `shellcheck tofu.sh` → keine Befunde.
- [ ] **Step 5:** Keycloak-Modul anlegen (Dateien oben), ohne Ressourcen. `tofu fmt -check -recursive` → ok.
- [ ] **Step 6:** `./tofu.sh keycloak init` → `Successfully configured the backend "s3"`. `./tofu.sh keycloak plan` → `No changes.` Prüfen, dass der State verschlüsselt ist: `./tofu.sh keycloak apply` (leer) schreibt den State. Ein Download über den Port-Forward (`curl --aws-sigv4 "aws:amz:garage:s3" --user "$AWS_ACCESS_KEY_ID:$AWS_SECRET_ACCESS_KEY" http://localhost:3900/tofu-state/keycloak/terraform.tfstate`) zeigt JSON mit `"encrypted_data"` und kein `"resources"`.
- [ ] **Step 7:** Commit `feat: OpenTofu wrapper and empty keycloak root module` und push nach `homelab/tofu` (`ssh://git@forgejo.homelab.local:2223/homelab/tofu.git`).

### Task 4: Bestehende Keycloak-Objekte importieren

**Files:**
- Create: `keycloak/imports.tf` (nur `import {}`-Blöcke, wird nach erfolgreichem Import gelöscht)
- Create: `keycloak/realm.tf`, `keycloak/clients.tf`, `keycloak/groups.tf`, `keycloak/users.tf`

**Interfaces:**
- Consumes: `./tofu.sh` aus Task 3.
- Produces: Ressourcen-Namen = Keycloak-Namen in snake_case, zum Beispiel `keycloak_openid_client.argocd`, `keycloak_group.argocd_admins`, `keycloak_user.jmoseler`.

- [ ] **Step 1:** Bestand auflisten (nur lesen, `kcadm.sh get` im Pod): Realm-Einstellungen, alle Clients außer den Keycloak-eigenen (`account`, `account-console`, `admin-cli`, `broker`, `realm-management`, `security-admin-console`) und `opentofu`. Dazu die Protocol-Mapper dieser Clients, eigene Client-Scopes, Gruppen mit Mitgliedern und Rollen, Benutzer `jmoseler`, Identity-Provider. Liste mit IDs nach `imports.tf` übertragen. Import-IDs je Ressourcentyp im Abschnitt „Import“ der Provider-Doku zu 5.11.0 nachschlagen (Muster meist `homelab/<id>`, zum Beispiel Client `homelab/<client-uuid>`). Nicht raten: Ein Import mit falscher ID schlägt fehl, ändert aber nichts.
- [ ] **Step 2:** `./tofu.sh keycloak plan -generate-config-out=generated.tf`. Die generierten Blöcke auf die Dateien aus „Files“ verteilen. Dabei entfernen: jedes `client_secret`, berechnete Attribute, die `plan` als nicht setzbar meldet, und Defaults, die nichts ändern. `generated.tf` löschen.
- [ ] **Step 3:** Secret-Check: `grep -rniE "client_secret|password|secret\s*=" keycloak/*.tf` → nur Variablen-Referenzen in `provider.tf`.
- [ ] **Step 4:** `./tofu.sh keycloak plan` → nur `import`-Aktionen, `0 to add, 0 to change, 0 to destroy`. Solange Änderungen angezeigt werden, die Konfiguration anpassen, bis `plan` sauber ist. Bei `client_secret`-Diffs `lifecycle { ignore_changes = [client_secret] }` setzen.
- [ ] **Step 5:** `./tofu.sh keycloak apply` (nur Importe). Danach `plan` → `No changes.`
- [ ] **Step 6:** Logins prüfen (Johannes): ArgoCD, Nextcloud, Paperless per Keycloak-SSO. Alle funktionieren.
- [ ] **Step 7:** `imports.tf` löschen, `plan` → `No changes.`, Commit `feat(keycloak): import existing realm configuration`, push.

### Task 5: Altlasten entfernen

**Files:**
- Modify: `keycloak/clients.tf`, `keycloak/groups.tf` (Blöcke für `gitlab`, `coder`, `gitlab-admins`, `grafana-admins`, `homarr-admins`, `nocodb-admins` entfernen, falls in Task 4 importiert; sonst vorher importieren)

- [ ] **Step 1:** Prüfen, dass keine App diese Clients oder Gruppen noch nutzt: `grep -rn "gitlab\|coder\|grafana-admins\|homarr-admins\|nocodb-admins" ~/Code/github/homelab-infra/k8s` → keine OIDC-Konfiguration verweist darauf.
- [ ] **Step 2:** Blöcke entfernen. `./tofu.sh keycloak plan` → genau 6 `destroy`, sonst nichts.
- [ ] **Step 3:** `apply`, danach `plan` → `No changes.` Logins aus Task 4 Step 6 erneut prüfen.
- [ ] **Step 4:** Commit `chore(keycloak): remove leftover clients and groups`, push.

### Task 6: Doku und Abschluss

**Files:**
- Modify: `homelab-infra/docs/keycloak-setup.md`, `homelab-infra/docs/group-management.md` (UI-Klickanleitungen durch Verweis auf `homelab/tofu` ersetzen. Bootstrap, also Realm-Erstellung und Admin-Passwort, bleibt drin.)
- Create: context-hub `homelab-infra/runbooks/opentofu.md` (nummerierte Schritte: Voraussetzungen, `./tofu.sh keycloak plan/apply`, Umgang mit Abweichungen aus der UI, Wiederherstellung mit Passphrase aus dem Passwortmanager, neues Projekt anlegen)
- Modify: context-hub `homelab-infra/journal/<datum>.md`
- Modify: `homelab/tofu/README.md` (Kurzfassung, Link aufs Runbook)

- [ ] **Step 1:** Doku schreiben. Link-Check aus der context-hub-CLAUDE.md → keine Ausgabe.
- [ ] **Step 2:** Commits und Pushes in allen drei Repos. homelab-infra als PR.
- [ ] **Step 3:** Sub-Issues und #43 schließen, mit Pfaden zu Runbook und ADR.
