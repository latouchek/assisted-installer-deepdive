#!/usr/bin/env bash
# Status of a cluster: Assisted Installer, VMs, nodes, operators, OpenShift AI, S3 storage.
# Usage: scripts/status.sh <sno|sno-ai|compact|compact-ai>
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
TOPO=${1:-}
[ -n "$TOPO" ] || { sed -n '2,3p' "$0"; exit 2; }
load_config "$TOPO"
export KUBECONFIG="${KUBECONFIG:-$KUBE_DIR/config-$CLUSTER_NAME}"

echo "== Assisted Installer"
podman ps --filter pod=assisted-installer --format '  {{.Names}}: {{.Status}}' 2>/dev/null
curl -s -m5 "$API/clusters" | jq -r --arg n "$CLUSTER_NAME" '.[] | select(.name == $n)
  | "  cluster \(.name) \(.id): \(.status) \(.progress.total_percentage // 0)% - \(.status_info)",
    (.monitored_operators[]? | "    operator \(.name): \(.status // "-") \(.status_info // "" | .[0:100])")' 2>/dev/null

echo "== VMs"
# virsh prints an empty line before failing on an unknown domain
for n in "${NODE_NAMES[@]}"; do st=$(virsh -c "$LIBVIRT_URI" domstate "$n" 2>/dev/null) || st=absent; echo "  $n: $st"; done

[ -s "$KUBECONFIG" ] && oc whoami >/dev/null 2>&1 || { echo "== Cluster: no kubeconfig or API not reachable ($KUBECONFIG)"; exit 0; }

echo "== Cluster"
oc get nodes --no-headers | sed 's/^/  /'
oc get clusterversion --no-headers | sed 's/^/  /'
oc get co --no-headers | awk '$3!="True"||$4!="False"||$5!="False"{bad++; print "  CO KO: "$0} END{if(!bad) print "  all clusteroperators Available, not Progressing, not Degraded"}'
echo "== Operators (CSV)"
# AllNamespaces operators have a copy of their CSV in every namespace: one line per CSV name
oc get csv -A --no-headers 2>/dev/null | awk '!seen[$2]++ && $2!="packageserver" {print "  "$1, $2, $NF}'
echo "== Pods not Running/Completed"
oc get pods -A --no-headers 2>/dev/null | awk '$4!="Running"&&$4!="Completed"{n++; print "  "$1"/"$2" "$4} END{if(!n) print "  none"}' \
  | grep -v '/installer-.* Error$' | head -20
echo "== StorageClass"
oc get sc --no-headers 2>/dev/null | sed 's/^/  /'

if oc get crd datascienceclusters.datasciencecluster.opendatahub.io >/dev/null 2>&1; then
  echo "== OpenShift AI"
  oc get datasciencecluster -o jsonpath='{range .items[*]}  DSC {.metadata.name}: {.status.phase}, kserve {.spec.components.kserve.managementState}/{.spec.components.kserve.defaultDeploymentMode}{"\n"}{end}'
  oc get dscinitialization -o jsonpath='{range .items[*]}  DSCI {.metadata.name}: {.status.phase}{"\n"}{end}'
  echo "  dashboard: https://$(oc get route rhods-dashboard -n redhat-ods-applications -o jsonpath='{.spec.host}' 2>/dev/null || echo '?')"
fi

if [ -n "$(oc get cephcluster -n openshift-storage -o name 2>/dev/null)" ]; then
  echo "== ODF (Ceph)"
  oc get cephcluster -n openshift-storage -o jsonpath='{range .items[*]}  cephcluster {.metadata.name}: {.status.phase}, health {.status.ceph.health}, used {.status.ceph.capacity.bytesUsed} / {.status.ceph.capacity.bytesTotal} bytes{"\n"}{end}'
  echo "  resource profile: $(oc get storagecluster ocs-storagecluster -n openshift-storage -o jsonpath='{.spec.resourceProfile}' 2>/dev/null || echo '-')"
fi

if oc get noobaa noobaa -n openshift-storage >/dev/null 2>&1; then
  echo "== S3 (MCG)"
  echo "  noobaa: $(oc get noobaa noobaa -n openshift-storage -o jsonpath='{.status.phase}')  storagecluster: $(oc get storagecluster -n openshift-storage -o jsonpath='{.items[0].status.phase}')"
  echo "  route s3: https://$(oc get route s3 -n openshift-storage -o jsonpath='{.spec.host}')"
  oc get obc -A -o jsonpath='{range .items[*]}  obc {.metadata.namespace}/{.metadata.name}: {.status.phase}{"\n"}{end}' 2>/dev/null
fi
