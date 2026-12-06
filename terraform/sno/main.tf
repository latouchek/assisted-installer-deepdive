# Single Node OpenShift VM on libvirt (provider dmacvicar/libvirt v0.9.x, 100% HCL schema).
#
# Lessons learned (see docs/troubleshooting.md):
# - machine type "pc" (i440fx): q35 + RHCOS 9.6 leaves the virtio NICs in D3cold (no network in the guest)
# - `running = true` is required with v0.9.x, otherwise the domain is defined but stays off
# - serials + consoles are both needed for `virsh console`

terraform {
  required_version = ">= 1.5"
  required_providers {
    libvirt = {
      source  = "dmacvicar/libvirt"
      version = "~> 0.9"
    }
  }
}

provider "libvirt" {
  uri = var.libvirt_uri
}

variable "libvirt_uri" {
  type    = string
  default = "qemu:///system"
}

variable "name" {
  type    = string
  default = "sno-hub"
}

variable "pool" {
  type    = string
  default = "images"
}

variable "network" {
  type    = string
  default = "lab-net"
}

variable "mac" {
  description = "MAC of the primary NIC: must match nmstate/sno/<name>.yaml"
  type        = string
  default     = "ba:bb:cc:11:82:20"
}

variable "extra_nics" {
  description = "NICs after the primary one, in order (ens4, ens5, ens6): must match nmstate/sno/<name>.yaml. [] for a single NIC (examples/sno-1nic). port_group: libvirt port group of the network (vlan-all = trunk of VLANs 20-25 on osp-trunk-network)"
  type        = list(object({ mac = string, network = string, port_group = optional(string) }))
  default = [
    { mac = "ba:bb:cc:11:83:20", network = "osp-trunk-network", port_group = "vlan-all" }, # ens4, bond2 leg
    { mac = "ba:bb:cc:11:84:20", network = "osp-trunk-network", port_group = "vlan-all" }, # ens5, bond2 leg
    { mac = "ba:bb:cc:11:85:20", network = "rhoso-ctlplane" },                             # ens6, 192.168.122.10
  ]
}

variable "vcpu" {
  type    = number
  default = 24
}

variable "memory_mib" {
  type    = number
  default = 96000
}

variable "disk_gib" {
  description = "Size of each of the 3 disks: vda (OS), vdb (LVM Storage), vdc (/var/lib/containers)"
  type        = number
  default     = 130
}

variable "iso_path" {
  type    = string
  default = "/var/lib/libvirt/images/discovery-hub-cluster.iso"
}

locals {
  disks = ["os", "data", "containers"]
}

resource "libvirt_volume" "disk" {
  for_each      = toset(local.disks)
  name          = "${var.name}-${each.key}.qcow2"
  pool          = var.pool
  capacity      = var.disk_gib
  capacity_unit = "GiB"
  target = {
    format = { type = "qcow2" }
  }
}

resource "libvirt_domain" "sno" {
  name        = var.name
  type        = "kvm"
  memory      = var.memory_mib
  memory_unit = "MiB"
  vcpu        = var.vcpu
  autostart   = true
  running     = true

  cpu = {
    mode = "host-passthrough"
  }

  features = {
    acpi = true
    apic = {}
  }

  os = {
    type         = "hvm"
    type_arch    = "x86_64"
    type_machine = "pc"
    # Empty disk at first boot -> boots the ISO. After the install writes vda -> boots vda.
    boot_devices = [{ dev = "hd" }, { dev = "cdrom" }]
  }

  devices = {
    disks = [
      {
        device = "disk"
        driver = { name = "qemu", type = "qcow2" }
        source = { volume = { pool = var.pool, volume = libvirt_volume.disk["os"].name } }
        target = { dev = "vda", bus = "virtio" }
      },
      {
        device    = "cdrom"
        read_only = true
        driver    = { name = "qemu", type = "raw" }
        source    = { file = { file = var.iso_path } }
        target    = { dev = "sda", bus = "sata" }
      },
      {
        device = "disk"
        driver = { name = "qemu", type = "qcow2" }
        source = { volume = { pool = var.pool, volume = libvirt_volume.disk["data"].name } }
        target = { dev = "vdb", bus = "virtio" }
      },
      {
        device = "disk"
        driver = { name = "qemu", type = "qcow2" }
        source = { volume = { pool = var.pool, volume = libvirt_volume.disk["containers"].name } }
        target = { dev = "vdc", bus = "virtio" }
      },
    ]

    interfaces = concat(
      [{
        mac    = { address = var.mac }
        model  = { type = "virtio" }
        source = { network = { network = var.network } }
      }],
      [for n in var.extra_nics : {
        mac    = { address = n.mac }
        model  = { type = "virtio" }
        source = { network = { network = n.network, port_group = n.port_group } }
      }]
    )

    graphics = [{ vnc = { listen = "0.0.0.0", auto_port = true } }]
    serials  = [{ target = { type = "isa-serial", port = 0 } }]
    consoles = [{ target = { type = "serial", port = 0 } }]
  }
}

output "name" {
  value = libvirt_domain.sno.name
}
