#!/usr/bin/env bash
# Open vSwitch setup for the osp-trunk-network libvirt network. Idempotent, run by terraform (null_resource).
#   ovsbr0           the bridge the VMs plug into (libvirt network osp-trunk-network)
#   trunk0           internal port carrying VLANs 20-25
#   vlan20..vlan25   internal ports of the host, one per VLAN, IP 10.<vlan>.0.1/24: the host is the
#                    gateway of each VLAN network
#   external0        internal port without tag, IP 10.0.0.1/24: a flat (untagged) network
# The OVS database keeps the bridge and the ports across reboots, not the IPs nor the link state: run this
# script again after a reboot, or enable lab-ovs.service (docs/00-lab-setup.md).
# Needs the openvswitch package and the service running (systemctl enable --now openvswitch).
set -euo pipefail
BRIDGE=ovsbr0
VLANS="20 21 22 23 24 25"

command -v ovs-vsctl >/dev/null || { echo "ovs-vsctl not found: install openvswitch" >&2; exit 1; }

if ! ovs-vsctl br-exists "$BRIDGE" 2>/dev/null; then
  ovs-vsctl add-br "$BRIDGE"
  echo "bridge $BRIDGE created"
fi

if ! ovs-vsctl list-ports "$BRIDGE" | grep -qx trunk0; then
  ovs-vsctl add-port "$BRIDGE" trunk0 -- set interface trunk0 type=internal
  ovs-vsctl set port trunk0 trunks="${VLANS// /,}"
  echo "port trunk0 created (trunks ${VLANS// /,})"
fi
ip link set trunk0 up 2>/dev/null || true

for vlan in $VLANS; do
  iface="vlan$vlan"
  addr="10.$vlan.0.1/24"
  if ! ovs-vsctl list-ports "$BRIDGE" | grep -qx "$iface"; then
    ovs-vsctl add-port "$BRIDGE" "$iface" -- set interface "$iface" type=internal
    ovs-vsctl set port "$iface" tag="$vlan"
    echo "port $iface created (VLAN $vlan)"
  fi
  ip link set "$iface" up 2>/dev/null || true
  ip addr show dev "$iface" | grep -q "$addr" || { ip addr add "$addr" dev "$iface"; echo "$addr on $iface"; }
done

# Flat network: untagged traffic, the native VLAN of the trunk
if ! ovs-vsctl list-ports "$BRIDGE" | grep -qx external0; then
  ovs-vsctl add-port "$BRIDGE" external0 -- set interface external0 type=internal
  echo "port external0 created (untagged)"
fi
ip link set external0 up 2>/dev/null || true
ip addr show dev external0 | grep -q "10.0.0.1/24" || { ip addr add 10.0.0.1/24 dev external0; echo "10.0.0.1/24 on external0"; }

# Routing between the VLAN networks and the outside
sysctl -qw net.ipv4.ip_forward=1
echo 'net.ipv4.ip_forward = 1' > /etc/sysctl.d/99-ovs-lab.conf
echo "Open vSwitch ready: $(ovs-vsctl list-ports "$BRIDGE" | tr '\n' ' ')"
