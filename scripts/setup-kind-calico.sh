#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Lightweight Local Test Environment: 3-Node kind Cluster + Calico CNI
# Usage: ./scripts/setup-kind-calico.sh [--recreate]
# ==============================================================================

CLUSTER_NAME="${CLUSTER_NAME:-k8s-isolation-lab}"
CALICO_VERSION="${CALICO_VERSION:-v3.29.1}"
POD_CIDR="${POD_CIDR:-192.168.0.0/16}"
SERVICE_CIDR="${SERVICE_CIDR:-10.96.0.0/12}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
RECREATE=false

if [[ "${1:-}" == "--recreate" ]]; then
  RECREATE=true
fi

log() { printf "\033[1;34m[INFO]\033[0m %s\n" "$*"; }
ok()  { printf "\033[1;32m[OK]\033[0m   %s\n" "$*"; }
err() { printf "\033[1;31m[ERR]\033[0m  %s\n" "$*" >&2; }

for cmd in docker kind kubectl; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    err "Required command '${cmd}' not found in PATH."
    exit 1
  fi
done

if ! docker info >/dev/null 2>&1; then
  err "Docker daemon is not running or current user lacks permissions."
  exit 1
fi

if kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
  if [[ "${RECREATE}" == "true" ]]; then
    log "Deleting existing kind cluster '${CLUSTER_NAME}'..."
    kind delete cluster --name "${CLUSTER_NAME}"
  else
    log "kind cluster '${CLUSTER_NAME}' already exists. Reusing it (pass --recreate to rebuild)."
  fi
fi

if ! kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
  log "Creating 3-node kind cluster '${CLUSTER_NAME}' (disableDefaultCNI: true)..."
  KIND_CONFIG_TMP="$(mktemp)"
  trap 'rm -f "${KIND_CONFIG_TMP}"' EXIT

  cat >"${KIND_CONFIG_TMP}" <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: ${CLUSTER_NAME}
networking:
  disableDefaultCNI: true
  podSubnet: "${POD_CIDR}"
  serviceSubnet: "${SERVICE_CIDR}"
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30080
        hostPort: 30080
        protocol: TCP
  - role: worker
  - role: worker
EOF

  kind create cluster --config "${KIND_CONFIG_TMP}" --wait 90s
  ok "kind cluster '${CLUSTER_NAME}' created."
fi

kubectl config use-context "kind-${CLUSTER_NAME}" >/dev/null

log "Installing Calico CNI (${CALICO_VERSION})..."
CALICO_MANIFEST_TMP="$(mktemp)"
trap 'rm -f "${CALICO_MANIFEST_TMP}"' EXIT
curl -fsSL "https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/calico.yaml" -o "${CALICO_MANIFEST_TMP}"

# Ensure Calico uses the configured Pod CIDR and VXLAN cleanly inside kind Docker nodes
sed -i 's|# - name: CALICO_IPV4POOL_CIDR|- name: CALICO_IPV4POOL_CIDR|g' "${CALICO_MANIFEST_TMP}"
sed -i "s|#   value: \"192.168.0.0/16\"|  value: \"${POD_CIDR}\"|g" "${CALICO_MANIFEST_TMP}"

kubectl apply -f "${CALICO_MANIFEST_TMP}"

log "Waiting for Calico DaemonSet and controllers to become ready..."
kubectl -n kube-system rollout status daemonset/calico-node --timeout=240s
kubectl -n kube-system rollout status deployment/calico-kube-controllers --timeout=180s
kubectl -n kube-system rollout status deployment/coredns --timeout=180s
ok "Calico CNI and CoreDNS are healthy."

log "Deploying namespaces, workloads, and NetworkPolicies..."
kubectl apply -f "${REPO_ROOT}/k8s/namespaces/"
kubectl apply -f "${REPO_ROOT}/k8s/workloads/"
kubectl apply -f "${REPO_ROOT}/k8s/network-policies/"

log "Waiting for application deployments to become ready..."
kubectl -n frontend rollout status deployment/frontend --timeout=180s
kubectl -n backend rollout status deployment/backend-api --timeout=180s
kubectl -n database rollout status deployment/redis-db --timeout=180s
kubectl -n untrusted rollout status deployment/rogue-client --timeout=180s

ok "Cluster '${CLUSTER_NAME}' is ready with strict NetworkPolicy isolation!"
echo ""
kubectl get nodes -o wide
echo ""
kubectl get networkpolicies -A
echo ""
log "Next step: run ./scripts/validate-network.sh"
