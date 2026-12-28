#!/usr/bin/env bash
# The Helm release on a throwaway kind cluster (S4-07). CI and a laptop run the same steps.
#   API_IMAGE=repo:tag WEB_IMAGE=repo:tag bash scripts/kind-deploy.sh up
#                                       create the cluster, load the two local images, install the chart
#   bash scripts/kind-deploy.sh test    sign-in and feed smoke test through the Ingress
#   bash scripts/kind-deploy.sh rollout restart api, worker and web under traffic, no request may fail
#   bash scripts/kind-deploy.sh logs    state and logs of the release, for a failed run
#   bash scripts/kind-deploy.sh down    delete the cluster
# Optional: CLUSTER (horizon-ci), INGRESS_PORT (8180).
set -euo pipefail

cd "$(dirname "$0")/.."

CLUSTER="${CLUSTER:-horizon-ci}"
INGRESS_PORT="${INGRESS_PORT:-8180}"
NAMESPACE=horizon
TRAEFIK_CHART_VERSION=43.4.0
# A kubeconfig of its own: never touches your current kubectl context or another cluster.
export KUBECONFIG="${TMPDIR:-/tmp}/kind-$CLUSTER.kubeconfig"

up() {
  : "${API_IMAGE:?set API_IMAGE=repository:tag}" "${WEB_IMAGE:?set WEB_IMAGE=repository:tag}"
  kind create cluster --name "$CLUSTER" --wait 120s --config - <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - { containerPort: 30080, hostPort: $INGRESS_PORT, listenAddress: 127.0.0.1 }
EOF
  kind load docker-image "$API_IMAGE" "$WEB_IMAGE" --name "$CLUSTER"

  helm upgrade --install traefik traefik --repo https://traefik.github.io/charts \
    --version "$TRAEFIK_CHART_VERSION" --namespace traefik --create-namespace \
    --set service.spec.type=NodePort --set ports.web.nodePort=30080 --wait --timeout 3m

  # pullPolicy Never: the pods run exactly the images loaded above, or fail.
  helm upgrade --install horizon charts/horizon --namespace "$NAMESPACE" --create-namespace \
    --set images.api.repository="${API_IMAGE%:*}" --set-string images.api.tag="${API_IMAGE##*:}" \
    --set images.web.repository="${WEB_IMAGE%:*}" --set-string images.web.tag="${WEB_IMAGE##*:}" \
    --set images.pullPolicy=Never --set publicUrl="http://localhost:$INGRESS_PORT" \
    --wait --timeout 5m
}

logs() {
  kubectl get pods --all-namespaces -o wide || true
  kubectl -n "$NAMESPACE" get events --sort-by=.lastTimestamp | tail -40 || true
  for app in api worker web mongodb redis; do
    echo "=== $app"
    kubectl -n "$NAMESPACE" logs -l "app.kubernetes.io/name=$app" --all-containers --tail=100 || true
  done
}

case "${1:-help}" in
  up) up ;;
  test) bash scripts/k8s-smoke-test.sh "http://localhost:$INGRESS_PORT" "$NAMESPACE" ;;
  rollout) bash scripts/k8s-rollout-check.sh "http://localhost:$INGRESS_PORT" "$NAMESPACE" ;;
  logs) logs ;;
  down) kind delete cluster --name "$CLUSTER"; rm -f "$KUBECONFIG" ;;
  *) sed -n '2,9p' "$0" ;;
esac
