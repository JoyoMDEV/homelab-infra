# Keycloak Setup Runbook

Einmaliger Setup-Guide für Keycloak SSO im Homelab.
Keycloak läuft bereits unter **https://auth.homelab.local**.

> [!NOTE]
> Seit 2026-11-30 werden Clients, Mapper, Gruppen und Benutzer des Realms
> `homelab` mit OpenTofu verwaltet: Repo `homelab/tofu`, Projekt `keycloak/`.
> Hintergrund: context-hub `homelab-infra/decisions/0005-keycloak-config-with-opentofu.md`,
> Bedienung: context-hub `homelab-infra/runbooks/opentofu.md`. Hier steht nur
> noch der Bootstrap und was auf Seite der Apps zu tun ist. Änderungen an
> diesen Objekten in der Admin-UI werden beim nächsten `apply` zurückgedreht;
> in der UI neu angelegte Objekte sieht OpenTofu dagegen gar nicht.

**Voraussetzungen:**
- Keycloak Pod ist `Running`: `kubectl get pods -n auth`
- Du bist im Tailscale-Netz
- CoreDNS für `*.homelab.local` konfiguriert:
  ```bash
  make setup-coredns
  ```
  > Ohne diesen Schritt können Pods (z.B. ArgoCD) `auth.homelab.local` nicht
  > auflösen und OIDC-Logins schlagen mit "getaddrinfo: name or service not known" fehl. und CA ist importiert

---

## Inhaltsverzeichnis

1. [Admin-Passwort auslesen](#1-admin-passwort-auslesen)
2. [Realm anlegen](#2-realm-homelab-anlegen)
3. [Zugang für OpenTofu](#3-zugang-für-opentofu)
5. [OIDC-Clients](#5-oidc-clients)
10. [ArgoCD OIDC aktivieren](#10-argocd-oidc-aktivieren)
11. [Verifikation](#11-verifikation)
12. [Troubleshooting](#12-troubleshooting)

---

## 1. Admin-Passwort auslesen

```bash
kubectl get secret keycloak-secret -n auth \
  -o jsonpath='{.data.admin-password}' | base64 -d && echo
```

Login: https://auth.homelab.local
User: `admin` / Passwort aus dem Befehl oben

---

## 2. Realm `homelab` anlegen

1. Oben links auf das Dropdown **"master"** klicken
2. **"Create realm"** klicken
3. Felder ausfüllen:

| Feld | Wert |
|------|------|
| Realm name | `homelab` |
| Enabled | ON |

4. **"Create"** klicken
5. Du bist jetzt automatisch im Realm `homelab`

---

## 3. Zugang für OpenTofu

OpenTofu meldet sich mit dem Service-Account-Client `opentofu` an, den es
nicht selbst anlegen kann. Einmalig, nachdem der Realm existiert:

```bash
export VAULT_TOKEN="..."
./scripts/setup-keycloak-opentofu-client.sh   # Secret landet in Vault homelab/tofu/keycloak-secret
```

Danach verwaltet `homelab/tofu` alles Weitere: Benutzer (`users.tf`), Gruppen
und Mitgliedschaften (`groups.tf`, siehe `docs/group-management.md`) und die
OIDC-Clients (`clients.tf`).

---

## 5. OIDC-Clients

Bestehende Clients: `argocd`, `nextcloud`, `paperless`, `vault`, jeweils mit
einem `groups`-Mapper. Für einen neuen Client:

1. In `homelab/tofu`, `keycloak/clients.tf` einen `keycloak_openid_client`
   (`access_type = "CONFIDENTIAL"`, `standard_flow_enabled = true`,
   Redirect-URIs, Web-Origins) und einen
   `keycloak_openid_group_membership_protocol_mapper` mit
   `claim_name = "groups"` anlegen. Kein `client_secret` im Code.
2. `./tofu.sh keycloak plan`, dann `apply`.
3. Das von Keycloak erzeugte Secret aus der Admin-UI (Client → Tab
   **"Credentials"**) nach Vault unter den Pfad des Service schreiben, das
   `ExternalSecret` der App holt es von dort.

---

## 10. ArgoCD OIDC aktivieren

In `k8s/values/argocd.yaml` ergänzen:

```yaml
configs:
  cm:
    url: https://argocd.homelab.local
    oidc.config: |
      name: Keycloak
      issuer: https://auth.homelab.local/realms/homelab
      clientID: argocd
      clientSecret: $oidc.keycloak.clientSecret
      requestedScopes:
        - openid
        - profile
        - email
        - groups
      requestedIDTokenClaims:
        groups:
          essential: true

  rbac:
    policy.csv: |
      g, argocd-admins, role:admin
    policy.default: role:readonly
    scopes: '[groups]'
```

Committen und pushen:

```bash
git add k8s/values/argocd.yaml
git commit -m "feat: enable Keycloak OIDC for ArgoCD"
git push
```

ArgoCD Helm-Release updaten:

```bash
helm upgrade argocd argo/argo-cd \
  --namespace argocd \
  --values k8s/values/argocd.yaml \
  --reuse-values
```

> Erfolgreich wenn auf https://argocd.homelab.local der Button
> **"Log in via Keycloak"** erscheint.

---

## 11. Verifikation

### Keycloak erreichbar

```bash
# OIDC Discovery Endpoint
curl -s https://auth.homelab.local/realms/homelab/.well-known/openid-configuration \
  | python3 -m json.tool | grep -E "issuer|token_endpoint|authorization_endpoint"
```

### ArgoCD Login testen

1. https://argocd.homelab.local in **privatem Fenster** öffnen
2. **"Log in via Keycloak"** klicken
3. Keycloak-Credentials eingeben
4. User in `argocd-admins` → Admin-Zugriff, sonst read-only

---

## 12. Troubleshooting

**OIDC-Fehler: "getaddrinfo: name or service not known"**
```bash
# CoreDNS kennt *.homelab.local nicht → setup-coredns ausführen
make setup-coredns

# Danach DNS-Auflösung aus dem Cluster testen:
kubectl run -it --rm dns-test --image=alpine --restart=Never -- \
  nslookup auth.homelab.local
# Muss die Traefik Cluster-IP zurückgeben
```

**Keycloak Pod crasht (OOMKilled)**

```bash
# Memory-Limit in k8s/argocd/applications/keycloak.yaml erhöhen:
# limits.memory: 1Gi → 2Gi
# dann: git commit + push, ArgoCD synct automatisch
```

**OIDC-Redirect schlägt fehl**

- Issuer-URL muss exakt stimmen: `https://auth.homelab.local/realms/homelab`
- Redirect URI in Keycloak muss exakt mit der App-URL übereinstimmen (kein trailing slash)
- `https://` nicht `http://` – CA muss auf dem Client importiert sein

**User hat keine Rechte in ArgoCD**

```bash
# RBAC Config prüfen
kubectl get cm argocd-rbac-cm -n argocd -o yaml

# Gruppe des Users in Keycloak prüfen:
# Keycloak UI → Users → User auswählen → Tab "Groups"
# → muss in argocd-admins sein für Admin-Zugriff
```
