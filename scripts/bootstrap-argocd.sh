#!/bin/bash
set -euo pipefail

echo "==> Creating namespaces..."
kubectl apply -f k8s/namespaces.yaml

# Traefik's HelmChartConfig and TLSStore (k8s/traefik/) are synced by the
# ArgoCD app traefik-config once ArgoCD is up (context-hub#78).

echo "==> Creating infrastructure secrets..."
if ! kubectl get secret redis-secret -n infrastructure &>/dev/null; then
  REDIS_PW=$(openssl rand -base64 24)
  kubectl create secret generic redis-secret \
    --from-literal=redis-password="$REDIS_PW" \
    -n infrastructure
  echo "    Redis secret created"
  echo "    Redis password: $REDIS_PW"
  echo "    (Save this somewhere safe!)"
else
  echo "    Redis secret already exists, skipping"
fi

# CloudNativePG: the operator is an ArgoCD app (k8s/argocd/applications/
# cnpg-operator.yaml), the Postgres cluster comes with the infrastructure app.
# Both sync once ArgoCD is up; nothing to install here (context-hub#57, #77).
# Do not `helm install`/`helm upgrade` cnpg-operator by hand: it would bypass
# the pinned version.

# Same chart version and values as the ArgoCD app that takes over afterwards
# (k8s/argocd/applications/argocd.yaml, context-hub#79). Only for a new
# cluster or to recover a broken ArgoCD; on a running cluster ArgoCD
# upgrades itself.
ARGOCD_CHART_VERSION=$(awk '/chart: argo-cd/{f=1} f && /targetRevision:/{gsub(/"/, "", $2); print $2; exit}' \
  k8s/argocd/applications/argocd.yaml)
: "${ARGOCD_CHART_VERSION:?could not read the argo-cd chart version from k8s/argocd/applications/argocd.yaml}"

# The chart does not create argocd-secret (configs.secret.createSecret: false
# in k8s/values/argocd.yaml); ArgoCD fills it in on first start.
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
if ! kubectl get secret argocd-secret -n argocd &>/dev/null; then
  kubectl create secret generic argocd-secret -n argocd
  kubectl label secret argocd-secret -n argocd app.kubernetes.io/part-of=argocd app.kubernetes.io/name=argocd-secret
fi

echo "==> Installing ArgoCD ${ARGOCD_CHART_VERSION} via Helm..."
helm repo add argo https://argoproj.github.io/argo-helm 2>/dev/null || true
helm repo update

helm upgrade --install argocd argo/argo-cd \
  --namespace argocd \
  --create-namespace \
  --version "${ARGOCD_CHART_VERSION}" \
  --values k8s/values/argocd.yaml \
  --wait

echo "==> Waiting for ArgoCD to be ready..."
kubectl wait --for=condition=available deployment/argocd-server \
  -n argocd --timeout=300s

echo "==> Ensuring Ingress host is correct..."
kubectl patch ingress argocd-server -n argocd --type merge \
  -p '{"spec":{"rules":[{"host":"argocd.homelab.local","http":{"paths":[{"path":"/","pathType":"Prefix","backend":{"service":{"name":"argocd-server","port":{"number":80}}}}]}}]}}' \
  2>/dev/null || true

echo "==> Getting initial admin password..."
ARGOCD_PW=$(kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath="{.data.password}" | base64 -d)

echo "==> Applying root application (App-of-Apps)..."
kubectl apply -f k8s/argocd/root.yaml

echo ""
echo "============================================"
echo "  Bootstrap complete!"
echo ""
echo "  ArgoCD:    http://argocd.homelab.local"
echo "  User:      admin"
echo "  Password:  ${ARGOCD_PW}"
echo ""
echo "  PostgreSQL: homelab-pg.infrastructure"
echo "  Redis:      redis-master.infrastructure"
echo "============================================"
echo ""
echo "  Check status:"
echo "    make apps"
echo "    kubectl get pods -n infrastructure"
echo "    kubectl get cluster -n infrastructure"
