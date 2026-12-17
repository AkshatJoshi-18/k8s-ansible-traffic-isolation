# -*- mode: ruby -*-
# vi: set ft=ruby :

# 3-Node Ubuntu 22.04 LTS Lab for Kubernetes Provisioning & Traffic Isolation
# Topology:
#   - k8s-cp-01     (192.168.56.10) : 2 vCPU, 2048 MB RAM (Control Plane)
#   - k8s-worker-01 (192.168.56.11) : 2 vCPU, 2048 MB RAM (Worker Node 1)
#   - k8s-worker-02 (192.168.56.12) : 2 vCPU, 2048 MB RAM (Worker Node 2)

Vagrant.configure("2") do |config|
  config.vm.box = "bento/ubuntu-22.04"
  config.vm.box_check_update = false

  nodes = [
    {
      name: "k8s-cp-01",
      ip: "192.168.56.10",
      cpus: 2,
      memory: 2048,
      role: "control_plane"
    },
    {
      name: "k8s-worker-01",
      ip: "192.168.56.11",
      cpus: 2,
      memory: 2048,
      role: "worker"
    },
    {
      name: "k8s-worker-02",
      ip: "192.168.56.12",
      cpus: 2,
      memory: 2048,
      role: "worker"
    }
  ]

  nodes.each do |node|
    config.vm.define node[:name] do |machine|
      machine.vm.hostname = node[:name]
      machine.vm.network "private_network", ip: node[:ip]

      machine.vm.provider "virtualbox" do |vb|
        vb.name = "k8s-isolation-#{node[:name]}"
        vb.cpus = node[:cpus]
        vb.memory = node[:memory]
        vb.customize ["modifyvm", :id, "--natdnshostresolver1", "on"]
      end

      machine.vm.provider "libvirt" do |lv|
        lv.cpus = node[:cpus]
        lv.memory = node[:memory]
      end

      # Ensure Python3 is present for Ansible control execution
      machine.vm.provision "shell", inline: <<-SHELL
        set -euo pipefail
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq python3 python3-apt openssh-server >/dev/null
      SHELL
    end
  end
end
