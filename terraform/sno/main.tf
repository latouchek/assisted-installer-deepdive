# Single Node OpenShift VM on libvirt (provider dmacvicar/libvirt v0.9.x, 100% HCL schema).
#
# Lessons learned (see docs/troubleshooting.md):
# - machine type "pc" (i440fx) by default: q35 + RHCOS 9.6 left the virtio NICs in D3cold (no network in the
#   guest). Not seen again with RHCOS 9.8 and 10.2 (2026-12-26): machine_type = "q35" works, the NICs are then
#   enp1s0.. instead of ens3.. (docs/16-gpu-passthrough.md)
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

variable "containers_disk_gib" {
  description = "Size of vdc (/var/lib/containers) if it must differ from disk_gib: images of the hub operators, catalogs and GPU drivers (docs/16-gpu-passthrough.md). null = disk_gib"
  type        = number
  default     = null
}

variable "machine_type" {
  description = "QEMU machine type: pc (i440fx, default) or q35 (PCIe root ports: a passed GPU sees a PCIe port). q35 renames the NICs (ens3 -> enp1s0...): the nmstate files of this repository name ens3..ens6, so a deployment with q35 is not validated yet; an installed SNO switches by hand (docs/16-gpu-passthrough.md)"
  type        = string
  default     = "pc"
  validation {
    condition     = contains(["pc", "q35"], var.machine_type)
    error_message = "machine_type: pc or q35."
  }
}

variable "iso_path" {
  type    = string
  default = "/var/lib/libvirt/images/discovery-hub-cluster.iso"
}

variable "pci_passthrough" {
  description = "Host PCI devices given to the VM (VFIO), full addresses as lspci -D prints them, every function of the IOMMU group, e.g. [\"0000:01:00.0\", \"0000:01:00.1\"] for a GPU and its audio. Set by deploy-cluster.sh from PCI_PASSTHROUGH (config/local.env). The host must bind them to vfio-pci first: scripts/host-pci-passthrough.sh, docs/16-gpu-passthrough.md"
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for a in var.pci_passthrough : can(regex("^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\\.[0-7]$", a))])
    error_message = "pci_passthrough: full PCI addresses, domain:bus:slot.function in hex, e.g. 0000:01:00.0."
  }
}

locals {
  disks = ["os", "data", "containers"]
  # "0000:01:00.0" -> { domain = 0, bus = 1, slot = 0, function = 0 }
  pci_devices = [for a in var.pci_passthrough : {
    domain   = parseint(split(":", a)[0], 16)
    bus      = parseint(split(":", a)[1], 16)
    slot     = parseint(split(".", split(":", a)[2])[0], 16)
    function = parseint(split(".", a)[1], 16)
  }]
}

resource "libvirt_volume" "disk" {
  for_each      = toset(local.disks)
  name          = "${var.name}-${each.key}.qcow2"
  pool          = var.pool
  capacity      = each.key == "containers" && var.containers_disk_gib != null ? var.containers_disk_gib : var.disk_gib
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
    type_machine = var.machine_type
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

    # PCI passthrough (GPU): managed = libvirt detaches the device from its host driver at start. With machine
    # type "pc" (i440fx) the guest sees a plain PCI device; that is enough for the NVIDIA driver.
    # null (not []) without passthrough: no change for the VMs created before this variable.
    hostdevs = length(local.pci_devices) == 0 ? null : [for d in local.pci_devices : {
      managed    = true
      subsys_pci = { source = { address = d } }
    }]

    graphics = [{ vnc = { listen = "0.0.0.0", auto_port = true } }]
    serials  = [{ target = { type = "isa-serial", port = 0 } }]
    consoles = [{ target = { type = "serial", port = 0 } }]
  }
}

output "name" {
  value = libvirt_domain.sno.name
}
