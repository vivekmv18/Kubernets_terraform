terraform {
  required_version = ">= 1.5.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.110"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "azurerm" {
  subscription_id = "304ec522-63ac-4515-8fc8-beb3fef8d0d7"
  client_id       = "be6fb8b0-97e6-4b05-a6f0-64bf2577d216"
  client_secret   = "6CF8Q~YWm6fa5KeNOBSwFJQBSsSipMvMe.Vo7aQn"
  tenant_id       = "620a7f49-4870-431e-901d-5c77be1f2331"
  features {}
}

############################
# Variables
############################
variable "location" {
  type    = string
  default = "centralindia"
}

variable "prefix" {
  type    = string
  default = "k8s"
}

variable "worker_count" {
  type    = number
  default = 2
}

# kubeadm needs >= 2 vCPU and >= 2 GB RAM per node
variable "vm_size" {
  type    = string
  default = "Standard_B2ms"
}

variable "admin_username" {
  type    = string
  default = "azureuser"
}

variable "admin_password" {
  description = "VM admin password. Prefer TF_VAR_admin_password or a tfvars file instead of hardcoding."
  type        = string
  sensitive   = true
  default     = "abc@12345678"
}

variable "k8s_version" {
  description = "Kubernetes minor version repo (pkgs.k8s.io)"
  type        = string
  default     = "v1.33"
}

variable "allowed_ssh_cidr" {
  description = "Your public IP/CIDR allowed to reach SSH, API server and NodePorts"
  type        = string
  default     = "0.0.0.0/0" # CHANGE THIS to your IP, e.g. 203.0.113.10/32
}

locals {
  cp_private_ip = "10.10.1.10"
  pod_cidr      = "10.244.0.0/16" # matches Flannel default
  join_token    = "${random_string.token_id.result}.${random_string.token_secret.result}"
}

############################
# kubeadm bootstrap token
############################
resource "random_string" "token_id" {
  length  = 6
  special = false
  upper   = false
}

resource "random_string" "token_secret" {
  length  = 16
  special = false
  upper   = false
}

############################
# Resource group & network
############################
resource "azurerm_resource_group" "rg" {
  name     = "${var.prefix}-rg"
  location = var.location
}

resource "azurerm_virtual_network" "vnet" {
  name                = "${var.prefix}-vnet"
  address_space       = ["10.10.0.0/16"]
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
}

resource "azurerm_subnet" "nodes" {
  name                 = "nodes-subnet"
  resource_group_name  = azurerm_resource_group.rg.name
  virtual_network_name = azurerm_virtual_network.vnet.name
  address_prefixes     = ["10.10.1.0/24"]
}

resource "azurerm_network_security_group" "nodes" {
  name                = "${var.prefix}-nsg"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  security_rule {
    name                       = "allow-ssh"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "22"
    source_address_prefix      = var.allowed_ssh_cidr
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "allow-k8s-api"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "6443"
    source_address_prefix      = var.allowed_ssh_cidr
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "allow-nodeport"
    priority                   = 120
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "30000-32767"
    source_address_prefix      = var.allowed_ssh_cidr
    destination_address_prefix = "*"
  }
  # Node-to-node traffic inside the VNet is already allowed by Azure's default rules.
}

resource "azurerm_subnet_network_security_group_association" "nodes" {
  subnet_id                 = azurerm_subnet.nodes.id
  network_security_group_id = azurerm_network_security_group.nodes.id
}

############################
# Bootstrap scripts (cloud-init custom_data)
############################
locals {
  common_script = <<-EOT
    #!/bin/bash
    set -ex
    export DEBIAN_FRONTEND=noninteractive

    # Kubernetes requirements: no swap, kernel modules, sysctl
    swapoff -a
    sed -i '/ swap / s/^/#/' /etc/fstab

    printf "overlay\nbr_netfilter\n" > /etc/modules-load.d/k8s.conf
    modprobe overlay
    modprobe br_netfilter

    printf "net.bridge.bridge-nf-call-iptables=1\nnet.bridge.bridge-nf-call-ip6tables=1\nnet.ipv4.ip_forward=1\n" > /etc/sysctl.d/k8s.conf
    sysctl --system

    # Container runtime
    apt-get update
    apt-get install -y apt-transport-https ca-certificates curl gpg containerd
    mkdir -p /etc/containerd
    containerd config default > /etc/containerd/config.toml
    sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
    systemctl enable containerd
    systemctl restart containerd

    # kubeadm, kubelet, kubectl
    mkdir -p -m 755 /etc/apt/keyrings
    curl -fsSL https://pkgs.k8s.io/core:/stable:/${var.k8s_version}/deb/Release.key | gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
    echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${var.k8s_version}/deb/ /" > /etc/apt/sources.list.d/kubernetes.list
    apt-get update
    apt-get install -y kubelet kubeadm kubectl
    apt-mark hold kubelet kubeadm kubectl
    systemctl enable kubelet
  EOT

  control_plane_script = <<-EOT
    ${local.common_script}

    # Initialise the control plane
    kubeadm init \
      --apiserver-advertise-address=${local.cp_private_ip} \
      --apiserver-cert-extra-sans=${azurerm_public_ip.cp.ip_address} \
      --pod-network-cidr=${local.pod_cidr} \
      --token=${local.join_token} \
      --token-ttl=0

    # kubectl access for the admin user and root
    mkdir -p /home/${var.admin_username}/.kube /root/.kube
    cp /etc/kubernetes/admin.conf /home/${var.admin_username}/.kube/config
    cp /etc/kubernetes/admin.conf /root/.kube/config
    chown -R ${var.admin_username}:${var.admin_username} /home/${var.admin_username}/.kube

    # CNI (Flannel, default pod CIDR 10.244.0.0/16)
    export KUBECONFIG=/etc/kubernetes/admin.conf
    until kubectl apply -f https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml; do
      sleep 10
    done
  EOT

  worker_script = <<-EOT
    ${local.common_script}

    # Wait for the control plane API, then join (retry until it works)
    for i in $(seq 1 90); do
      if curl -sk https://${local.cp_private_ip}:6443/healthz | grep -q ok; then
        if kubeadm join ${local.cp_private_ip}:6443 \
             --token ${local.join_token} \
             --discovery-token-unsafe-skip-ca-verification; then
          break
        fi
        kubeadm reset -f
      fi
      sleep 20
    done
  EOT
}

############################
# Control plane VM
############################
resource "azurerm_public_ip" "cp" {
  name                = "${var.prefix}-cp-pip"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  allocation_method   = "Static"
  sku                 = "Standard"
}

resource "azurerm_network_interface" "cp" {
  name                = "${var.prefix}-cp-nic"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.nodes.id
    private_ip_address_allocation = "Static"
    private_ip_address            = local.cp_private_ip
    public_ip_address_id          = azurerm_public_ip.cp.id
  }
}

resource "azurerm_linux_virtual_machine" "cp" {
  name                            = "${var.prefix}-control-plane"
  location                        = azurerm_resource_group.rg.location
  resource_group_name             = azurerm_resource_group.rg.name
  size                            = var.vm_size
  admin_username                  = var.admin_username
  admin_password                  = var.admin_password
  disable_password_authentication = false
  network_interface_ids           = [azurerm_network_interface.cp.id]
  custom_data                     = base64encode(local.control_plane_script)

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
    disk_size_gb         = 64
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts-gen2"
    version   = "latest"
  }

  tags = {
    role = "control-plane"
  }
}

############################
# Worker VMs
############################
resource "azurerm_public_ip" "worker" {
  count               = var.worker_count
  name                = "${var.prefix}-worker${count.index + 1}-pip"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  allocation_method   = "Static"
  sku                 = "Standard"
}

resource "azurerm_network_interface" "worker" {
  count               = var.worker_count
  name                = "${var.prefix}-worker${count.index + 1}-nic"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.nodes.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.worker[count.index].id
  }
}

resource "azurerm_linux_virtual_machine" "worker" {
  count                           = var.worker_count
  name                            = "${var.prefix}-worker${count.index + 1}"
  location                        = azurerm_resource_group.rg.location
  resource_group_name             = azurerm_resource_group.rg.name
  size                            = var.vm_size
  admin_username                  = var.admin_username
  admin_password                  = var.admin_password
  disable_password_authentication = false
  network_interface_ids           = [azurerm_network_interface.worker[count.index].id]
  custom_data                     = base64encode(local.worker_script)

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
    disk_size_gb         = 64
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts-gen2"
    version   = "latest"
  }

  tags = {
    role = "worker"
  }
}

############################
# Outputs
############################
output "control_plane_public_ip" {
  value = azurerm_public_ip.cp.ip_address
}

output "worker_public_ips" {
  value = azurerm_public_ip.worker[*].ip_address
}

output "ssh_control_plane" {
  value = "ssh ${var.admin_username}@${azurerm_public_ip.cp.ip_address}"
}

output "check_cluster" {
  value = "After ~10 min: ssh in to the control plane and run: kubectl get nodes -o wide"
}
