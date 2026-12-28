#!/usr/bin/env bash
# Does a heavy write on the system disk of a node slow its etcd (docs/18-compact-three-hosts.md, Risks)? Two loads at the same moment, as on
# 2026-12-28: a real image of about 5 GB pulled into a temporary store of the node, and a pod that writes at the rate of a download. Either one alone does no harm.
# The script reads the real write times of etcd (WAL fsync) from Prometheus. Same load each time: compare before and after a change of the disk.
# While it runs the controllers of the cluster may restart, as with an image pull. About 3 minutes, nothing left behind.
#
# Usage: scripts/hci-etcd-disk-test.sh <0|1|2> [MB per second, 130] [seconds, 60]
# Exit code: 0 = p99 under 100 ms during the load
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
load_config hci-cluster
[[ ${1:-} =~ ^[012]$ ]] || { sed -n '6,7p' "$0"; exit 2; }
N=${NODE_NAMES[$1]}; RATE=${2:-130}; SEC=${3:-60}; NS=hci-disk-test-$(date +%H%M%S)
export KUBECONFIG=${CREDS_ROOT:-/opt/assisted-installer-deepdive}/kube/config-hci-cluster
prom() { oc -n openshift-monitoring exec -c prometheus prometheus-k8s-0 -- curl -sG http://localhost:9090/api/v1/query --data-urlencode "query=$1" --data-urlencode "time=$2"; }
IMG=$(oc -n redhat-ods-applications get imagestream s2i-generic-data-science-notebook -o json | jq -r '.status.tags[0].items[0].dockerImageReference')
[[ $IMG == *@sha256:* ]] || die "no image to pull: ImageStream s2i-generic-data-science-notebook"
T=/var/tmp/$NS      # the store of the pull, on the system disk of the node, away from the images of the kubelet
onnode() { oc -n default debug "node/$N" -q -- chroot /host bash -c "$1" 2>&1; }
trap 'oc delete namespace $NS --wait=false >/dev/null 2>&1; onnode "podman --root $T/s --runroot $T/r rmi -af >/dev/null 2>&1; umount $T/s/overlay 2>/dev/null; rm -rf --one-file-system $T" || true' EXIT
oc create namespace $NS >/dev/null
for _ in $(seq 20); do oc get ns $NS -o yaml | grep -q sa.scc.uid-range && break; sleep 1; done
oc -n $NS apply -f - >/dev/null <<Y
apiVersion: v1
kind: Pod
metadata: {name: load}
spec:
  nodeName: $N
  restartPolicy: Never
  terminationGracePeriodSeconds: 1
  securityContext: {runAsNonRoot: true, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: load
      image: image-registry.openshift-image-registry.svc:5000/openshift/tools:latest
      # new data that cannot be compressed, through the page cache like an image pull; ten files in turn, so the space used stays bounded
      command: [bash, -c, 'dd if=/dev/urandom of=/d/seed bs=1M count=$RATE 2>/dev/null; date +%s; for i in \$(seq $SEC); do s=\$(date +%s%N); cat /d/seed > /d/f\$((i % 10)); l=\$(( 1000 - (\$(date +%s%N) - s) / 1000000 )); [ \$l -gt 0 ] && sleep \$(printf "0.%03d" \$((l > 999 ? 999 : l))); done; date +%s']
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
      volumeMounts: [{name: d, mountPath: /d}]
  volumes: [{name: d, emptyDir: {sizeLimit: 8Gi}}]
Y
pull=$(onnode "s=\$(date +%s); podman --root $T/s --runroot $T/r pull -q --authfile /var/lib/kubelet/config.json $IMG >/dev/null && echo pulled in \$((\$(date +%s) - s)) s, \$(du -sm $T/s | cut -f1) MB") || die "the image was not pulled: $pull"
until [[ $(oc -n $NS get pod load -o jsonpath='{.status.phase}' 2>/dev/null) =~ Succeeded|Failed ]]; do sleep 3; done
read -r t0 t1 <<<"$(oc -n $NS logs load | xargs)"; [ -n "${t1:-}" ] || die "the load did not finish"
now=$(date +%s); [ "$now" -le "$t1" ] || t1=$now      # until the end of the longer load
echo "image: $pull"; sleep 32     # the next reading of Prometheus
w=$(( t1 - t0 + 30 ))s; at=$(( t1 + 30 )); B=etcd_disk_wal_fsync_duration_seconds_bucket
rc=0
for p in "${NODE_NAMES[@]}"; do
  v=$(prom "histogram_quantile(0.99, sum by (le) (increase($B{pod=\"etcd-$p\"}[$w])))" $at | jq -r '.data.result[0].value[1] // "NaN"')
  s=$(prom "100 * (1 - sum(increase($B{pod=\"etcd-$p\",le=\"0.128\"}[$w])) / sum(increase($B{pod=\"etcd-$p\",le=\"+Inf\"}[$w])))" $at | jq -r '.data.result[0].value[1] // "NaN"')
  printf '%s: p99 %.0f ms, %.1f %% of the writes over 128 ms%s\n' "$p" "$(jq -n "$v * 1000")" "$s" "$([ "$p" = "$N" ] && echo '   <- load')"
  [ "$p" != "$N" ] || awk -v v="$v" 'BEGIN{exit !(v < 0.1)}' || rc=1
done
mb=$(prom "sum(increase(node_disk_written_bytes_total{instance=\"$N\",device=\"vda\"}[$w])) / 1e6" $at | jq -r '.data.result[0].value[1] // 0'); printf 'written on the system disk: %.0f MB in %s\n' "$mb" "$w"
exit $rc
