#!/usr/bin/env bash
# hci-cluster without one of its nodes (docs/18-compact-three-hosts.md, step 8): stops ONE node cleanly, measures what still answers, starts it again
# and waits until all is well. Ask first: the models and the workspaces of that node are down meanwhile.
#
# Usage: scripts/detached.sh /var/log/hci-stop-test.log $PWD/scripts/hci-stop-test.sh <0|1|2> [minutes down, 4]
#        scripts/hci-stop-test.sh check      read only: may a node be stopped now?
# Exit code: 0 = every probe answered within 90 s of outage at most, and the cluster is whole again.
set -uo pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
load_config hci-cluster
CREDS=${CREDS_ROOT:-/opt/assisted-installer-deepdive}; export KUBECONFIG=$CREDS/kube/config-hci-cluster
MAX=${MAX_OUTAGE:-90}; NS=hci-stop-test-$(date +%H%M%S); D=".apps.hci-cluster.$BASE_DOMAIN"
o() { oc --request-timeout=8s "$@" 2>/dev/null; }
hosts=(); while read -r h _; do hosts+=("$h"); done <<<"$HCI_NODES"
on() { ssh -n -o BatchMode=yes -o ConnectTimeout=8 "root@${hosts[$I]}" "$*"; }

whole() {   # prints what is missing, nothing when the cluster is whole
  local n; n=$(o get nodes --no-headers | grep -c ' Ready ') || true; [ "$n" = 3 ] || echo "nodes Ready: ${n:-0} of 3"
  [ "$(o get etcd cluster -o json | jq -r '.status.conditions[] | select(.type == "EtcdMembersAvailable") | .status')" = True ] || echo "etcd members"
  n=$(o -n openshift-storage get cephcluster -o jsonpath='{.items[0].status.ceph.health}'); [ "$n" = HEALTH_OK ] || echo "Ceph ${n:-?}"
  n=$(o get co -o json | jq -r '[.items[] | select(any(.status.conditions[]; (.type == "Available" and .status != "True") or (.type == "Degraded" and .status == "True"))) | .metadata.name] | join(" ")') && [ -z "$n" ] || echo "operators: ${n:-?}"
  n=$(o -n gpu-models get isvc,llminferenceservice -o json | jq -r '[.items[] | select(all(.status.conditions[]?; .type != "Ready" or .status != "True")) | .metadata.name] | join(" ")'); [ -z "$n" ] || echo "models: $n"
  # KServe goes on saying Ready for a model whose only pod is Pending (seen 20 min after its card had left, 2026-12-29): the Deployments say what runs
  n=$(o -n gpu-models get deploy -o json | jq -r '[.items[] | select((.status.readyReplicas // 0) < .spec.replicas) | .metadata.name] | join(" ")') && [ -z "$n" ] || echo "models without a running pod: ${n:-?}"
  n=$(o get pods -A -o json | jq '[.items[] | select((.metadata.namespace | startswith("ws-")) and .metadata.name == "workbench-0" and (.metadata.deletionTimestamp == null) and all(.status.containerStatuses[]?; .ready) and .status.phase == "Running")] | length'); [ "${n:-0}" -ge "$(ls "$REPO_DIR"/ztp/waas/users/*.yaml | wc -l)" ] || echo "workspaces running: ${n:-0}"
}
[ "${1:-}" = check ] && { m=$(whole); [ -z "$m" ] && echo "whole: one node may be stopped" || { echo "$m"; exit 1; }; exit 0; }
[[ ${1:-} =~ ^[012]$ ]] || { sed -n '5,7p' "$0"; exit 2; }
I=$1; N=${NODE_NAMES[$I]}; DOWN=$(( ${2:-4} * 60 ))
if ip -4 -o addr show | grep -F " ${hosts[$I]}/" >/dev/null; then on() { bash -c "$*" </dev/null; }; fi
m=$(whole); [ -z "$m" ] || die "not whole, no node is stopped: $(paste -sd';' <<<"$m")"
[ "$(on virsh domstate "$N" | head -1)" = running ] || die "$N is not running on ${hosts[$I]}"

W=$(mktemp -d); umask 077
start_node() { [ "$(on virsh domstate "$N" | head -1)" = running ] && return; if on "grep -q '^VM=$N\$' /usr/local/sbin/gpu-vm-start.sh 2>/dev/null"; then on systemctl restart gpu-vm-start; else on virsh start "$N" >/dev/null; fi; }
state() { on virsh domstate "$N" | head -1; }
# interrupted while the node is stopping: it still stops, so wait for it, then start it. Never leave it off.
finish() { trap '' TERM INT HUP; rm -f "$W/run"; if [ -n "${stopping:-}" ]; then for _ in $(seq 60); do [ "$(state)" = "shut off" ] && break; sleep 5; done; fi; start_node; wait; oc delete namespace $NS --wait=false >/dev/null 2>&1; rm -rf "$W"; }
trap finish EXIT; trap "exit 143" TERM INT HUP

# a volume of Ceph written from a node that stays
K=${NODE_NAMES[$(( I == 2 ? 1 : 2 ))]}
oc create namespace $NS >/dev/null || die "no namespace $NS"
for _ in $(seq 20); do o get ns $NS -o yaml | grep sa.scc.uid-range >/dev/null && break; sleep 2; done     # no pod is accepted before
oc -n $NS apply -f - >/dev/null <<Y
{apiVersion: v1, kind: PersistentVolumeClaim, metadata: {name: probe}, spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: 1Gi}}, storageClassName: ocs-storagecluster-ceph-rbd}}
---
apiVersion: v1
kind: Pod
metadata: {name: probe}
spec:
  nodeSelector: {kubernetes.io/hostname: $K}
  terminationGracePeriodSeconds: 1
  securityContext: {runAsNonRoot: true, runAsUser: 1000, fsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: image-registry.openshift-image-registry.svc:5000/openshift/tools:latest
      command: [sh, -c, 'while true; do dd if=/dev/zero of=/d/f bs=64k count=16 oflag=direct conv=fsync 2>/dev/null && date +%s; sleep 3; done']
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
      volumeMounts: [{name: d, mountPath: /d}]
  volumes: [{name: d, persistentVolumeClaim: {claimName: probe}}]
Y
oc -n $NS wait pod/probe --for=condition=Ready --timeout=240s >/dev/null || die "the write probe did not start (oc -n $NS describe pod probe)"
for _ in $(seq 10); do [ -n "$(o -n $NS logs probe)" ] && break; sleep 2; done; [ -n "$(o -n $NS logs probe)" ] || die "the write probe writes nothing: no node is stopped (oc -n $NS exec probe -- ls -ld /d)"

T=$(o -n gpu-models get secret model-clients-token -o jsonpath='{.data.token}' | base64 -d); echo "Authorization: Bearer $T" > "$W/auth"
declare -A at; for x in qwen3-14b qwen3-4b; do
  at[$x]=$(o -n gpu-models get pods -l "serving.kserve.io/inferenceservice=$x" -o jsonpath='{.items[0].spec.nodeName}' || true)
  [ -n "${at[$x]}" ] || at[$x]=$(o -n gpu-models get pods -l "app.kubernetes.io/component=llminferenceservice-workload,app.kubernetes.io/name=$x" -o jsonpath='{.items[0].spec.nodeName}' || true)
done
[ -z "$(o -n gpu-models get llminferenceservice -o name 2>/dev/null)" ] || maas=1      # no Route of its own: the gateway is watched instead (401 without a key = it works)
code() { local c; c=$(curl -sk -m 5 -o /dev/null -w '%{http_code}' "${@:2}"); [[ $c =~ $1 ]]; }
probe() {   # probe <name> <command...>: one line "<time> ok|KO" every 3 s
  local n=$1; shift; while [ -e "$W/run" ]; do "$@" && echo "$(date +%s) ok" >> "$W/p-$n" || echo "$(date +%s) KO" >> "$W/p-$n"; sleep 3; done; }
touch "$W/run"
probe API code '^200$' "https://api.hci-cluster.$BASE_DOMAIN:6443/readyz" &
probe console code '^(200|302|303)$' "https://console-openshift-console$D" &
probe S3 code '^(200|403)$' "https://s3-openshift-storage$D" &
[ -z "${maas:-}" ] || probe MaaS code '^401$' "https://maas$D/v1/models" &
for x in "${!at[@]}"; do [ "${at[$x]}" = "$N" ] || [ -z "$(o -n gpu-models get route "$x" -o name 2>/dev/null)" ] || probe "$x" code '^200$' -H @"$W/auth" "https://$x-gpu-models$D/v1/models" & done
sleep 15

log "Stop of $N on ${hosts[$I]} (models there: $(for x in "${!at[@]}"; do [ "${at[$x]}" = "$N" ] && echo -n "$x "; done))"
t0=$(date +%s); stopping=1; on virsh shutdown "$N" >/dev/null || die "virsh shutdown refused"
for _ in $(seq 60); do [ "$(state)" = "shut off" ] && break; sleep 5; done
[ "$(on virsh domstate "$N" | head -1)" = "shut off" ] || die "$N did not stop in 5 min: left as it is, never forced"
log "$N is off after $(( $(date +%s) - t0 )) s; stays off $((DOWN / 60)) min"; sleep "$DOWN"
log "Without $N: $(o get nodes --no-headers | grep -c ' Ready ') nodes Ready, Ceph $(o -n openshift-storage get cephcluster -o jsonpath='{.items[0].status.ceph.health}')"
log "Start of $N"; t1=$(date +%s); start_node; stopping=""
for _ in $(seq 180); do m=$(whole); [ -z "$m" ] && break; [ "$m" = "${prev:-}" ] || log "waiting: $(paste -sd';' <<<"$m")"; prev=$m; sleep 10; done
rm -f "$W/run"; rc=0
[ -z "$m" ] && log "OK: whole again $(( $(date +%s) - t1 )) s after the start" || { log "KO: after 30 min: $(paste -sd';' <<<"$m")"; rc=1; }
o -n $NS logs probe | awk '{print $1, "ok"}' > "$W/p-Ceph-write"

# longest time without an answer, from the stop to the end
now=$(date +%s)
for f in "$W"/p-*; do
  s=$(awk -v a="$t0" -v b="$now" 'BEGIN{l=a} $1<a{next} $2=="ok"{if($1-l>g)g=$1-l; l=$1; n++} $2=="KO"{k++} END{if(b-l>g)g=b-l; printf "%d %d %d", g, n, k}' "$f"); read -r g n k <<<"$s"
  [ "$g" -le "$MAX" ] && r=OK || { r=KO; rc=1; }; log "$r: $(basename "$f" | sed 's/^p-//'): longest silence $g s ($n answers, $k failures)"
done
exit $rc
