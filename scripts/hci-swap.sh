#!/usr/bin/env bash
# A card is changed in a host of hci-cluster (docs/19-card-swap.md): what comes before the host is switched off, and after it is back.
# Between the two: the person changes the card, then scripts/hci-vms.sh card <node> [--apply].
#
# Usage: scripts/hci-swap.sh before <0|1|2> [--apply]   read only: may this node stop, and will the network of the host survive the new PCI numbers?
#                                                       --apply: its network ports are recognized by their MAC address instead of their name
#        scripts/hci-swap.sh stop <0|1|2>               ask first: moves the pods, stops the VM cleanly. It does NOT switch the host off
#        scripts/hci-swap.sh back <0|1|2>               the node takes pods again; waits for Ceph, repairs what a stop leaves behind
set -uo pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
load_config hci-cluster
CMD=${1:-}; I=${2:-}; [[ $CMD =~ ^(before|stop|back)$ && $I =~ ^[012]$ ]] || { sed -n '5,9p' "$0"; exit 2; }
CREDS=${CREDS_ROOT:-/opt/assisted-installer-deepdive}; export KUBECONFIG=$CREDS/kube/config-hci-cluster
hosts=(); while read -r h _; do hosts+=("$h"); done <<<"$HCI_NODES"; H=${hosts[$I]} N=${NODE_NAMES[$I]}; KO=0
ok() { echo "OK   $*"; }; ko() { echo "KO   $*"; KO=$((KO + 1)); }
on() { if ip -4 -o addr show | grep -qF " $H/"; then bash -c "$*" </dev/null; else ssh -n -o BatchMode=yes -o ConnectTimeout=8 "root@$H" "$*"; fi; }

# a model without its card does not prevent a stop: it is often the reason of the change
unwell() { local m; m=$("$REPO_DIR/scripts/hci-stop-test.sh" check) && return; grep -v '^models' <<<"$m" | paste -sd';'; }

# the wired connections in use that name their port: "<connection>|<port>|<permanent MAC>"
named() { on 'command -v nmcli >/dev/null || exit 3; nmcli -t -f UUID,TYPE con show --active | awk -F: "\$2 == \"802-3-ethernet\" {print \$1}" | while read -r u; do
    d=$(nmcli -g GENERAL.DEVICES con show "$u"); [ -e "/sys/class/net/$d/device" ] || continue
    n=$(nmcli -g connection.interface-name con show "$u"); [ -z "$n" ] || echo "$u|$d|$(ethtool -P "$d" | grep -oE "([0-9a-f]{2}:){5}[0-9a-f]{2}")"; done'; }

case $CMD in
  before)
    m=$(unwell); [ -z "$m" ] && ok "a node may stop" || ko "the cluster is not whole, no node may stop: $m"
    n=$(named); r=$?
    if [ $r = 3 ]; then
      # netplan: a port with a "match: macaddress" keeps its settings whatever its name
      on 'grep -rqs macaddress /etc/netplan' && ok "netplan of $H recognizes its port by its MAC address" || ko "$H has no NetworkManager, and netplan names its port: add match: macaddress by hand (ask: network of a host)"
    elif [ $r != 0 ]; then ko "$H cannot be read"
    elif [ -z "$n" ]; then ok "the network ports of $H are recognized by their MAC address"
    elif [ "${3:-}" != --apply ]; then ko "ports known by their name, which another card can change: $(cut -d'|' -f2 <<<"$n" | paste -sd' '). $H would lose its network. Ask, then --apply"
    else
      on 'b=/root/nm-backup-$(date +%Y%m%d-%H%M%S); cp -a /etc/NetworkManager/system-connections $b && echo "     copy before the change: $b"' || die "no copy"
      while IFS='|' read -r u d mac; do [ -n "$mac" ] || { ko "$d: no permanent MAC address"; continue; }
        on "nmcli con mod $u 802-3-ethernet.mac-address $mac connection.interface-name ''" && ok "$d is now recognized by $mac (used at the next boot, the link did not stop)" || ko "$d not changed"; done <<<"$n"
    fi
    [ $KO = 0 ] && echo "NEXT (ask: stop of $N, then power off of $H): scripts/hci-swap.sh stop $I"; exit $KO ;;
  stop)
    m=$(unwell); [ -z "$m" ] || die "the cluster is not whole, no node may stop: $m"
    on "mkdir -p /root/before-swap && virsh dumpxml --inactive $N > /root/before-swap/$N.xml && cp -p /usr/local/sbin/gpu-vm-start.sh /root/before-swap/ 2>/dev/null; test -s /root/before-swap/$N.xml" || die "no copy of the VM"
    oc adm cordon "$N" || exit 1
    # --force: the guard pods of etcd and of the API have no controller, their operators make them again. Any other one: look first
    lone=$(oc get pods -A --field-selector "spec.nodeName=$N" -o json | jq -r '[.items[] | select((.metadata.ownerReferences // []) == [] and .status.phase == "Running" and (.metadata.name | test("-guard-") | not)) | "\(.metadata.namespace)/\(.metadata.name)"] | join(" ")')
    [ -z "$lone" ] || { oc adm uncordon "$N"; die "pods that nothing would create again: $lone"; }
    timeout 400 oc adm drain "$N" --ignore-daemonsets --delete-emptydir-data --force --timeout=380s 2>&1 | grep -E 'drained|error' || { oc adm uncordon "$N"; die "not drained: the node takes pods again"; }
    on "virsh shutdown $N" >/dev/null; for _ in $(seq 60); do [ "$(on virsh domstate "$N" | head -1)" = "shut off" ] && break; sleep 5; done
    [ "$(on virsh domstate "$N" | head -1)" = "shut off" ] || die "$N does not stop: do not switch $H off"
    ok "$N is stopped. No other node may stop now. NEXT (if the user said yes): ssh root@$H systemctl poweroff" ;;
  back)
    oc --request-timeout=10s get node "$N" --no-headers | grep -qE ' Ready' || die "$N is not Ready yet: scripts/hci-vms.sh status"
    oc adm uncordon "$N"
    for _ in $(seq 60); do [ "$(oc -n openshift-storage get cephcluster -o jsonpath='{.items[0].status.ceph.health}')" = HEALTH_OK ] && break; sleep 10; done
    [ "$(oc -n openshift-storage get cephcluster -o jsonpath='{.items[0].status.ceph.health}')" = HEALTH_OK ] && ok "Ceph HEALTH_OK" || ko "Ceph is not HEALTH_OK after 10 min"
    # the pod of the model catalog dies with its node, its controller calls that a failed copy, scales it to 0 and never tries again: its own message names this annotation
    if [ "$(oc -n rhoai-model-registries get catalogs.aihub.opendatahub.io catalog -o jsonpath='{.status.activation.reason}' 2>/dev/null)" = DataImageInitializationFailed ]; then
      oc -n rhoai-model-registries annotate catalogs.aihub.opendatahub.io catalog "aihub.opendatahub.io/retry-activation=$(date +%s)" --overwrite >/dev/null; for _ in $(seq 24); do [ "$(oc get dsc default-dsc -o jsonpath='{.status.phase}')" = Ready ] && break; sleep 5; done; fi
    # the operator of ogx sees its server move, says Degraded, and never looks again: OpenShift AI stays "Not Ready" for nothing
    if [ "$(oc get dsc default-dsc -o jsonpath='{.status.phase}')" != Ready ] && [ -z "$(oc get ogxservers.ogx.io -A -o json | jq -r '.items[] | select(.status.phase != "Ready") | .metadata.name')" ]; then
      oc -n redhat-ods-applications rollout restart deploy/opendatahub-ogx-operator >/dev/null; for _ in $(seq 24); do [ "$(oc get dsc default-dsc -o jsonpath='{.status.phase}')" = Ready ] && break; sleep 5; done; fi
    [ "$(oc get dsc default-dsc -o jsonpath='{.status.phase}')" = Ready ] && ok "OpenShift AI Ready" || ko "OpenShift AI: $(oc get dsc default-dsc -o json | jq -r '.status.conditions[] | select(.type == "ModulesReady") | .message')"
    if [ "$H" = "$AI_HOST" ]; then curl -s -m 8 -o /dev/null -w '%{http_code}' "$API/clusters" | grep -q 200 || { on 'podman pod start assisted-installer' >/dev/null; sleep 10; }   # it does not start with its host
      curl -s -m 8 -o /dev/null -w '%{http_code}' "$API/clusters" | grep -q 200 && ok "Assisted Installer" || ko "Assisted Installer: scripts/ai-pod.sh up on $H"; fi
    "$REPO_DIR/ztp/scripts/clean-leftover-pods.sh" hci-cluster
    m=$("$REPO_DIR/scripts/hci-stop-test.sh" check) && ok "$m" || ko "$(paste -sd';' <<<"$m")"; exit $KO ;;
esac
