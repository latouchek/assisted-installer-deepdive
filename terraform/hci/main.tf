# One node of hci-cluster on one host (libvirt_uri), a workspace per node: scripts/hci-vms.sh gives every value.
# Two disks only: the Assisted Installer gives every disk but the first to Ceph. q35: the card sits behind a PCIe port, the NIC is enp1s0.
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
  type = string
}

variable "name" {
  type = string
}

variable "pool" {
  type = string
}

variable "network" {
  type = string
}

variable "mac" {
  type = string
}

variable "vcpu" {
  type = number
}

variable "memory_mib" {
  type = number
}

variable "os_disk_gib" {
  type = number
}

variable "data_disk_gib" {
  type = number
}

variable "iso_path" {
  type = string
}

variable "autostart" {
  type = bool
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

resource "libvirt_domain" "node" {
  name        = var.name
  type        = "kvm"
  memory      = var.memory_mib
  memory_unit = "MiB"
  vcpu        = var.vcpu
  autostart   = var.autostart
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
    type_machine = "q35"
    boot_devices = [{ dev = "hd" }, { dev = "cdrom" }]
  }

  devices = {
    # cache none: etcd suffers less when its disk is saturated by large writes (docs/18-compact-three-hosts.md, scripts/hci-etcd-disk-test.sh)
    disks = [
      {
        device = "disk"
        driver = { name = "qemu", type = "qcow2", cache = "none" }
        source = { volume = { pool = var.pool, volume = libvirt_volume.os.name } }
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
        driver = { name = "qemu", type = "qcow2", cache = "none" }
        source = { volume = { pool = var.pool, volume = libvirt_volume.data.name } }
        target = { dev = "vdb", bus = "virtio" }
      },
    ]

    interfaces = [{
      mac    = { address = var.mac }
      model  = { type = "virtio" }
      source = { network = { network = var.network } }
    }]

    hostdevs = length(local.pci_devices) == 0 ? null : [for d in local.pci_devices : {
      managed    = true
      subsys_pci = { source = { address = d } }
    }]

    graphics = [{ vnc = { listen = "0.0.0.0", auto_port = true } }]
    serials  = [{ target = { type = "isa-serial", port = 0 } }]
    consoles = [{ target = { type = "serial", port = 0 } }]
  }
}
