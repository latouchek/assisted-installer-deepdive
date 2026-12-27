# Spoke VM for GitOps ZTP (provider dmacvicar/libvirt v0.9.x, 100% HCL schema).
# The defaults describe spoke01 (workspace "default"); other spokes have a .tfvars file and a workspace.
#
# The VM is defined but left powered off (running = false): the hub powers it on, mounts the discovery
# ISO and sets the boot device through Redfish, like it would with the BMC of a physical server. The
# Redfish endpoint is sushy-tools on the host (lab/sushy/), which drives this VM through libvirt.
#
# Same rules as the SNO of assisted-installer-deepdive:
# - machine type "pc" (i440fx) by default; q35 for a VM with a GPU (spoke04): the GPU sits behind a PCIe root port
#   and the NICs are enp1s0... instead of ens3... (docs/16-gpu-passthrough.md)
# - the MAC address must match bootMACAddress and the nodeNetwork interface of the ClusterInstance

terraform {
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
  default = "spoke01-node0"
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
  type        = string
  default     = "ba:bb:cc:11:90:20"
  description = "first NIC (ens3), on var.network: the machine network of the cluster"
}

variable "extra_nics" {
  type        = list(object({ mac = string, network = string, port_group = optional(string) }))
  default     = []
  description = "more NICs, in order (ens4, ens5...); port_group = a port group of an Open vSwitch network (vlan-all = trunk)"
}

variable "vcpu" {
  type    = number
  default = 16
}

variable "memory_mib" {
  type    = number
  default = 49152
}

variable "os_disk_gib" {
  type    = number
  default = 120
}

variable "data_disk_gib" {
  type        = number
  default     = 100
  description = "vdb: the volume group of LVM Storage (StorageClass lvms-vg1), or a Ceph OSD (hci01)"
}

variable "machine_type" {
  type        = string
  default     = "pc"
  description = "pc (i440fx) or q35 (PCIe root ports, for a passed GPU)"
  validation {
    condition     = contains(["pc", "q35"], var.machine_type)
    error_message = "machine_type: pc or q35."
  }
}

variable "pci_passthrough" {
  type        = list(string)
  default     = []
  description = "PCI devices of the VM host given to the VM, every function of the IOMMU group, as lspci -D prints them. The host binds them to vfio-pci first: scripts/host-pci-passthrough.sh"
  validation {
    condition     = alltrue([for a in var.pci_passthrough : can(regex("^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\\.[0-7]$", a))])
    error_message = "pci_passthrough: full PCI addresses, e.g. 0000:01:00.0."
  }
}

locals {
  pci_devices = [for a in var.pci_passthrough : {
    domain   = parseint(split(":", a)[0], 16)
    bus      = parseint(split(":", a)[1], 16)
    slot     = parseint(split(".", split(":", a)[2])[0], 16)
    function = parseint(split(".", a)[1], 16)
  }]
}

resource "libvirt_volume" "os" {
  name          = "${var.name}-os.qcow2"
  pool          = var.pool
  capacity      = var.os_disk_gib
  capacity_unit = "GiB"
  target        = { format = { type = "qcow2" } }
}

resource "libvirt_volume" "data" {
  name          = "${var.name}-data.qcow2"
  pool          = var.pool
  capacity      = var.data_disk_gib
  capacity_unit = "GiB"
  target        = { format = { type = "qcow2" } }
}

resource "libvirt_domain" "spoke" {
  name        = var.name
  type        = "kvm"
  memory      = var.memory_mib
  memory_unit = "MiB"
  vcpu        = var.vcpu
  autostart   = false # power is managed by the hub (Redfish)
  running     = false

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
    boot_devices = [{ dev = "hd" }]
  }

  devices = {
    # No CD-ROM here: sushy-tools adds one when the hub inserts the virtual media.
    disks = [
      {
        device = "disk"
        driver = { name = "qemu", type = "qcow2" }
        source = { volume = { pool = var.pool, volume = libvirt_volume.os.name } }
        target = { dev = "vda", bus = "virtio" }
      },
      {
        device = "disk"
        driver = { name = "qemu", type = "qcow2" }
        source = { volume = { pool = var.pool, volume = libvirt_volume.data.name } }
        target = { dev = "vdb", bus = "virtio" }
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

    # null (not []) without passthrough: no change for the other spokes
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
  value = libvirt_domain.spoke.name
}

output "uuid" {
  value = libvirt_domain.spoke.uuid
}
