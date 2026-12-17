# High-Level Design (HLD) — Automated Kubernetes Cluster Provisioning & Traffic Isolation Lab

## 1. Executive Summary

This architecture implements a zero-trust, 3-tier Kubernetes cluster provisioned and hardened automatically via **Ansible** on **Ubuntu Linux**, using **containerd** as the CRI runtime and **Calico CNI** for pod networking and L3/L4 `NetworkPolicy` enforcement. A lightweight `kind` + Calico mode mirrors the exact network isolation model for fast local verification.

## 2. Design Principles

- **Zero-Trust East-West Networking:** Default-deny ingress and egress policies applied per namespace (`frontend`, `backend`, `database`). Traffic flows only along explicitly whitelisted `(namespace, podSelector, port, protocol)` edges.
- **Controlled North-South Entry:** External traffic (NodePort `30080` / Ingress) is terminated strictly at the `frontend` DMZ tier; `backend` and `database` have zero external exposure.
- **Infrastructure-as-Code & Drift Prevention:** Every OS prerequisite (`swapoff`, kernel modules, `sysctl` forwarding, UFW firewall rules) and Kubernetes bootstrap step is idempotent in Ansible.
- **Observable Diagnostics:** Built-in bash verification (`scripts/validate-network.sh`) validates both positive paths and dropped packets via `curl`, `ip`, `ss`, and `tcpdump`.

## 3. Cluster Topology & Security Boundaries

```mermaid
flowchart TB
    EXT["External Client / Browser"]

    subgraph LAB["3-Node Ubuntu Linux Cluster (192.168.56.0/24)"]
        CP["Control Plane: k8s-cp-01 (192.168.56.10)<br/>kube-apiserver :6443 | etcd :2379-2380<br/>scheduler | controller-manager | CoreDNS"]

        subgraph W1["Worker Nodes: k8s-worker-01 (.11) & k8s-worker-02 (.12)"]
            subgraph NS_FE["Namespace: frontend (DMZ Zone)"]
                FE["frontend Pods (nginx:80)<br/>NodePort :30080 / Ingress"]
            end

            subgraph NS_BE["Namespace: backend (App Zone)"]
                BE["backend-api Pods (python:8080)"]
            end

            subgraph NS_DB["Namespace: database (Data Zone)"]
                DB["redis-db Pod (redis:6379)"]
            end

            subgraph NS_UN["Namespace: untrusted"]
                ROGUE["rogue-client Pod"]
            end
        end
    end

    EXT -->|"North-South TCP :30080 / :80 (ALLOWED)"| FE
    FE -->|"East-West TCP :8080 (ALLOWED)"| BE
    BE -->|"East-West TCP :6379 (ALLOWED)"| DB
    FE -.->|"Direct DB Bypass TCP :6379 (DENIED)"| DB
    ROGUE -.->|"Cross-NS TCP :8080 / :6379 (DENIED)"| BE
    ROGUE -.->|"Cross-NS TCP :6379 (DENIED)"| DB
    CP -.->|"Control & Calico BGP/VXLAN"| W1
```

## 4. North-South vs. East-West Traffic Flows

```mermaid
sequenceDiagram
    autonumber
    participant Client as External Client
    participant FE as frontend (nginx :80)
    participant DNS as CoreDNS (kube-system :53)
    participant BE as backend-api (:8080)
    participant DB as redis-db (:6379)
    participant Rogue as rogue-client (untrusted)

    Note over FE,DB: Default Deny-All Ingress & Egress active in frontend, backend, database
    Client->>FE: GET /api/data (NodePort 30080 / Ingress)
    FE->>DNS: DNS Lookup backend-api.backend.svc.cluster.local (UDP/TCP 53)
    DNS-->>FE: ClusterIP 10.96.x.x
    FE->>BE: GET /api/data (TCP 8080) [Allowed by 03-east-west-frontend-backend]
    BE->>DNS: DNS Lookup redis.database.svc.cluster.local (UDP/TCP 53)
    DNS-->>BE: ClusterIP 10.96.y.y
    BE->>DB: TCP PING (TCP 6379) [Allowed by 04-east-west-backend-database]
    DB-->>BE: +PONG
    BE-->>FE: 200 OK JSON
    FE-->>Client: 200 OK JSON

    Note over FE,DB: Negative Security Checks (Calico eBPF/iptables DROP)
    FE--xDB: Direct TCP 6379 (Dropped - No NetworkPolicy permits frontend -> database)
    Rogue--xBE: GET /api/data TCP 8080 (Dropped - untrusted namespace rejected)
    Rogue--xDB: TCP 6379 (Dropped - untrusted namespace rejected)
```

## 5. Defense-in-Depth Layers

| Layer | Mechanism | Enforcement Point |
| :--- | :--- | :--- |
| **Host / OS Hardening** | Swap disabled, `rp_filter=1`, `br_netfilter`, UFW default deny incoming | Ubuntu host kernel & UFW (`ansible/roles/common`) |
| **Container Runtime** | `containerd` with `SystemdCgroup = true`, minimal Alpine images | Node CRI (`ansible/roles/containerd`) |
| **Cluster Control Plane** | `kubeadm` v1.31, kubelet `--node-ip` pinned, package version pinning (`apt-mark hold`) | Control Plane & Workers (`ansible/roles/kubernetes`) |
| **CNI Overlay & Policy** | Calico VXLAN (`192.168.0.0/16`) enforcing Kubernetes `NetworkPolicy` | `cali*` veth iptables / Felix (`ansible/roles/calico`) |
| **Workload Segmentation** | Namespace isolation (`frontend`, `backend`, `database`, `untrusted`) + `default-deny-all` | Kubernetes NetworkPolicies (`k8s/network-policies/`) |
