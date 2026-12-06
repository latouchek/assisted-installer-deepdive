# Lab network and storage pool (provider dmacvicar/libvirt v0.9.x).
# Skip this if your host already has an equivalent network/pool: the scripts only need their names
# (LAB_NETWORK and LIBVIRT_POOL in config/lab.env).
#
# lab-net: NAT, 10.17.3.0/24, host = 10.17.3.1, NO DHCP (nodes use static IPs from nmstate).
# DNS for the clusters is served by dnsmasq on the host (config/dnsmasq-ocp.conf), not by libvirt.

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
  uri = "qemu:///system"
}

resource "libvirt_network" "lab" {
  name      = "lab-net"
  autostart = true
  forward = {
    mode = "nat"
  }
  ips = [{
    address = "10.17.3.1"
    prefix  = 24
    family  = "ipv4"
  }]
  dns = {
    enable              = "yes"
    forward_plain_names = "yes"
  }
}

resource "libvirt_pool" "images" {
  name = "images"
  type = "dir"
  target = {
    path = "/var/lib/libvirt/images"
  }
}
