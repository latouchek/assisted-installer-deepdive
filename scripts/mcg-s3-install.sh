#!/usr/bin/env bash
# S3 object storage for OpenShift AI, installed after the cluster. Two cases, detected:
#   - full ODF already there (compact-ai: Ceph on the nodes' disks, installed by the Assisted Installer):
#     its Multicloud Object Gateway (NooBaa) is used as is, steps 1 and 2 are skipped;
#   - otherwise (SNO + LVM, where the Assisted Installer 'odf' operator does not apply): ODF Multicloud
#     Object Gateway in standalone mode, its database on LVM Storage (lvms-vg1).
#
#   1. odf-operator subscription (default channel of the redhat-operators catalog)
#   2. standalone MCG StorageCluster (lean profile, NooBaa database on lvms-vg1)
#   3. data science project + ObjectBucketClaim + S3 connection shown in the RHOAI dashboard
#   4. S3 test (PUT/GET/DELETE) from the host through the s3 route (curl --aws-sigv4)
#
# Usage: scripts/mcg-s3-install.sh [project]   (default: demo-ai)
#        KUBECONFIG defaults to kube/config-<CLUSTER_NAME> (CLUSTER_NAME default: hub-cluster)
# Idempotent: can be run again.
set -o pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
export KUBECONFIG="${KUBECONFIG:-$REPO_DIR/kube/config-${CLUSTER_NAME:-hub-cluster}}"

PROJECT="${1:-demo-ai}"
NS=openshift-storage
SC_DB=lvms-vg1
OBC_SC=openshift-storage.noobaa.io

# wait_for from lib/common.sh returns 1 on timeout: here a timeout is fatal
wait_or_die() { wait_for "$@" || die "timeout: $2"; }

oc whoami >/dev/null 2>&1 || die "oc is not logged in (KUBECONFIG=$KUBECONFIG)"

noobaa_ready() { [ "$(oc get noobaa noobaa -n $NS -o jsonpath='{.status.phase}')" = Ready ]; }
sc_ready() { [ "$(oc get storagecluster ocs-storagecluster -n $NS -o jsonpath='{.status.phase}')" = Ready ]; }
# Default backing store: a PV pool on the standalone MCG, Ceph RGW / RBD on a full ODF: any Ready one
bs_ready() { oc get backingstore -n $NS -o jsonpath='{.items[*].status.phase}' | grep -qw Ready; }

# Full ODF = a StorageCluster with storage device sets (Ceph OSDs)
if oc get storagecluster -n $NS -o json 2>/dev/null \
   | jq -e 'any(.items[]; (.spec.storageDeviceSets // []) | length > 0)' >/dev/null; then
  log "Full ODF found: using its Multicloud Object Gateway"
  wait_or_die 1800 "StorageCluster Ready" sc_ready
  wait_or_die 1200 "NooBaa Ready" noobaa_ready
  wait_or_die 600 "a BackingStore Ready" bs_ready
  wait_or_die 300 "StorageClass $OBC_SC" oc get sc $OBC_SC
else   # no full ODF: standalone MCG on LVM Storage, steps 1 and 2
oc get sc "$SC_DB" >/dev/null 2>&1 || die "StorageClass $SC_DB not found: needs LVM Storage, or a full ODF"

#### 1. ODF operator ####
CHANNEL=$(oc get packagemanifest odf-operator -n openshift-marketplace -o jsonpath='{.status.defaultChannel}' 2>/dev/null)
[ -n "$CHANNEL" ] || die "odf-operator not found in the catalog"
log "odf-operator, channel $CHANNEL"

oc apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $NS
  labels:
    openshift.io/cluster-monitoring: "true"
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: openshift-storage-operatorgroup
  namespace: $NS
spec:
  targetNamespaces:
  - $NS
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: odf-operator
  namespace: $NS
spec:
  channel: $CHANNEL
  name: odf-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
  installPlanApproval: Automatic
EOF

csv_ok() {
  local csv
  csv=$(oc get subscriptions.operators.coreos.com odf-operator -n $NS -o jsonpath='{.status.installedCSV}')
  [ -n "$csv" ] && [ "$(oc get csv "$csv" -n $NS -o jsonpath='{.status.phase}')" = Succeeded ]
}
wait_or_die 900 "CSV odf-operator Succeeded" csv_ok
wait_or_die 600 "CRD storageclusters.ocs.openshift.io" oc get crd storageclusters.ocs.openshift.io

# ODF console plugin (Storage > Data Foundation)
if ! oc get console.operator cluster -o jsonpath='{.spec.plugins}' | grep -q odf-console; then
  oc patch console.operator cluster --type json \
    -p '[{"op":"add","path":"/spec/plugins/-","value":"odf-console"}]' >/dev/null 2>&1 || true
fi

#### 2. StorageCluster MCG standalone ####
# Nodes allowed to run NooBaa: all of them (1 on SNO, 3 on the compact cluster)
oc label nodes --all cluster.ocs.openshift.io/openshift-storage='' --overwrite >/dev/null

oc apply -f - <<EOF
apiVersion: ocs.openshift.io/v1
kind: StorageCluster
metadata:
  name: ocs-storagecluster
  namespace: $NS
  annotations:
    uninstall.ocs.openshift.io/cleanup-policy: delete
    uninstall.ocs.openshift.io/mode: graceful
spec:
  resourceProfile: lean
  multiCloudGateway:
    dbStorageClassName: $SC_DB
    reconcileStrategy: standalone
    disableLoadBalancerService: true
EOF

wait_or_die 1200 "NooBaa Ready" noobaa_ready
wait_or_die 600 "a BackingStore Ready" bs_ready
wait_or_die 600 "StorageCluster Ready" sc_ready
wait_or_die 300 "StorageClass $OBC_SC" oc get sc $OBC_SC
fi   # standalone MCG

#### 3. Data science project + bucket + S3 connection ####
oc apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $PROJECT
  labels:
    opendatahub.io/dashboard: "true"
    modelmesh-enabled: "true"
  annotations:
    openshift.io/display-name: $PROJECT
---
apiVersion: objectbucket.io/v1alpha1
kind: ObjectBucketClaim
metadata:
  name: $PROJECT-bucket
  namespace: $PROJECT
spec:
  generateBucketName: $PROJECT
  storageClassName: $OBC_SC
EOF

obc_bound() { [ "$(oc get obc $PROJECT-bucket -n $PROJECT -o jsonpath='{.status.phase}')" = Bound ]; }
wait_or_die 300 "ObjectBucketClaim $PROJECT-bucket Bound" obc_bound

BUCKET=$(oc get cm $PROJECT-bucket -n $PROJECT -o jsonpath='{.data.BUCKET_NAME}')
AK=$(oc get secret $PROJECT-bucket -n $PROJECT -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)
SK=$(oc get secret $PROJECT-bucket -n $PROJECT -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)
INTERNAL_EP="http://s3.$NS.svc"
ROUTE=$(oc get route s3 -n $NS -o jsonpath='{.spec.host}')

# S3 connection in the RHOAI dashboard format (Data science project > Connections).
# --server-side: no last-applied-configuration annotation, which would hold the keys in clear text.
oc apply --server-side --force-conflicts -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: s3-$PROJECT
  namespace: $PROJECT
  labels:
    opendatahub.io/dashboard: "true"
    opendatahub.io/managed: "true"
  annotations:
    opendatahub.io/connection-type: s3
    opendatahub.io/connection-type-ref: s3
    openshift.io/display-name: s3-$PROJECT
type: Opaque
stringData:
  AWS_ACCESS_KEY_ID: "$AK"
  AWS_SECRET_ACCESS_KEY: "$SK"
  AWS_S3_ENDPOINT: "$INTERNAL_EP"
  AWS_S3_BUCKET: "$BUCKET"
  AWS_DEFAULT_REGION: "us-east-1"
EOF

#### 4. S3 test from the host ####
log "Test S3 via https://$ROUTE/$BUCKET"
S3="curl -sk --fail-with-body --aws-sigv4 aws:amz:us-east-1:s3 --user $AK:$SK"
OBJ="hello-$(date +%s).txt"
TMP=$(mktemp)
echo "OpenShift AI - MCG test" > "$TMP"
$S3 -T "$TMP" "https://$ROUTE/$BUCKET/$OBJ" >/dev/null || die "S3 PUT failed"
GOT=$($S3 "https://$ROUTE/$BUCKET/$OBJ") || die "S3 GET failed"
[ "$GOT" = "$(cat "$TMP")" ] || die "object read back differs"
$S3 -X DELETE "https://$ROUTE/$BUCKET/$OBJ" >/dev/null || die "S3 DELETE failed"
rm -f "$TMP"
log "OK: PUT / GET / DELETE"

echo
echo "=== Object storage ready ==="
echo "RHOAI project     : $PROJECT (connection 's3-$PROJECT' in the dashboard)"
echo "Bucket            : $BUCKET"
echo "Internal endpoint : $INTERNAL_EP"
echo "External endpoint : https://$ROUTE"
echo "Credentials       : oc extract secret/$PROJECT-bucket -n $PROJECT --to=-"
