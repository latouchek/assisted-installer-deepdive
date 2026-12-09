# Lab networks and storage pools (provider dmacvicar/libvirt 0.9.x), created once per host.
#
#   lab-net            NAT, 10.17.3.0/24, no DHCP. OpenShift machine network: every node, API, Ingress.
#                      The host (10.17.3.1) is the gateway, DNS (dnsmasq) and NTP (chronyd) of the lab.
#                      Variables: lab_subnet_prefix (another /24, same value as LAB_SUBNET_PREFIX in
#                      config/lab.env), lab_forward_mode = bridge + lab_bridge: lab-net on the LAN (docs/13-lab-subnet.md).
#   osp-trunk-network  Open vSwitch bridge ovsbr0. Port group vlan-native (default, untagged) or vlan-all
#                      (trunk, VLANs 20-25). The SNO bonds two NICs on it (bond2): VLAN networks for
#                      OVN-Kubernetes localnet / User Defined Networks, or OpenStack (RHOSO) networks.
#                      setup-ovs.sh creates ovsbr0 and gives the host an IP on each VLAN (10.<vlan>.0.1/24).
#   rhoso-ctlplane     NAT, 192.168.122.0/24, DHCP from .100. Secondary network of the SNO (ens6, static 192.168.122.10).
#
#   pool images        /var/lib/libvirt/images: VM disks and discovery ISOs
#   pool default       /var/lib/libvirt/default
#
# Host with these networks already defined: skip this configuration (docs/00-lab-setup.md). A stock libvirt
# install has a network 'default' on 192.168.122.0/24 and a pool 'default' on /var/lib/libvirt/images that
# conflict with rhoso-ctlplane and the images pool: remove them first (docs/00-lab-setup.md).

terraform {
  required_version = ">= 1.5"
  required_providers {
    libvirt = {
      source  = "dmacvicar/libvirt"
      version = "~> 0.9"
    }
    null = {
      source  = "hashicorp/null"
      version = "~> 3.2"
    }
  }
}

provider "libvirt" {
  uri = "qemu:///system"
}

variable "lab_subnet_prefix" {
  description = "First three bytes of lab-net (/24). Same value as LAB_SUBNET_PREFIX in config/lab.env."
  type        = string
  default     = "10.17.3"
  validation {
    condition     = can(regex("^[0-9]{1,3}\\.[0-9]{1,3}\\.[0-9]{1,3}$", var.lab_subnet_prefix))
    error_message = "lab_subnet_prefix: three bytes, such as 10.17.4."
  }
}

variable "lab_forward_mode" {
  description = "lab-net: nat (default, a network of the host, which is its gateway) or bridge (plugged into the Linux bridge lab_bridge of the LAN, lan-bridge.sh: the VMs get LAN addresses)."
  type        = string
  default     = "nat"
  validation {
    condition     = contains(["nat", "bridge"], var.lab_forward_mode)
    error_message = "lab_forward_mode: nat or bridge."
  }
}

variable "lab_bridge" {
  description = "Linux bridge of the LAN, for lab_forward_mode = bridge (created by lan-bridge.sh)."
  type        = string
  default     = "br0"
}

resource "libvirt_network" "lab" {
  name      = "lab-net"
  autostart = true
  forward = {
    mode = var.lab_forward_mode
  }
  # bridge: no address, DHCP or DNS from libvirt, the LAN provides the gateway
  bridge = var.lab_forward_mode == "bridge" ? { name = var.lab_bridge } : null
  ips = var.lab_forward_mode == "bridge" ? null : [{
    address = "${var.lab_subnet_prefix}.1"
    prefix  = 24
    family  = "ipv4"
  }]
  dns = var.lab_forward_mode == "bridge" ? null : {
    enable              = "yes"
    forward_plain_names = "yes"
  }
}

# Open vSwitch on the host: bridge ovsbr0, trunk port, one host interface per VLAN. Idempotent.
resource "null_resource" "ovs" {
  triggers = {
    script = filesha256("${path.module}/setup-ovs.sh")
  }
  provisioner "local-exec" {
    command = "${path.module}/setup-ovs.sh"
  }
}

resource "libvirt_network" "osp_trunk" {
  name      = "osp-trunk-network"
  autostart = true
  forward = {
    mode = "bridge"
  }
  bridge = {
    name = "ovsbr0"
  }
  virtual_port = {
    params = {
      open_v_switch = {}
    }
  }
  port_groups = [
    {
      name    = "vlan-native"
      default = "yes"
      vlan = {
        tags = [{ id = 1, native_mode = "untagged" }]
      }
    },
    {
      name = "vlan-all"
      vlan = {
        trunk = "yes"
        tags = [
          { id = 1, native_mode = "untagged" },
          { id = 20 }, { id = 21 }, { id = 22 }, { id = 23 }, { id = 24 }, { id = 25 },
        ]
      }
    },
  ]
  depends_on = [null_resource.ovs]
}

resource "libvirt_network" "rhoso_ctlplane" {
  name      = "rhoso-ctlplane"
  autostart = true
  forward = {
    mode = "nat"
  }
  ips = [{
    address = "192.168.122.1"
    netmask = "255.255.255.0"
    dhcp = {
      ranges = [{ start = "192.168.122.100", end = "192.168.122.254" }] # below .100: static IPs (SNO ens6 = .10)
    }
  }]
}

resource "libvirt_pool" "images" {
  name = "images"
  type = "dir"
  target = {
    path = "/var/lib/libvirt/images"
  }
}

resource "libvirt_pool" "default" {
  name = "default"
  type = "dir"
  target = {
    path = "/var/lib/libvirt/default"
  }
}
