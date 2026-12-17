#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Kubernetes NetworkPolicy & Linux Networking Validation Script
# Usage: ./scripts/validate-network.sh [--capture]
# ==============================================================================

CAPTURE_MODE=false
if [[ "${1:-}" == "--capture" ]]; then
  CAPTURE_MODE=true
fi

PASS_COUNT=0
FAIL_COUNT=0

header() {
  printf "\n\033[1;36m========================================================================\033[0m\n"
  printf "\033[1;36m  %s\033[0m\n" "$*"
  printf "\033[1;36m========================================================================\033[0m\n"
}

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf "\033[1;32m[PASS]\033[0m %s\n" "$*"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf "\033[1;31m[FAIL]\033[0m %s\n" "$*" >&2
}

info() {
  printf "\033[1;34m[INFO]\033[0m %s\n" "$*"
}

if ! command -v kubectl >/dev/null 2>&1; then
  echo "kubectl not found in PATH" >&2
  exit 1
fi

header "1. Cluster & Calico NetworkPolicy Posture"
kubectl get nodes -o wide
echo ""
kubectl get pods -A -l 'app in (frontend,backend-api,redis-db,rogue-client)' -o wide
echo ""
kubectl get networkpolicies -A

header "2. Automated Positive & Negative Connectivity Tests"

# --- Test 1: North-South Entry -> Frontend NodePort (PASS) ---
NODE_IP="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
NORTH_SOUTH_URL=""
if curl -sf --max-time 3 "http://127.0.0.1:30080/healthz" >/dev/null 2>&1; then
  NORTH_SOUTH_URL="http://127.0.0.1:30080"
elif curl -sf --max-time 3 "http://${NODE_IP}:30080/healthz" >/dev/null 2>&1; then
  NORTH_SOUTH_URL="http://${NODE_IP}:30080"
fi

if [[ -n "${NORTH_SOUTH_URL}" ]]; then
  NS_RESP="$(curl -sf --max-time 5 "${NORTH_SOUTH_URL}/api/data" || true)"
  if echo "${NS_RESP}" | grep -q '"database_reachable": true'; then
    pass "North-South: External -> Frontend (${NORTH_SOUTH_URL}/api/data) -> Backend -> Database [HTTP 200]"
  else
    fail "North-South: External -> Frontend reached ${NORTH_SOUTH_URL} but /api/data returned unexpected payload: ${NS_RESP}"
  fi
else
  # Fallback via port-forward if running outside kind hostPort/node subnet
  kubectl -n frontend port-forward svc/frontend-svc 18080:80 >/dev/null 2>&1 &
  PF_PID=$!
  sleep 2
  NS_RESP="$(curl -sf --max-time 5 "http://127.0.0.1:18080/api/data" || true)"
  kill "${PF_PID}" >/dev/null 2>&1 || true
  wait "${PF_PID}" >/dev/null 2>&1 || true
  if echo "${NS_RESP}" | grep -q '"database_reachable": true'; then
    pass "North-South (via port-forward): Frontend -> Backend -> Database [HTTP 200]"
  else
    fail "North-South: Unable to validate Frontend -> Backend -> Database path"
  fi
fi

# --- Test 2: East-West frontend -> backend-api:8080 (PASS) ---
info "Testing allowed East-West: frontend -> backend-api.backend.svc.cluster.local:8080/api/data"
if EW_OUT="$(kubectl exec -n frontend deploy/frontend -c curl-toolbox -- \
  curl -sf --max-time 5 http://backend-api.backend.svc.cluster.local:8080/api/data 2>&1)"; then
  if echo "${EW_OUT}" | grep -q '"database_reachable": true'; then
    pass "East-West (Allowed): frontend -> backend:8080 succeeded (${EW_OUT})"
  else
    fail "East-West (Allowed): backend responded but DB check failed: ${EW_OUT}"
  fi
else
  fail "East-West (Allowed): frontend -> backend:8080 failed: ${EW_OUT}"
fi

# --- Test 3: East-West frontend -> database:6379 (BLOCKED) ---
info "Testing blocked East-West tier bypass: frontend -> redis.database.svc.cluster.local:6379"
if kubectl exec -n frontend deploy/frontend -c curl-toolbox -- \
  curl -sS --connect-timeout 3 --max-time 4 http://redis.database.svc.cluster.local:6379 >/dev/null 2>&1; then
  fail "East-West (Blocked): frontend WAS ABLE to reach database:6379 (isolation breach!)"
else
  pass "East-West (Blocked): frontend -> database:6379 was dropped/timed out by NetworkPolicy"
fi

# --- Test 4: East-West frontend -> backend wrong port 9090 (BLOCKED) ---
info "Testing blocked port restriction: frontend -> backend-api.backend.svc.cluster.local:9090"
if kubectl exec -n frontend deploy/frontend -c curl-toolbox -- \
  curl -sS --connect-timeout 3 --max-time 4 http://backend-api.backend.svc.cluster.local:9090 >/dev/null 2>&1; then
  fail "Port Isolation (Blocked): frontend reached backend on unauthorized port 9090"
else
  pass "Port Isolation (Blocked): frontend -> backend:9090 was blocked by NetworkPolicy"
fi

# --- Test 5: Unauthorized cross-namespace rogue-client -> backend:8080 (BLOCKED) ---
info "Testing blocked cross-namespace: untrusted/rogue-client -> backend-api.backend.svc.cluster.local:8080"
if kubectl exec -n untrusted deploy/rogue-client -- \
  curl -sS --connect-timeout 3 --max-time 4 http://backend-api.backend.svc.cluster.local:8080/api/data >/dev/null 2>&1; then
  fail "Cross-Namespace (Blocked): untrusted/rogue-client reached backend:8080 (isolation breach!)"
else
  pass "Cross-Namespace (Blocked): untrusted/rogue-client -> backend:8080 was blocked by NetworkPolicy"
fi

# --- Test 6: Unauthorized cross-namespace rogue-client -> database:6379 (BLOCKED) ---
info "Testing blocked cross-namespace: untrusted/rogue-client -> redis.database.svc.cluster.local:6379"
if kubectl exec -n untrusted deploy/rogue-client -- \
  curl -sS --connect-timeout 3 --max-time 4 http://redis.database.svc.cluster.local:6379 >/dev/null 2>&1; then
  fail "Cross-Namespace (Blocked): untrusted/rogue-client reached database:6379 (isolation breach!)"
else
  pass "Cross-Namespace (Blocked): untrusted/rogue-client -> database:6379 was blocked by NetworkPolicy"
fi

header "3. Linux Networking Diagnostics (Interfaces, Routes, Sockets)"

# Detect whether we are inspecting a kind node container or local Linux host
CURRENT_CTX="$(kubectl config current-context 2>/dev/null || true)"
KIND_NODE_CONTAINER=""
if [[ "${CURRENT_CTX}" == kind-* ]]; then
  CLUSTER_SHORT="${CURRENT_CTX#kind-}"
  KIND_NODE_CONTAINER="${CLUSTER_SHORT}-worker"
  if ! docker ps --format '{{.Names}}' | grep -qx "${KIND_NODE_CONTAINER}"; then
    KIND_NODE_CONTAINER="${CLUSTER_SHORT}-control-plane"
  fi
fi

run_net_diag() {
  local title="$1"
  shift
  echo "--- ${title} ---"
  if [[ -n "${KIND_NODE_CONTAINER}" ]] && docker ps --format '{{.Names}}' | grep -qx "${KIND_NODE_CONTAINER}"; then
    docker exec "${KIND_NODE_CONTAINER}" "$@" 2>&1 || true
  else
    "$@" 2>&1 || true
  fi
  echo ""
}

run_net_diag "Network Interfaces (ip -br addr) [showing eth/veth/cali*/vxlan]" ip -br addr
run_net_diag "Kernel Routing Table (ip route)" ip route
run_net_diag "Listening TCP/UDP Sockets (ss -tulpn)" ss -tulpn

header "4. Packet Capture Helper (tcpdump on CNI cali* / veth* interfaces)"
cat <<'EOF'
To inspect live East-West Pod-to-Pod and Calico CNI traffic on a worker node:
  1. Find a Calico veth interface:
     ip -br link | grep -E 'cali|vxlan'
  2. Capture backend (8080) & database (6379) traffic:
     sudo tcpdump -i any -nn -vv 'tcp port 8080 or tcp port 6379' -c 20
  3. Capture dropped SYN packets during negative test (frontend -> database):
     sudo tcpdump -i any -nn 'tcp port 6379' -c 10
EOF

if [[ "${CAPTURE_MODE}" == "true" ]]; then
  info "Running live 5-second tcpdump sample while triggering frontend -> backend traffic..."
  if [[ -n "${KIND_NODE_CONTAINER}" ]] && docker exec "${KIND_NODE_CONTAINER}" which tcpdump >/dev/null 2>&1; then
    docker exec "${KIND_NODE_CONTAINER}" timeout 5 tcpdump -i any -nn -c 10 'tcp port 8080 or tcp port 6379' &
    TCPDUMP_PID=$!
    sleep 1
    kubectl exec -n frontend deploy/frontend -c curl-toolbox -- \
      curl -sf --max-time 3 http://backend-api.backend.svc.cluster.local:8080/api/data >/dev/null 2>&1 || true
    wait "${TCPDUMP_PID}" || true
  elif command -v tcpdump >/dev/null 2>&1; then
    timeout 5 sudo tcpdump -i any -nn -c 10 'tcp port 8080 or tcp port 6379' || true
  else
    info "tcpdump binary not present in target node container; skipping live capture."
  fi
fi

header "Validation Summary"
printf "Passed: \033[1;32m%d\033[0m | Failed: \033[1;31m%d\033[0m\n" "${PASS_COUNT}" "${FAIL_COUNT}"

if [[ "${FAIL_COUNT}" -gt 0 ]]; then
  exit 1
fi
exit 0
