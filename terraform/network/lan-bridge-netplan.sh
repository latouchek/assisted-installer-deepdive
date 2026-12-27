#!/usr/bin/env bash
# lan-bridge.sh for a host whose LAN interface is managed by netplan + systemd-networkd (Ubuntu Server): puts the
# interface in a Linux bridge, so that VMs plugged into the bridge are on the LAN (docs/13-lab-subnet.md).
#
#   lan-bridge-netplan.sh <nic> [bridge]              create the bridge (default br0) and switch to it
#   lan-bridge-netplan.sh --confirm <nic> [bridge]    keep it: cancel the automatic rollback
#   lan-bridge-netplan.sh --rollback <nic> [bridge]   remove the bridge, back to the former configuration
#
# Same protections as lan-bridge.sh: the switch runs in a transient systemd unit, the bridge must get the former IPv4
# address by DHCP (it has the MAC address of the NIC) and reach the gateway within 90 s, and a timer rolls back after
# DEADMAN seconds (default 300) unless --confirm cancels it, from a new SSH session.
# Only one file is added, /etc/netplan/60-lan-<bridge>.yaml: the files of the installer are not changed.
set -euo pipefail
SELF=$(readlink -f "$0")
MODE=setup
case "${1:-}" in --confirm|--rollback) MODE=${1#--}; shift ;; esac
NIC=${1:?usage: $0 [--confirm|--rollback] <nic> [bridge]}
BR=${2:-br0}
FILE=/etc/netplan/60-lan-$BR.yaml
STATE=/var/lib/lan-bridge-$BR.env
log() { echo "$(date +%T) $*"; }

rollback() {
  log "rollback: $NIC back to its former configuration"
  rm -f "$FILE"
  ip link set "$NIC" nomaster 2>/dev/null || true
  ip link delete "$BR" 2>/dev/null || true
  netplan apply
  systemctl stop "lan-bridge-deadman-$BR.timer" 2>/dev/null || true
}

case "$MODE" in
  confirm) systemctl stop "lan-bridge-deadman-$BR.timer" 2>/dev/null || true; log "$BR kept: automatic rollback cancelled"; exit 0 ;;
  rollback) rollback; exit 0 ;;
esac

if [ "${LAN_BRIDGE_SWITCH:-}" = 1 ]; then     # hidden step, run by the transient unit
  # shellcheck disable=SC1090
  source "$STATE"
  log "switch: $NIC into $BR (expected address $ADDR, gateway $GW)"
  netplan apply || true
  for _ in $(seq 1 30); do
    if ip -4 -o addr show dev "$BR" 2>/dev/null | grep -q " $ADDR/" && ping -c1 -W2 "$GW" >/dev/null 2>&1; then
      log "switch: OK, $BR has $ADDR and reaches $GW"; exit 0
    fi
    sleep 3
  done
  log "switch: $BR did not get $ADDR or does not reach $GW"
  rollback; exit 0
fi

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
if [ "$(basename "$(readlink "/sys/class/net/$NIC/master" 2>/dev/null)" 2>/dev/null)" = "$BR" ]; then
  log "$NIC is already a port of $BR: nothing to do"; exit 0
fi
MAC=$(cat "/sys/class/net/$NIC/address")
ADDR=$(ip -4 -o addr show dev "$NIC" | awk '{print $4}' | cut -d/ -f1 | head -1)
GW=$(ip -4 route show default dev "$NIC" | awk '{print $3}' | head -1)
[ -n "$ADDR" ] && [ -n "$GW" ] || { echo "$NIC has no IPv4 address or no default route" >&2; exit 1; }
ip -4 route show default dev "$NIC" | grep -q 'proto dhcp' || { echo "$NIC is not configured by DHCP: write $FILE by hand" >&2; exit 1; }
printf 'ADDR=%q\nGW=%q\n' "$ADDR" "$GW" > "$STATE"
(umask 077; cat > "$FILE" <<YAML
# Written by terraform/network/lan-bridge-netplan.sh: $NIC in the bridge $BR, for the VMs of the lab
network:
  version: 2
  ethernets:
    $NIC:
      dhcp4: false
      dhcp6: false
      accept-ra: false
  bridges:
    $BR:
      interfaces: [$NIC]
      macaddress: $MAC
      dhcp4: true
      dhcp6: true
      dhcp-identifier: mac
      parameters:
        stp: false
        forward-delay: 0
YAML
)
netplan generate || { rm -f "$FILE"; echo "netplan refuses the configuration: nothing changed" >&2; exit 1; }
systemd-run --quiet --unit "lan-bridge-deadman-$BR" --on-active="${DEADMAN:-300}" "$SELF" --rollback "$NIC" "$BR"
systemd-run --quiet --unit "lan-bridge-switch-$BR" --setenv=LAN_BRIDGE_SWITCH=1 "$SELF" "$NIC" "$BR"
log "switch started (journalctl -u lan-bridge-switch-$BR). Rollback in ${DEADMAN:-300} s unless: $SELF --confirm $NIC $BR"
