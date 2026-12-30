#!/usr/bin/env bash
# The whole hci-cluster off, then on again (docs/18-compact-three-hosts.md). The hosts stay on. For one node only: hci-swap.sh or hci-stop-test.sh.
#
# Usage: scripts/hci-power.sh down     ask first: backup of etcd, frees the volumes of Ceph while Ceph still answers, stops the 3 VMs cleanly
#        scripts/hci-power.sh down --without <0|1|2>   the same when that node is already stopped on purpose (its host is repaired): the 2 others stop
#        scripts/hci-power.sh up       starts the 3 VMs, approves the certificates of the nodes, waits until all is whole (15 to 30 min)
#        scripts/hci-power.sh status   read only
# The certificate of a node lives 24 h after an installation, 30 days later: expired while the cluster was off, the node waits for an approval. "up" gives it.
set -uo pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
load_config hci-cluster
CREDS=${CREDS_ROOT:-/opt/assisted-installer-deepdive}; export KUBECONFIG=$CREDS/kube/config-hci-cluster
hosts=(); while read -r h _; do hosts+=("$h"); done <<<"$HCI_NODES"
on() { local h=$1; shift; if ip -4 -o addr show | grep -qF " $h/"; then bash -c "$*" </dev/null; else ssh -n -o BatchMode=yes -o ConnectTimeout=8 "root@$h" "$*"; fi; }
state() { on "${hosts[$1]}" virsh domstate "${NODE_NAMES[$1]}" 2>/dev/null | head -1; }
o() { oc --request-timeout=10s "$@" 2>/dev/null; }
all_are() { local i; for i in "${!hosts[@]}"; do [ "$(state "$i")" = "$1" ] || return 1; done; }
show() { for i in "${!hosts[@]}"; do echo "     ${NODE_NAMES[$i]} on ${hosts[$i]}: $(state "$i" || true)"; done; }

# pods that hold a volume of Ceph, "<namespace> <name>"
on_ceph() { o get pvc,pods -A -o json | jq -r '.items as $a | [$a[] | select(.kind == "PersistentVolumeClaim" and ((.spec.storageClassName // "") | startswith("ocs-"))) | .metadata.namespace + "/" + .metadata.name] as $c
  | $a[] | select(.kind == "Pod" and .spec.nodeName != null and (.status.phase == "Running" or .status.phase == "Pending")) | .metadata.namespace as $n
  | select(any(.spec.volumes[]?; .persistentVolumeClaim and (($n + "/" + .persistentVolumeClaim.claimName) as $k | $c | index($k)))) | "\($n) \(.metadata.name) \((.metadata.ownerReferences // []) | length)"'; }

case ${1:-} in
  status) show; o get nodes || echo "     the API does not answer" ;;
  down)
    on_nodes=("${!hosts[@]}"); W=
    if [ "${2:-}" = --without ]; then W=${3:-}; [[ $W =~ ^[012]$ ]] || die "--without <0|1|2>"
      # the host may be off: then the cluster must say that the node is gone, and that it was emptied
      [ "$(state "$W" || true)" != running ] || die "${NODE_NAMES[$W]} runs: down without option"
      o get node "${NODE_NAMES[$W]}" --no-headers | grep -q 'NotReady,SchedulingDisabled' || die "${NODE_NAMES[$W]} was not stopped by hci-swap.sh stop: look first"
      unset "on_nodes[$W]"; on_nodes=("${on_nodes[@]}")
      for i in "${on_nodes[@]}"; do [ "$(state "$i")" = running ] || die "${NODE_NAMES[$i]} does not run: nothing done"; done
      # one copy of three is missing, nothing else: every group of data must be active
      o -n openshift-storage exec deploy/rook-ceph-operator -- ceph -c /var/lib/rook/openshift-storage/openshift-storage.config pg stat -f json | jq -e '[.. | .num_pg_by_state? // empty | .[] | select(.name | test("^active") | not)] == [] and ([.. | .num_pgs? // empty] | max > 0)' >/dev/null || die "Ceph: some data is not active: nothing done"
      [ "$(o get nodes --no-headers | grep -c ' Ready')" = 2 ] || die "2 nodes Ready expected: nothing done"
    else
    all_are running || { show; die "the 3 nodes are not all running: nothing done (one stopped on purpose: --without <N>)"; }
    [ "$(o -n openshift-storage get cephcluster -o jsonpath='{.items[0].status.ceph.health}')" = HEALTH_OK ] || die "Ceph is not HEALTH_OK: nothing done"
    [ "$(o get nodes --no-headers | grep -c ' Ready')" = 3 ] || die "3 nodes Ready expected: nothing done"
    fi; B=${on_nodes[0]}
    stopped() { local i; for i in "${on_nodes[@]}"; do [ "$(state "$i")" = "shut off" ] || return 1; done; }
    lone=$(on_ceph | awk '$3 == 0 {print $1 "/" $2}' | xargs); [ -z "$lone" ] || die "pods with a volume that nothing would create again: $lone"
    b=/home/core/etcd-backup-$(date +%Y%m%d-%H%M)
    log "1. backup of etcd on ${NODE_NAMES[$B]}: $b (it holds secrets: it stays there)"
    timeout 240 oc debug "node/${NODE_NAMES[$B]}" -q -- chroot /host /usr/local/bin/cluster-backup.sh "$b" >/dev/null 2>&1 && log "OK: backup made" || die "no backup of etcd: nothing stopped"
    log "2. no new pod, and the volumes of Ceph are freed: later their unmount would wait for a storage that is gone"
    oc adm cordon "${NODE_NAMES[@]}" >/dev/null || die "not cordoned"
    on_ceph | while read -r n p _; do o -n "$n" delete pod "$p" --wait=false </dev/null >/dev/null; done
    # the database of NooBaa waits 3 min for its clients before it closes: seen on 2026-12-29
    left() { o get volumeattachment -o json | jq --arg w "${W:+${NODE_NAMES[${W:-0}]}}" '[.items[] | select(.spec.nodeName != $w) | select(.spec.attacher | test("ceph"))] | length'; }
    for _ in $(seq 72); do l=$(left); [ "$l" = 0 ] && break; sleep 5; done
    [ "$l" = 0 ] && log "OK: no volume of Ceph in use" || { oc adm uncordon "${NODE_NAMES[@]}" >/dev/null; die "$l volumes still attached after 6 min: the nodes take pods again, nothing stopped"; }
    log "3. the VMs stop together"
    for i in "${on_nodes[@]}"; do on "${hosts[$i]}" virsh shutdown "${NODE_NAMES[$i]}" >/dev/null || log "KO: ${NODE_NAMES[$i]} did not take the order"; done
    for _ in $(seq 120); do stopped && break; sleep 5; done; show
    stopped || die "a VM still runs after 10 min: look at its console (virsh console). Never virsh destroy without asking"
    log "OK: hci-cluster is off. To start it: scripts/hci-power.sh up" ;;
  up)
    for i in "${!hosts[@]}"; do n=${NODE_NAMES[$i]}; [ "$(state "$i")" = running ] && continue
      if on "${hosts[$i]}" "grep -q '^VM=$n\$' /usr/local/sbin/gpu-vm-start.sh 2>/dev/null"; then on "${hosts[$i]}" systemctl restart gpu-vm-start; else on "${hosts[$i]}" virsh start "$n" >/dev/null; fi || die "$n does not start on ${hosts[$i]}"; done
    show; log "1. the API, then the certificates of the nodes"
    names=$(printf '%s\n' "${NODE_NAMES[@]}" | jq -Rnc '[inputs | "system:node:" + .] + ["system:serviceaccount:openshift-machine-config-operator:node-bootstrapper"]'); ready=0
    for _ in $(seq 120); do      # 20 min
      # only the requests of our 3 nodes: anything else stays for a person
      for c in $(o get csr -o json | jq -r --argjson u "$names" '.items[] | select((.status.conditions // []) == [] and (.spec.username as $n | $u | index($n))) | .metadata.name'); do o adm certificate approve "$c" >/dev/null && log "certificate approved: $c"; done
      [ "$(o get nodes --no-headers | grep -c ' Ready')" = 3 ] && ready=$((ready + 1)) || ready=0
      [ $ready -ge 3 ] && break; sleep 10; done
    [ $ready -ge 3 ] || { o get nodes; o get csr | grep Pending; die "the 3 nodes are not Ready after 20 min"; }
    log "OK: 3 nodes Ready"; oc adm uncordon "${NODE_NAMES[@]}" >/dev/null
    log "2. storage, operators, models"
    for _ in $(seq 60); do m=$("$REPO_DIR/scripts/hci-stop-test.sh" check) && break; sleep 20; done
    exec "$REPO_DIR/scripts/hci-swap.sh" back 0 ;;
  *) sed -n '4,7p' "$0"; exit 2 ;;
esac
