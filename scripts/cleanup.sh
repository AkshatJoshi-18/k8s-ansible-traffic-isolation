#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Cleanup Script: Remove Kubernetes Workloads or Delete kind Lab Cluster
# Usage: ./scripts/cleanup.sh [--k8s-only]
# ==============================================================================

CLUSTER_NAME="${CLUSTER_NAME:-k8s-isolation-lab}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
K8S_ONLY=false

if [[ "${1:-}" == "--k8s-only" ]]; then
  K8S_ONLY=true
fi

log() { printf "\033[1;34m[INFO]\033[0m %s\n" "$*"; }
ok()  { printf "\033[1;32m[OK]\033[0m   %s\n" "$*"; }

if command -v kubectl >/dev/null 2>&1 && kubectl cluster-info >/dev/null 2>&1; then
  log "Deleting NetworkPolicies, workloads, and lab namespaces..."
  kubectl delete -f "${REPO_ROOT}/k8s/network-policies/" --ignore-not-found=true
  kubectl delete -f "${REPO_ROOT}/k8s/workloads/" --ignore-not-found=true
  kubectl delete -f "${REPO_ROOT}/k8s/namespaces/" --ignore-not-found=true
  ok "Kubernetes lab resources removed."
fi

if [[ "${K8S_ONLY}" == "false" ]] && command -v kind >/dev/null 2>&1; then
  if kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
    log "Deleting kind cluster '${CLUSTER_NAME}'..."
    kind delete cluster --name "${CLUSTER_NAME}"
    ok "kind cluster '${CLUSTER_NAME}' deleted."
  else
    log "kind cluster '${CLUSTER_NAME}' not found; nothing to delete."
  fi
fi
