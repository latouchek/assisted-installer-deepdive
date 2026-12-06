#!/usr/bin/env bash
# Day-2 configuration of a cluster, according to its profile. Called at the end of deploy-cluster.sh
# (SKIP_DAY2=1 to skip it), and can be run again on its own: every step is idempotent.
#
# Usage: scripts/day2.sh <sno|sno-ai|compact|compact-ai>
#
#   1. all clusters:          clean up an image-pruner job that failed during the installation
#   2. odf in OLM_OPERATORS:  wait for the StorageCluster, DAY2_ODF_PROFILE (lean|balanced|performance),
#                             Ceph HEALTH_OK, ocs-storagecluster-ceph-rbd default StorageClass if none
#   3. DAY2_REGISTRY:         internal image registry on a PVC: auto (ODF CephFS RWX, else LVM RWO), odf, lvm, no
#                             DAY2_REGISTRY_SIZE (20Gi), DAY2_REGISTRY_ROUTE (true: external route)
#   4. OpenShift AI:          openshift-ai in OLM_OPERATORS (Assisted Installer, SNO) or DAY2_OPENSHIFT_AI=yes
#                             (rhods-operator installed here, channel DAY2_RHOAI_CHANNEL, default stable):
#                             KServe RawDeployment, no Service Mesh, wait for the DataScienceCluster
#   5. DAY2_OPERATORS:        operators installed with install-operator.sh, comma separated,
#                             each one "package[:channel[:namespace]]"
#   6. DAY2_S3=yes:           S3 bucket + connection (mcg-s3-install.sh): MCG of a full ODF, else
#                             standalone MCG on LVM Storage
#   7. final check:           ClusterVersion Available, ClusterOperators, pods
# Variables come from config/<topology>.env and the environment (see docs/04 and docs/05).
set -o pipefail
SCRIPTS="$(dirname "$(readlink -f "$0")")"
source "$SCRIPTS/lib/common.sh"
TOPO=${1:-}
[ -n "$TOPO" ] || { sed -n '2,21p' "$0"; exit 2; }
load_config "$TOPO"
export KUBECONFIG="${KUBECONFIG:-$KUBE_DIR/config-$CLUSTER_NAME}"
export CLUSTER_NAME
oc whoami >/dev/null 2>&1 || die "oc is not logged in (KUBECONFIG=$KUBECONFIG)"
ERRORS=0
fail() { warn "$*"; ERRORS=$((ERRORS + 1)); }
log "Day 2 for $CLUSTER_NAME ($TOPO): operators [${OLM_OPERATORS}], day-2 operators [${DAY2_OPERATORS:-}], OpenShift AI on day 2 ${DAY2_OPENSHIFT_AI:-no}, S3 ${DAY2_S3:-no}, registry ${DAY2_REGISTRY:-auto}"

#### 1. image-pruner job failed during the installation ####
# The pruner CronJob runs daily at 00:00 UTC. If that falls during the installation (API not ready),
# the job fails, the image-registry operator goes Degraded (ImagePrunerJobFailed) and ClusterVersion
# is not Available until the next successful run, 24 h later. Deleting the failed job clears it.
FAILED_JOBS=$(oc get jobs -n openshift-image-registry -o json 2>/dev/null \
  | jq -r '.items[] | select(.metadata.name | startswith("image-pruner")) | select(any(.status.conditions[]?; .type == "Failed" and .status == "True")) | .metadata.name')
for j in $FAILED_JOBS; do
  log "Deleting failed job openshift-image-registry/$j"
  oc delete job "$j" -n openshift-image-registry >/dev/null || fail "could not delete job $j"
done
if [ -n "$FAILED_JOBS" ]; then
  registry_ok() { [ "$(oc get co image-registry -o jsonpath='{.status.conditions[?(@.type=="Degraded")].status}')" = False ]; }
  wait_for 300 "image-registry not Degraded" registry_ok || fail "image-registry still Degraded: oc get co image-registry -o yaml"
fi

#### 2. ODF (full: Ceph on the nodes' disks, installed by the Assisted Installer) ####
# The Assisted Installer says 'installed' before ODF has finished: the StorageCluster, the Ceph pools and
# the StorageClasses come a few minutes later. The registry (CephFS) and S3 (MCG) steps need them.
if [[ ",$OLM_OPERATORS," == *",odf,"* ]]; then
  ODF_NS=openshift-storage
  odf_ready() { [ "$(oc get storagecluster ocs-storagecluster -n $ODF_NS -o jsonpath='{.status.phase}')" = Ready ]; }
  ceph_ok() { [ "$(oc get cephcluster -n $ODF_NS -o jsonpath='{.items[0].status.ceph.health}')" = HEALTH_OK ]; }
  if wait_for 2400 "ODF StorageCluster Ready" odf_ready; then
    # Resource profile: lean lowers the CPU/memory requests and limits of the Ceph daemons and NooBaa.
    # Changing it restarts them one by one (Ceph stays available with 3 replicas).
    PROFILE=${DAY2_ODF_PROFILE:-}
    CUR=$(oc get storagecluster ocs-storagecluster -n $ODF_NS -o jsonpath='{.spec.resourceProfile}')
    if [ -n "$PROFILE" ] && [ "$PROFILE" != "${CUR:-balanced}" ]; then
      oc patch storagecluster ocs-storagecluster -n $ODF_NS --type merge \
        -p "{\"spec\":{\"resourceProfile\":\"$PROFILE\"}}" >/dev/null \
        && log "ODF resource profile: ${CUR:-balanced} -> $PROFILE" || fail "ODF resource profile patch failed"
      sleep 60   # let the operator start the change before checking the phase again
      wait_for 1800 "ODF StorageCluster Ready (profile $PROFILE)" odf_ready || fail "StorageCluster not Ready after the profile change: oc get storagecluster -n $ODF_NS -o yaml"
    fi
    # Daemons restarting (profile change, first start) give a transient HEALTH_WARN
    wait_for 900 "Ceph HEALTH_OK" ceph_ok \
      || fail "Ceph $(oc get cephcluster -n $ODF_NS -o jsonpath='{.items[0].status.ceph.health}'): oc rsh -n $ODF_NS deploy/rook-ceph-tools ceph health detail (or the ODF console)"
    # A default StorageClass for the PVCs that do not name one (workbenches, pipelines, model registry...)
    DEFAULT_SC=$(oc get sc -o json | jq -r '[.items[] | select(.metadata.annotations["storageclass.kubernetes.io/is-default-class"] == "true") | .metadata.name] | join(",")')
    if [ -z "$DEFAULT_SC" ]; then
      oc patch sc ocs-storagecluster-ceph-rbd -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}' >/dev/null \
        && log "Default StorageClass: ocs-storagecluster-ceph-rbd" || fail "could not make ocs-storagecluster-ceph-rbd the default StorageClass"
    else
      log "Default StorageClass: $DEFAULT_SC"
    fi
  else
    fail "ODF StorageCluster not Ready: oc get storagecluster,cephcluster -n $ODF_NS; oc get pods -n $ODF_NS"
  fi
fi

#### 3. Internal image registry with persistent storage ####
# Without storage, the registry stays Removed (no image builds, no image streams pushed in the cluster).
# DAY2_REGISTRY=auto picks the storage from what the cluster has:
#   ODF CephFS (ocs-storagecluster-cephfs): RWX PVC, 2 replicas, rolling updates
#   LVM Storage (lvms-vg1, SNO or compact with lvm): RWO PVC, 1 replica, Recreate (one pod at a time)
# DAY2_REGISTRY=odf|lvm forces one, DAY2_REGISTRY=no leaves the registry alone.
REG=${DAY2_REGISTRY:-auto}
if [ "$REG" = auto ]; then
  if oc get sc ocs-storagecluster-cephfs >/dev/null 2>&1; then REG=odf
  elif oc get sc lvms-vg1 >/dev/null 2>&1; then REG=lvm
  else REG=none
  fi
fi
case "$REG" in
  odf) REG_SC=ocs-storagecluster-cephfs; REG_MODE=ReadWriteMany; REG_PATCH='{"spec":{"replicas":2,"rolloutStrategy":"RollingUpdate"}}' ;;
  lvm) REG_SC=lvms-vg1; REG_MODE=ReadWriteOnce; REG_PATCH='{"spec":{"replicas":1,"rolloutStrategy":"Recreate"}}' ;;
  none) warn "image registry: no ODF CephFS nor LVM StorageClass, registry left as is" ;;
  no) ;;
  *) fail "DAY2_REGISTRY=$REG: expected auto, odf, lvm or no" ;;
esac
if [ -n "${REG_SC:-}" ]; then
  log "Image registry: PVC ${DAY2_REGISTRY_SIZE:-20Gi} $REG_MODE on $REG_SC"
  # A bound PVC cannot be changed: only create it if it does not exist
  if ! oc get pvc image-registry-storage -n openshift-image-registry >/dev/null 2>&1; then
    oc apply -f - >/dev/null <<EOF || fail "image registry PVC not created"
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: image-registry-storage
  namespace: openshift-image-registry
spec:
  accessModes: [$REG_MODE]
  resources:
    requests:
      storage: ${DAY2_REGISTRY_SIZE:-20Gi}
  volumeMode: Filesystem
  storageClassName: $REG_SC
EOF
  fi
  REG_CFG=$(jq -nc --argjson route "${DAY2_REGISTRY_ROUTE:-true}" \
    '{spec: {managementState: "Managed", storage: {pvc: {claim: "image-registry-storage"}}, defaultRoute: $route}}')
  { oc patch configs.imageregistry.operator.openshift.io cluster --type merge -p "$REG_PATCH" >/dev/null &&
    oc patch configs.imageregistry.operator.openshift.io cluster --type merge -p "$REG_CFG" >/dev/null; } \
    || fail "image registry configuration failed"
  registry_ready() {
    [ "$(oc get co image-registry -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')" = True ] &&
    [ "$(oc get co image-registry -o jsonpath='{.status.conditions[?(@.type=="Progressing")].status}')" = False ] &&
    [ "$(oc get deploy image-registry -n openshift-image-registry -o jsonpath='{.status.availableReplicas}')" -ge 1 ]
  }
  wait_for 600 "image registry deployed" registry_ready || fail "image registry not ready: oc get co image-registry; oc get pods -n openshift-image-registry"
  [ "${DAY2_REGISTRY_ROUTE:-true}" = true ] && log "Registry route: $(route_host openshift-image-registry default-route)"
fi

#### 4. OpenShift AI ####
# Two ways in:
#  - openshift-ai in OLM_OPERATORS: the Assisted Installer installed it (SNO only: it refuses a cluster
#    without 2 workers) and created the DSCInitialization and the DataScienceCluster;
#  - DAY2_OPENSHIFT_AI=yes (compact-ai): installed here. Channel 'stable' by default, the one the
#    Assisted Installer uses (RHOAI 2.25); the 3.x channels have other APIs and are not covered here.
#    Same choices as the Assisted Installer on SNO: no Service Mesh, KServe in RawDeployment.
RHOAI=no
if [[ ",$OLM_OPERATORS," == *",openshift-ai,"* ]]; then RHOAI=assisted
elif [ "${DAY2_OPENSHIFT_AI:-no}" = yes ]; then RHOAI=day2
fi
if [ $RHOAI = day2 ]; then
  log "OpenShift AI: rhods-operator, channel ${DAY2_RHOAI_CHANNEL:-stable}"
  if bash "$SCRIPTS/install-operator.sh" rhods-operator -c "${DAY2_RHOAI_CHANNEL:-stable}" -n redhat-ods-operator; then
    # The operator creates the DSCInitialization default-dsci. Service Mesh Removed, as the Assisted
    # Installer sets it on SNO: the Service Mesh operator is not installed, KServe RawDeployment does not need it.
    if wait_for 600 "DSCInitialization default-dsci" oc get dscinitialization default-dsci; then
      oc patch dscinitialization default-dsci --type merge -p '{"spec":{"serviceMesh":{"managementState":"Removed"}}}' >/dev/null \
        && log "DSCInitialization: Service Mesh Removed" || fail "DSCInitialization patch failed"
    else
      fail "no DSCInitialization default-dsci"
    fi
    # Components: those of the Assisted Installer template, KServe in RawDeployment from the start
    if ! oc get datasciencecluster default-dsc >/dev/null 2>&1; then
      oc apply -f "$REPO_DIR/manifests/day2/datasciencecluster.yaml" >/dev/null \
        && log "DataScienceCluster default-dsc created" || fail "DataScienceCluster not created"
    fi
  else
    fail "rhods-operator not installed"
  fi
fi
if [ $RHOAI != no ]; then
  # The SNO template of the Assisted Installer sets KServe to Removed, but odh-model-controller (RHOAI 2.25)
  # always watches LLMInferenceService, a CRD that only KServe installs: it crash-loops and the
  # DataScienceCluster stays NotReady. KServe in RawDeployment (no Serverless, no Service Mesh) fixes it.
  if wait_for 1800 "DataScienceCluster default-dsc exists" oc get datasciencecluster default-dsc; then
    oc patch datasciencecluster default-dsc --type merge -p \
      '{"spec":{"components":{"kserve":{"managementState":"Managed","defaultDeploymentMode":"RawDeployment","serving":{"managementState":"Removed"}}}}}' \
      >/dev/null && log "KServe: Managed, RawDeployment" || fail "KServe RawDeployment patch failed"
    dsc_ready() { [ "$(oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}')" = Ready ]; }
    wait_for 1800 "DataScienceCluster Ready" dsc_ready || fail "DataScienceCluster not Ready: oc get dsc default-dsc -o yaml"
    log "RHOAI dashboard: https://$(route_host redhat-ods-applications rhods-dashboard)"
  else
    fail "no DataScienceCluster default-dsc"
  fi
fi

#### 5. Day-2 operators ####
for spec in ${DAY2_OPERATORS//,/ }; do
  IFS=: read -r pkg channel ns <<<"$spec"
  log "Day-2 operator: $pkg"
  bash "$SCRIPTS/install-operator.sh" "$pkg" ${channel:+-c "$channel"} ${ns:+-n "$ns"} || fail "operator $pkg not installed"
done

#### 6. S3 object storage ####
# mcg-s3-install.sh uses the MCG of a full ODF if there is one, else installs a standalone MCG on LVM
if [ "${DAY2_S3:-no}" = yes ]; then
  if oc get sc ocs-storagecluster-ceph-rbd >/dev/null 2>&1 || oc get sc lvms-vg1 >/dev/null 2>&1; then
    bash "$SCRIPTS/mcg-s3-install.sh" "${DAY2_S3_PROJECT:-demo-ai}" || fail "S3 storage (mcg-s3-install.sh) failed"
  else
    fail "DAY2_S3=yes needs ODF (odf in OLM_OPERATORS, 3 nodes) or LVM Storage (lvm in OLM_OPERATORS)"
  fi
fi

#### 7. Final check ####
cv_available() { [ "$(oc get clusterversion version -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')" = True ]; }
wait_for 600 "ClusterVersion Available" cv_available || fail "ClusterVersion not Available: $(oc get clusterversion version -o jsonpath='{.status.conditions[?(@.type=="Failing")].message}')"
# Configuring the registry changes the cluster image config: kube-apiserver and openshift-apiserver roll out
# a new revision (~10 min on 3 nodes). On SNO the only kube-apiserver restarts: the API is down for a while
# and a revision can start a minute after the configuration. So the check must see the API answer (an
# empty answer from a failed 'oc' is not "nothing wrong"), and see it settled twice, 60 s apart.
co_settled() {
  local out
  out=$(oc get co --no-headers 2>/dev/null) && [ -n "$out" ] \
    && [ -z "$(awk '$3!="True"||$4!="False"||$5!="False"' <<<"$out")" ]
}
co_stable() { co_settled && sleep 60 && co_settled; }
wait_for 1800 "all ClusterOperators settled (twice, 60 s apart)" co_stable \
  || fail "ClusterOperators not settled: $(oc get co --no-headers | awk '$3!="True"||$4!="False"||$5!="False"{printf "%s ", $1}')"
# ClusterVersion keeps Failing=True for a few minutes after a ClusterOperator went Degraded during the
# rollout, even once it is fine again (seen: console, 4 min). Wait for it to clear.
cv_not_failing() { [ "$(oc get clusterversion version -o jsonpath='{.status.conditions[?(@.type=="Failing")].status}')" = False ]; }
wait_for 900 "ClusterVersion not Failing" cv_not_failing \
  || fail "ClusterVersion Failing: $(oc get clusterversion version -o jsonpath='{.status.conditions[?(@.type=="Failing")].message}')"
if PODS=$(oc get pods -A --no-headers 2>/dev/null); then
  BAD_PODS=$(awk '$4=="CrashLoopBackOff"||$4=="ImagePullBackOff"||$4=="ErrImagePull"{print $1"/"$2" "$4}' <<<"$PODS")
  [ -z "$BAD_PODS" ] || fail "pods in error: $BAD_PODS"
else
  fail "could not list the pods (API not reachable)"
fi

if [ $ERRORS = 0 ]; then log "Day 2 done: no problem found"; else warn "Day 2 done with $ERRORS problem(s), see above"; fi
exit $ERRORS
