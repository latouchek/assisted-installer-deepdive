#!/usr/bin/env bash
# Removes what setup-ovs.sh created: the VLAN ports and their IPs, trunk0, then (after a second
# confirmation) the ovsbr0 bridge. Run 'terraform destroy' first, or the osp-trunk-network VMs lose their links.
set -euo pipefail
BRIDGE=ovsbr0
VLANS="20 21 22 23 24 25"

ovs-vsctl br-exists "$BRIDGE" 2>/dev/null || { echo "bridge $BRIDGE does not exist, nothing to do"; exit 0; }
echo "This removes the ports vlan${VLANS// /, vlan}, trunk0 and external0 from $BRIDGE, and their IPs."
read -r -p "Continue? [y/N] " r
[[ "$r" =~ ^[yY]$ ]] || { echo "Cancelled."; exit 0; }

for vlan in $VLANS; do
  iface="vlan$vlan"
  if ovs-vsctl list-ports "$BRIDGE" | grep -qx "$iface"; then
    ip addr flush dev "$iface" 2>/dev/null || true
    ovs-vsctl del-port "$BRIDGE" "$iface"
    echo "port $iface removed"
  fi
done
for p in trunk0 external0; do
  if ovs-vsctl list-ports "$BRIDGE" | grep -qx "$p"; then
    ip addr flush dev "$p" 2>/dev/null || true
    ovs-vsctl del-port "$BRIDGE" "$p"; echo "port $p removed"
  fi
done

read -r -p "Remove the bridge $BRIDGE too? [y/N] " r
if [[ "$r" =~ ^[yY]$ ]]; then ovs-vsctl del-br "$BRIDGE"; echo "bridge $BRIDGE removed"; fi
rm -f /etc/sysctl.d/99-ovs-lab.conf
echo "Done."
