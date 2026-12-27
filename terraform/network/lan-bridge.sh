#!/usr/bin/env bash
# Puts the LAN interface of the host in a Linux bridge, so that VMs plugged into the bridge get an address
# on the LAN, next to the host (docs/13-lab-subnet.md). NetworkManager, idempotent.
#
#   lan-bridge.sh <nic> [bridge]              create the bridge (default br0) and switch to it
#   lan-bridge.sh --confirm <nic> [bridge]    keep it: cancel the automatic rollback
#   lan-bridge.sh --rollback <nic> [bridge]   back to the former profile of <nic>
#
# The switch cuts the network of the host for a few seconds. It runs in a transient systemd unit, so it
# goes on if the SSH session that started it drops, and it protects the access to the host twice:
#   - after the switch, the bridge must get the former IPv4 address of <nic> and reach the gateway within
#     90 s, otherwise the former profile comes back at once;
#   - a timer rolls back after DEADMAN seconds (default 300) unless --confirm cancels it: run it from a new
#     SSH session once the host answers through the bridge.
# The bridge takes the MAC address of <nic>: a DHCP server gives it the same lease. The former profile is
# kept (autoconnect off) for the rollback.
set -euo pipefail
SELF=$(readlink -f "$0")
MODE=setup
case "${1:-}" in --confirm|--rollback) MODE=${1#--}; shift ;; esac
NIC=${1:?usage: $0 [--confirm|--rollback] <nic> [bridge]}
BR=${2:-br0}
PORT="$BR-port-$NIC"
STATE=/var/lib/lan-bridge-$BR.env
log() { echo "$(date +%T) $*"; }

rollback() {
  # shellcheck disable=SC1090
  source "$STATE"
  log "rollback: back to profile '$OLD' on $NIC"
  nmcli connection modify "$OLD" connection.autoconnect yes || true
  nmcli connection down "$BR" 2>/dev/null || true
  nmcli connection delete "$PORT" 2>/dev/null || true
  nmcli connection delete "$BR" 2>/dev/null || true
  nmcli connection up "$OLD"
  systemctl stop "lan-bridge-deadman-$BR.timer" 2>/dev/null || true
}

switch() {
  # shellcheck disable=SC1090
  source "$STATE"
  log "switch: $NIC into $BR (expected address $ADDR, gateway $GW)"
  # Activating the port activates its bridge. A second "up" of the bridge would release the port, and the former
  # profile, still in autoconnect, could take the NIC back: no DHCP answer, rollback (blank Fedora 44, 2026-12-27).
  nmcli connection up "$PORT" || true
  nmcli -g GENERAL.STATE device show "$BR" 2>/dev/null | grep -qE '^([4-9]0|100)' || nmcli connection up "$BR" || true
  for _ in $(seq 1 18); do
    if ip -4 -o addr show dev "$BR" | grep -q " $ADDR/" && ping -c1 -W2 "$GW" >/dev/null 2>&1; then
      nmcli connection modify "$OLD" connection.autoconnect no
      log "switch: OK, $BR has $ADDR and reaches $GW"
      return 0
    fi
    sleep 5
  done
  log "switch: $BR did not get $ADDR or does not reach $GW"
  rollback
}

case "$MODE" in
  confirm)
    systemctl stop "lan-bridge-deadman-$BR.timer" 2>/dev/null || true
    log "$BR kept: automatic rollback cancelled"
    exit 0 ;;
  rollback) rollback; exit 0 ;;
esac

# Hidden step: the switch itself, run by the transient unit
if [ "${LAN_BRIDGE_SWITCH:-}" = 1 ]; then switch; exit 0; fi

if nmcli -g GENERAL.STATE device show "$BR" 2>/dev/null | grep -q '^100' \
   && [ "$(nmcli -g GENERAL.CONNECTION device show "$NIC")" = "$PORT" ]; then
  log "$NIC is already a port of $BR: nothing to do"
  exit 0
fi

OLD=$(nmcli -g GENERAL.CONNECTION device show "$NIC")
[ -n "$OLD" ] || { echo "no active NetworkManager profile on $NIC" >&2; exit 1; }
MAC=$(cat "/sys/class/net/$NIC/address")
ADDR=$(ip -4 -o addr show dev "$NIC" | awk '{print $4}' | cut -d/ -f1 | head -1)
GW=$(ip -4 route show default dev "$NIC" | awk '{print $3}' | head -1)
[ -n "$ADDR" ] && [ -n "$GW" ] || { echo "$NIC has no IPv4 address or no default route" >&2; exit 1; }
printf 'OLD=%q\nADDR=%q\nGW=%q\n' "$OLD" "$ADDR" "$GW" > "$STATE"

# The bridge gets the IP settings of the former profile (DHCP or static), and its MAC address
M4=$(nmcli -g ipv4.method connection show "$OLD")
M6=$(nmcli -g ipv6.method connection show "$OLD")
ARGS=(ipv4.method "$M4" ipv6.method "$M6")
if [ "$M4" = manual ]; then
  ARGS+=(ipv4.addresses "$(nmcli -g ipv4.addresses connection show "$OLD")"
         ipv4.gateway "$(nmcli -g ipv4.gateway connection show "$OLD")"
         ipv4.dns "$(nmcli -g ipv4.dns connection show "$OLD")")
fi
nmcli connection delete "$PORT" "$BR" >/dev/null 2>&1 || true
nmcli connection add type bridge ifname "$BR" con-name "$BR" bridge.stp no bridge.forward-delay 0 \
  bridge.mac-address "$MAC" connection.autoconnect yes "${ARGS[@]}" >/dev/null
# The port matches the NIC by MAC address, not by name: a PCIe device added to the host (a GPU dock) shifts
# the bus numbers and renames the NIC (enp46s0 -> enp47s0), and a port bound to the old name leaves the
# bridge without uplink and the VMs off the LAN (docs/troubleshooting.md).
nmcli connection add type ethernet con-name "$PORT" ethernet.mac-address "$MAC" master "$BR" slave-type bridge \
  connection.autoconnect yes connection.autoconnect-priority 100 >/dev/null
log "profiles $BR and $PORT created (former profile: '$OLD', $ADDR via $GW)"

systemd-run --quiet --unit "lan-bridge-deadman-$BR" --on-active="${DEADMAN:-300}" "$SELF" --rollback "$NIC" "$BR"
systemd-run --quiet --unit "lan-bridge-switch-$BR" --setenv=LAN_BRIDGE_SWITCH=1 "$SELF" "$NIC" "$BR"
log "switch started (journalctl -u lan-bridge-switch-$BR). Rollback in ${DEADMAN:-300} s unless: $SELF --confirm $NIC $BR"
