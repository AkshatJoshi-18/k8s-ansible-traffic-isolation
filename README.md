# Automated Kubernetes Cluster Provisioning & Traffic Isolation Lab

Production-structured DevOps portfolio project demonstrating **automated multi-node Kubernetes cluster provisioning & OS hardening with Ansible**, **Calico CNI L3/L4 NetworkPolicy micro-segmentation**, and **Linux networking validation/packet diagnostics**—with both a 3-node **Ubuntu/Vagrant** lab and a lightweight **`kind` + Calico** local runner.

---

## Architecture Overview

```mermaid
flowchart LR
    User["External Client<br/>North-South"] -->|":30080 / :80"| FE["frontend NS<br/>nginx:80 (DMZ)"]
    FE -->|"TCP :8080 (Allowed)"| BE["backend NS<br/>backend-api:8080"]
    BE -->|"TCP :6379 (Allowed)"| DB["database NS<br/>redis-db:6379"]
    FE -.->|"TCP :6379 (BLOCKED)"| DB
    Rogue["untrusted NS<br/>rogue-client"] -.->|"TCP :8080 / :6379 (BLOCKED)"| BE
```

- **High-Level Design:** [docs/HLD.md](docs/HLD.md)
- **Low-Level Design:** [docs/LLD.md](docs/LLD.md)

---

## Repository Structure

```text
k8s-ansible-traffic-isolation/
├── Vagrantfile                              # 3-node Ubuntu 22.04 cluster (1 CP + 2 Workers)
├── ansible/
│   ├── ansible.cfg                          # Ansible defaults, pipelining, fact caching
│   ├── inventory/
│   │   ├── hosts.ini                        # Vagrant & AWS EC2-ready inventory
│   │   └── group_vars/all.yml               # K8s 1.31, Calico v3.29.1, Pod/Service CIDRs
│   ├── playbooks/
│   │   ├── site.yml                         # End-to-end cluster bootstrap & CNI setup
│   │   ├── hardening.yml                    # Standalone OS/UFW drift remediation
│   │   └── reset.yml                        # Safe kubeadm cluster teardown
│   └── roles/
│       ├── common/                          # Swap off, overlay/br_netfilter, sysctl, UFW
│       ├── containerd/                      # containerd.io + SystemdCgroup = true
│       ├── kubernetes/                      # kubeadm/kubelet/kubectl, init & worker join
│       └── calico/                          # Calico CNI install & IPPool configuration
├── k8s/
│   ├── namespaces/namespaces.yaml           # frontend, backend, database, untrusted
│   ├── workloads/                           # Nginx frontend, Python API, Redis, Ingress, rogue pod
│   └── network-policies/                    # Default deny-all, DNS, North-South, East-West
├── scripts/
│   ├── setup-kind-calico.sh                 # Lightweight 3-node kind + Calico local lab
│   ├── validate-network.sh                  # Automated positive/negative tests + ip/ss/tcpdump
│   └── cleanup.sh                           # Tear down k8s workloads or kind cluster
└── docs/
    ├── HLD.md                               # Architecture diagrams & security boundaries
    └── LLD.md                               # CIDRs, UFW port matrix, roles & policy tables
```

---

## Prerequisites

### Option A: Lightweight Local Lab (`kind` + Calico)
- `docker` (running daemon)
- `kind` (`>= 0.20`)
- `kubectl`
- `curl`

### Option B: Full Multi-Node Ubuntu Lab (Vagrant + Ansible, or AWS EC2)
- `vagrant` + VirtualBox/Libvirt (or 3 Ubuntu 22.04/24.04 EC2 instances)
- `ansible` (`>= 2.15`, with `ansible.posix` and `community.general` collections)

---

## Quickstart 1: Fast Local Verification (`kind` + Calico)

Spin up a 3-node `kind` cluster (`disableDefaultCNI: true`) with Calico CNI, deploy all workloads, and apply strict NetworkPolicies:

```bash
chmod +x scripts/*.sh
./scripts/setup-kind-calico.sh
```

Run the automated connectivity & Linux networking diagnostic suite:

```bash
./scripts/validate-network.sh
```

Optional live `tcpdump` packet capture during validation:

```bash
./scripts/validate-network.sh --capture
```

Clean up when finished:

```bash
./scripts/cleanup.sh
```

---

## Quickstart 2: Full Multi-Node Provisioning (Ubuntu + Ansible)

1. **Provision 3 Ubuntu 22.04 VMs:**
   ```bash
   vagrant up
   ```
   *(For AWS EC2, update `ansible/inventory/hosts.ini` with your public/private IPs and SSH key.)*

2. **Bootstrap, harden, and deploy Calico CNI with Ansible:**
   ```bash
   cd ansible
   ansible-playbook playbooks/site.yml
   ```

3. **Copy kubeconfig from control plane and deploy workloads + NetworkPolicies:**
   ```bash
   vagrant ssh k8s-cp-01 -c "sudo cat /etc/kubernetes/admin.conf" > ../kubeconfig
   export KUBECONFIG="$(pwd)/../kubeconfig"

   kubectl apply -f ../k8s/namespaces/
   kubectl apply -f ../k8s/workloads/
   kubectl apply -f ../k8s/network-policies/
   ```

4. **Run validation:**
   ```bash
   cd ..
   ./scripts/validate-network.sh
   ```

---

## Expected Validation Output

```text
========================================================================
  2. Automated Positive & Negative Connectivity Tests
========================================================================
[PASS] North-South: External -> Frontend (http://127.0.0.1:30080/api/data) -> Backend -> Database [HTTP 200]
[PASS] East-West (Allowed): frontend -> backend:8080 succeeded ({"service": "backend-api", "status": "ok", "database_host": "redis.database.svc.cluster.local", "database_reachable": true, "database_response": "+PONG"})
[PASS] East-West (Blocked): frontend -> database:6379 was dropped/timed out by NetworkPolicy
[PASS] Port Isolation (Blocked): frontend -> backend:9090 was blocked by NetworkPolicy
[PASS] Cross-Namespace (Blocked): untrusted/rogue-client -> backend:8080 was blocked by NetworkPolicy
[PASS] Cross-Namespace (Blocked): untrusted/rogue-client -> database:6379 was blocked by NetworkPolicy
...
========================================================================
  Validation Summary
========================================================================
Passed: 6 | Failed: 0
```

---

## Troubleshooting

| Symptom | Cause | Fix |
| :--- | :--- | :--- |
| `coredns` or `calico-node` stuck in `Pending`/`Init` | `br_netfilter` or `ip_forward` disabled, or swap active | Re-run `ansible-playbook playbooks/hardening.yml` |
| Calico pods `CrashLoopBackOff` on Vagrant | Calico bound to VirtualBox NAT (`eth0` `10.0.2.15`) instead of `192.168.56.x` | Verify `IP_AUTODETECTION_METHOD=can-reach=192.168.56.10` in `calico-node` DaemonSet |
| All pods fail DNS resolution after `00-default-deny.yaml` | CoreDNS egress blocked or missing `kubernetes.io/metadata.name: kube-system` label | Confirm `01-allow-dns.yaml` is applied and `kube-system` has `kubernetes.io/metadata.name=kube-system` |
| `frontend -> backend` times out | `backend` missing `app: backend-api` label or `frontend` NS missing `kubernetes.io/metadata.name: frontend` | Check `kubectl get ns --show-labels` and `kubectl get pods -A --show-labels` |
