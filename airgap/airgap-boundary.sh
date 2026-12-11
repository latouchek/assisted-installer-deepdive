#!/usr/bin/env bash
# (docs/14-disconnected.md) Run on each host that runs lab VMs: airgap/airgap-boundary.sh on, check, then confirm.
# Air-gap boundary of the lab VMs on this host.
#   on       load the rules and arm an automatic rollback (off) in DEADMAN seconds
#   confirm  cancel the rollback and enable the rules at boot
#   off      remove the rules and disable them at boot
#   status   show the rules and their drop counters
#
# Two nftables tables; the traffic of the host itself (and of its podman containers) goes through neither:
#  - bridge airgap: frames of the lab VMs on br0 (MAC ba:bb:cc:11:*, survives VM restarts) may go to the LAN,
#    broadcast/multicast, IPv6 link-local/ULA, and answer connections opened from outside. The rest is dropped.
#  - inet airgap: traffic the host routes for the VM-side networks (rhoso-ctlplane NAT 192.168.122.0/24,
#    OVS VLANs 10.20-25.0.0/24, external 10.0.0.0/24) may not leave through br0 except to the LAN.
set -euo pipefail
LAN=${LAN:-192.168.8.0/24}
UPLINK=${UPLINK:-br0}
DEADMAN=${DEADMAN:-300}
SELF=$(readlink -f "$0")

rules() {
cat <<NFT
table bridge airgap
delete table bridge airgap
table bridge airgap {
  chain forward {
    type filter hook forward priority filter; policy accept;
    ether saddr & ff:ff:ff:ff:00:00 != ba:bb:cc:11:00:00 accept
    ether type arp accept
    ip daddr { $LAN, 255.255.255.255, 224.0.0.0/4 } accept
    ip6 daddr { fe80::/10, ff00::/8, fc00::/7 } accept
    ct state established,related accept
    limit rate 10/minute log prefix "airgap-drop: " level info
    counter drop
  }
}
table inet airgap
delete table inet airgap
table inet airgap {
  chain forward {
    type filter hook forward priority filter - 10; policy accept;
    oifname "$UPLINK" ip saddr { 192.168.122.0/24, 10.0.0.0/24, 10.20.0.0/24, 10.21.0.0/24, 10.22.0.0/24, 10.23.0.0/24, 10.24.0.0/24, 10.25.0.0/24 } ip daddr != $LAN counter drop
  }
}
NFT
}

case "${1:-status}" in
  on)
    modprobe nf_conntrack_bridge
    rules | nft -f -
    systemctl stop airgap-boundary-deadman.timer 2>/dev/null || true
    systemd-run --quiet --unit airgap-boundary-deadman --on-active="$DEADMAN" "$SELF" off
    echo "boundary on; automatic rollback in ${DEADMAN}s unless: $SELF confirm"
    ;;
  confirm)
    systemctl stop airgap-boundary-deadman.timer 2>/dev/null || true
    cat > /etc/systemd/system/airgap-boundary.service <<UNIT
[Unit]
Description=Air-gap boundary of the lab VMs (nftables)
After=network-online.target libvirtd.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'modprobe nf_conntrack_bridge; DEADMAN=1 $SELF rules | nft -f -'
ExecStop=/bin/sh -c 'nft delete table bridge airgap; nft delete table inet airgap; true'

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
    systemctl enable --quiet airgap-boundary.service
    systemctl start airgap-boundary.service
    echo "boundary confirmed, enabled at boot"
    ;;
  rules) rules ;;
  off)
    systemctl stop airgap-boundary-deadman.timer 2>/dev/null || true
    systemctl disable --now --quiet airgap-boundary.service 2>/dev/null || true
    nft delete table bridge airgap 2>/dev/null || true
    nft delete table inet airgap 2>/dev/null || true
    echo "boundary off"
    ;;
  status)
    nft list table bridge airgap 2>/dev/null | grep -E "counter|drop" || echo "bridge airgap: absent"
    nft list table inet airgap 2>/dev/null | grep -E "counter" || echo "inet airgap: absent"
    systemctl is-active airgap-boundary-deadman.timer 2>/dev/null | sed 's/^/rollback timer: /'
    systemctl is-enabled airgap-boundary.service 2>/dev/null | sed 's/^/at boot: /' || true
    ;;
  *) echo "usage: $0 on|confirm|off|status" >&2; exit 2 ;;
esac
