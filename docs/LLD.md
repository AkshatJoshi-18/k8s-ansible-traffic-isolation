# Low-Level Design (LLD) — Network Architecture, Ansible Roles & Policy Matrix

## 1. IP Addressing & CIDR Allocation

| Network Plane | CIDR / Range | Purpose | Configured In |
| :--- | :--- | :--- | :--- |
| **Node Management / Host Subnet** | `192.168.56.0/24` | Vagrant Host-Only / Private VPC subnet | `Vagrantfile`, `ansible/inventory/hosts.ini` |
| **Control Plane Node IP** | `192.168.56.10` | `k8s-cp-01` API server & etcd | `ansible/inventory/hosts.ini` |
| **Worker 1 Node IP** | `192.168.56.11` | `k8s-worker-01` kubelet & pod host | `ansible/inventory/hosts.ini` |
| **Worker 2 Node IP** | `192.168.56.12` | `k8s-worker-02` kubelet & pod host | `ansible/inventory/hosts.ini` |
| **Pod Network CIDR** | `192.168.0.0/16` | Calico IPAM pool (`CALICO_IPV4POOL_CIDR`) | `kubeadm-config.yaml.j2`, `calico` role, `setup-kind-calico.sh` |
| **Service ClusterIP CIDR** | `10.96.0.0/12` | Kubernetes `ClusterIP` virtual IPs | `kubeadm-config.yaml.j2`, `setup-kind-calico.sh` |
| **CoreDNS ClusterIP** | `10.96.0.10` | Cluster DNS resolver (`kube-dns` TCP/UDP 53) | `kubeadm` default |
| **NodePort Range** | `30000-32767` | External NodePort bindings (`frontend-svc`: `30080`) | `k8s/workloads/frontend.yaml` |

## 2. Calico CNI Packet Path & Linux Interfaces

1. **Pod Interface (`eth0` inside Pod namespace):** Connected via a `veth` pair to a host-side `cali<hash>` interface in the root network namespace.
2. **Calico Felix (`calico-node`):** Watches Kubernetes `NetworkPolicy` objects and programs Linux `iptables` / `ipset` chains (`cali-tw-*` for ingress to pod, `cali-fw-*` for egress from pod).
3. **Cross-Node Encapsulation:** Traffic traversing between `k8s-worker-01` and `k8s-worker-02` is routed via `vxlan.calico` (UDP port `4789`, or BGP TCP `179` depending on pool mode).
4. **IP Autodetection:** `IP_AUTODETECTION_METHOD=can-reach=192.168.56.10` ensures Calico binds to the cluster private interface rather than Vagrant's NAT interface (`eth0` / `10.0.2.15`).

## 3. Host Firewall (UFW) Port Matrix

| Port / Protocol | Direction | Applies To | Service / Purpose |
| :--- | :--- | :--- | :--- |
| `22/tcp` | Inbound | All Nodes | SSH administrative access |
| `6443/tcp` | Inbound | Control Plane | Kubernetes API server (`kube-apiserver`) |
| `2379-2380/tcp` | Inbound | Control Plane | `etcd` server-client & peer communication |
| `10250/tcp` | Inbound | All Nodes | `kubelet` API |
| `10257/tcp` | Inbound | Control Plane | `kube-controller-manager` |
| `10259/tcp` | Inbound | Control Plane | `kube-scheduler` |
| `179/tcp` | Inbound | All Nodes | Calico BGP peering |
| `4789/udp` | Inbound | All Nodes | Calico VXLAN overlay encapsulation |
| `5473/tcp` | Inbound | All Nodes | Calico Typha agent scaling |
| `30000-32767/tcp` | Inbound | All Nodes | Kubernetes NodePort services (`30080` for `frontend-svc`) |
| `DEFAULT_FORWARD_POLICY` | Forward | All Nodes | Set to `ACCEPT` in `/etc/default/ufw` so bridged/VXLAN pod routing is not dropped |

## 4. Ansible Role Breakdown

| Role | Target Group | Responsibilities & Key Files |
| :--- | :--- | :--- |
| `common` | `k8s_cluster` | Installs networking/diagnostic tools (`iproute2`, `tcpdump`, `ufw`), disables swap (`swapoff -a` + `/etc/fstab`), persists `overlay` & `br_netfilter` in `/etc/modules-load.d/k8s.conf`, applies `sysctl` params (`/etc/sysctl.d/99-kubernetes-cri.conf`), populates `/etc/hosts`, enforces UFW rules. |
| `containerd` | `k8s_cluster` | Configures Docker apt keyring & repository, installs `containerd.io`, generates `/etc/containerd/config.toml`, sets `SystemdCgroup = true` and `sandbox_image = registry.k8s.io/pause:3.10`. |
| `kubernetes` | `control_plane`, `workers` | Configures `pkgs.k8s.io` v1.31 repository, installs & holds `kubelet`/`kubeadm`/`kubectl`, pins `--node-ip` in `/etc/default/kubelet`, runs `kubeadm init` (`creates: /etc/kubernetes/admin.conf`), configures kubeconfigs, joins workers via dynamic `kubeadm token create --print-join-command`. |
| `calico` | `control_plane` | Downloads Calico `v3.29.1` manifest, sets `CALICO_IPV4POOL_CIDR` to `192.168.0.0/16`, sets `IP_AUTODETECTION_METHOD`, applies manifest, and waits for `calico-node` DaemonSet and `calico-kube-controllers` rollout. |

## 5. Kubernetes Workloads & Services

| Namespace | Deployment / Pod | Image(s) | Service & Port |
| :--- | :--- | :--- | :--- |
| `frontend` | `frontend` (2 replicas) | `nginx:1.27-alpine`, `curlimages/curl:8.11.1` | `frontend-svc` (`NodePort` `80:30080`) |
| `backend` | `backend-api` (2 replicas) | `python:3.12-alpine`, `curlimages/curl:8.11.1` | `backend-api` (`ClusterIP` `8080`) |
| `database` | `redis-db` (1 replica) | `redis:7.4-alpine` | `redis` (`ClusterIP` `6379`) |
| `untrusted` | `rogue-client` (1 replica) | `curlimages/curl:8.11.1` | None (simulates compromised/untrusted pod) |

## 6. NetworkPolicy Enforcement Matrix

| Policy File | Namespace | Target Pods | Type | Allowed Peers / Ports |
| :--- | :--- | :--- | :--- | :--- |
| `00-default-deny.yaml` | `frontend`, `backend`, `database` | `{}` (all) | Ingress, Egress | None (baseline deny-all) |
| `01-allow-dns.yaml` | `frontend`, `backend`, `database` | `{}` (all) | Egress | `kube-system` (`k8s-app=kube-dns`) UDP/TCP `53` |
| `02-north-south-frontend.yaml` | `frontend` | `app=frontend` | Ingress | `ingress-nginx` NS + `0.0.0.0/0` TCP `80` |
| `03-east-west-frontend-backend.yaml` | `frontend` | `app=frontend` | Egress | `backend` NS (`app=backend-api`) TCP `8080` |
| `03-east-west-frontend-backend.yaml` | `backend` | `app=backend-api` | Ingress | `frontend` NS (`app=frontend`) TCP `8080` |
| `04-east-west-backend-database.yaml` | `backend` | `app=backend-api` | Egress | `database` NS (`app=redis-db`) TCP `6379` |
| `04-east-west-backend-database.yaml` | `database` | `app=redis-db` | Ingress | `backend` NS (`app=backend-api`) TCP `6379` |
