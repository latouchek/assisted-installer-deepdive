#!/usr/bin/env bash
# Internal image registry of the cluster, on persistent storage. After a bare metal installation the
# registry has no storage and stays Removed: no builds, no images pushed into the cluster.
# Called by day2.sh (DAY2_REGISTRY), can be run alone on any cluster. Idempotent.
# Comes from the lab script 06-localregistry-odf.sh.
#
# Usage: scripts/registry-setup.sh [auto|odf|lvm] [options]
#   auto (default)  ODF CephFS if the cluster has it, else LVM Storage
#   odf             PVC ReadWriteMany on ocs-storagecluster-cephfs, 2 replicas, rolling updates
#   lvm             PVC ReadWriteOnce on lvms-vg1, 1 replica, rolloutStrategy Recreate (an RWO volume
#                   cannot be mounted by the old and the new pod at the same time)
#   -s, --size <q>  PVC size (default 60Gi on ODF, for images of model servers, 20Gi on LVM). A bound PVC is never resized or replaced
#   --no-route      do not expose the registry outside the cluster (defaultRoute: false)
# KUBECONFIG defaults to kube/config-<CLUSTER_NAME> (CLUSTER_NAME default: hub-cluster).
# Exit code: 0 done, 3 no ODF CephFS nor LVM StorageClass (nothing changed), 1 error.
set -o pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
export KUBECONFIG="${KUBECONFIG:-$REPO_DIR/kube/config-${CLUSTER_NAME:-hub-cluster}}"

MODE=auto; SIZE=; ROUTE=true
while [ $# -gt 0 ]; do
  case "$1" in
    auto|odf|lvm) MODE=$1 ;;
    -s|--size) SIZE=$2; shift ;;
    --no-route) ROUTE=false ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) die "unknown argument $1 (scripts/registry-setup.sh -h)" ;;
  esac
  shift
done
NS=openshift-image-registry
oc whoami >/dev/null 2>&1 || die "oc is not logged in (KUBECONFIG=$KUBECONFIG)"

#### 1. Storage ####
if [ "$MODE" = auto ]; then
  if oc get sc ocs-storagecluster-cephfs >/dev/null 2>&1; then MODE=odf
  elif oc get sc lvms-vg1 >/dev/null 2>&1; then MODE=lvm
  else warn "no ODF CephFS nor LVM StorageClass: registry left as is"; exit 3
  fi
fi
case "$MODE" in
  odf) SIZE=${SIZE:-60Gi}; SC=ocs-storagecluster-cephfs; ACCESS=ReadWriteMany; DEFAULT_SC=ocs-storagecluster-ceph-rbd
       SCALE='{"spec":{"replicas":2,"rolloutStrategy":"RollingUpdate"}}' ;;
  lvm) SIZE=${SIZE:-20Gi}; SC=lvms-vg1; ACCESS=ReadWriteOnce; DEFAULT_SC=lvms-vg1
       SCALE='{"spec":{"replicas":1,"rolloutStrategy":"Recreate"}}' ;;
esac
oc get sc "$SC" >/dev/null 2>&1 || die "StorageClass $SC not found"
log "Image registry: PVC $SIZE $ACCESS on $SC, route $ROUTE"

#### 2. PVC ####
# The annotations mark the claim as the registry's, as the registry operator does for the claims it creates
if oc get pvc image-registry-storage -n $NS >/dev/null 2>&1; then
  log "PVC $NS/image-registry-storage already there ($(oc get pvc image-registry-storage -n $NS -o jsonpath='{.spec.storageClassName} {.status.phase}')), kept"
else
  oc apply -f - >/dev/null <<EOF || die "PVC not created"
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: image-registry-storage
  namespace: $NS
  annotations:
    imageregistry.openshift.io: "true"
spec:
  accessModes: [$ACCESS]
  resources:
    requests:
      storage: $SIZE
  volumeMode: Filesystem
  storageClassName: $SC
EOF
  log "PVC $NS/image-registry-storage created"
fi

#### 3. Default StorageClass ####
# For the PVCs that name no StorageClass. Only set one if the cluster has none. With the Assisted Installer,
# lvms-vg1 is the default with the openshift-ai operator but not with lvm alone (seen on OpenShift 5.0.1).
CUR_DEFAULT=$(oc get sc -o json | jq -r '[.items[] | select(.metadata.annotations["storageclass.kubernetes.io/is-default-class"] == "true") | .metadata.name] | join(",")')
if [ -z "$CUR_DEFAULT" ]; then
  make_default_sc "$DEFAULT_SC" && log "Default StorageClass: $DEFAULT_SC" || warn "could not make $DEFAULT_SC the default StorageClass"
else
  log "Default StorageClass: $CUR_DEFAULT"
fi

#### 4. Registry configuration ####
CFG=$(jq -nc --argjson route "$ROUTE" \
  '{spec: {managementState: "Managed", storage: {pvc: {claim: "image-registry-storage"}}, defaultRoute: $route}}')
oc patch configs.imageregistry.operator.openshift.io cluster --type merge -p "$SCALE" >/dev/null \
  && oc patch configs.imageregistry.operator.openshift.io cluster --type merge -p "$CFG" >/dev/null \
  || die "registry configuration failed"

#### 5. Wait ####
registry_ready() {
  [ "$(oc get co image-registry -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')" = True ] &&
  [ "$(oc get co image-registry -o jsonpath='{.status.conditions[?(@.type=="Progressing")].status}')" = False ] &&
  [ "$(oc get deploy image-registry -n $NS -o jsonpath='{.status.availableReplicas}')" -ge 1 ]
}
wait_for 600 "image registry deployed" registry_ready \
  || die "image registry not ready: oc get co image-registry; oc get pods,pvc -n $NS"
log "Registry: $(oc get configs.imageregistry.operator.openshift.io cluster -o jsonpath='{.spec.managementState}, {.spec.replicas} replica(s), claim {.spec.storage.pvc.claim}')"
if [ "$ROUTE" = true ]; then
  HOST=$(route_host $NS default-route)
  log "Route: $HOST"
  echo "Push from the host: podman login -u kubeadmin -p \"\$(oc whoami -t)\" --tls-verify=false $HOST"
  echo "  (oc whoami -t needs a token: oc login -u kubeadmin https://api.<cluster>.<domain>:6443 first)"
fi
