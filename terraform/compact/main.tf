# Compact cluster: 3 control-plane nodes (schedulable) on libvirt (provider dmacvicar/libvirt v0.9.x).
# Each node: 2 NICs on lab-net (bond0 active-backup in nmstate/compact/), OS disk + data disk.
# Same rules as terraform/sno: machine type "pc", `running = true`, serial console.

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

variable "pool" {
  type    = string
  default = "images"
}

variable "network" {
  type    = string
  default = "lab-net"
}

variable "nodes" {
  description = "Node name -> MACs of its 2 NICs: must match nmstate/compact/<name>.yaml"
  type        = map(list(string))
  default = {
    compact-master0 = ["ba:bb:cc:22:00:10", "ba:bb:cc:22:00:11"]
    compact-master1 = ["ba:bb:cc:22:01:10", "ba:bb:cc:22:01:11"]
    compact-master2 = ["ba:bb:cc:22:02:10", "ba:bb:cc:22:02:11"]
  }
}

variable "vcpu" {
  type    = number
  default = 8
}

variable "memory_mib" {
  type    = number
  default = 24576
}

variable "os_disk_gib" {
  type    = number
  default = 120
}

variable "data_disk_gib" {
  description = "Second disk (vdb), left empty for LVM Storage / ODF"
  type        = number
  default     = 100
}

variable "iso_path" {
  type    = string
  default = "/var/lib/libvirt/images/discovery-compact.iso"
}

resource "libvirt_volume" "os" {
  for_each      = var.nodes
  name          = "${each.key}-os.qcow2"
  pool          = var.pool
  capacity      = var.os_disk_gib
  capacity_unit = "GiB"
  target = {
    format = { type = "qcow2" }
  }
}

resource "libvirt_volume" "data" {
  for_each      = var.nodes
  name          = "${each.key}-data.qcow2"
  pool          = var.pool
  capacity      = var.data_disk_gib
  capacity_unit = "GiB"
  target = {
    format = { type = "qcow2" }
  }
}

resource "libvirt_domain" "node" {
  for_each    = var.nodes
  name        = each.key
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
    boot_devices = [{ dev = "hd" }, { dev = "cdrom" }]
  }

  devices = {
    disks = [
      {
        device = "disk"
        driver = { name = "qemu", type = "qcow2" }
        source = { volume = { pool = var.pool, volume = libvirt_volume.os[each.key].name } }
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
        source = { volume = { pool = var.pool, volume = libvirt_volume.data[each.key].name } }
        target = { dev = "vdb", bus = "virtio" }
      },
    ]

    interfaces = [for mac in each.value : {
      mac    = { address = mac }
      model  = { type = "virtio" }
      source = { network = { network = var.network } }
    }]

    graphics = [{ vnc = { listen = "0.0.0.0", auto_port = true } }]
    serials  = [{ target = { type = "isa-serial", port = 0 } }]
    consoles = [{ target = { type = "serial", port = 0 } }]
  }
}

output "names" {
  value = keys(libvirt_domain.node)
}
