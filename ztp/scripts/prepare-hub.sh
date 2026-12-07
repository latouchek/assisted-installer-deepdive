#!/usr/bin/env bash
# Turns an OpenShift cluster into a GitOps ZTP hub, in the order of the README (part 3):
#   1. operators: ACM, OpenShift GitOps, TALM (hub/operators.yaml)
#   2. MultiClusterHub with the SiteConfig operator (hub/multiclusterhub.yaml)
#   3. Assisted Installer service of MCE (hub/agentserviceconfig.yaml)
#   4. metal3, to drive BMCs (hub/provisioning.yaml)
#   5. PolicyGenerator plugin in Argo CD (hub/argocd-policy-generator-patch.yaml)
# Each step waits for its result and can be run again. Needs oc logged in to the hub as cluster-admin.
#
# Usage: scripts/prepare-hub.sh
set -euo pipefail
cd "$(dirname "$0")/.."
log() { printf '%s %s\n' "$(date +%T)" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }
# wait_for <timeout-s> <description> <command...>: runs the command every 10 s until it succeeds
wait_for() {
  local t=$1 what=$2; shift 2
  local end=$(( $(date +%s) + t ))
  until "$@" >/dev/null 2>&1; do
    [ "$(date +%s)" -lt "$end" ] || die "timeout ($t s) waiting for $what"
    sleep 10
  done
  log "OK: $what"
}
csv_ok() {   # csv_ok <namespace> <package>: the CSV of the package's Subscription has succeeded
  # (full resource name: once ACM is installed, "subscription" alone means the ACM Subscription kind)
  local csv
  csv=$(oc -n "$1" get subscriptions.operators.coreos.com "$2" -o jsonpath='{.status.installedCSV}' 2>/dev/null) || return 1
  [ -n "$csv" ] && [ "$(oc -n "$1" get csv "$csv" -o jsonpath='{.status.phase}' 2>/dev/null)" = Succeeded ]
}

oc whoami >/dev/null 2>&1 || die "oc is not logged in (KUBECONFIG)"
oc get storageclass -o jsonpath='{.items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")].metadata.name}' \
  | grep -q . || die "no default StorageClass: the hub services need persistent volumes (LVM Storage)"

log "1. Operators: ACM, OpenShift GitOps, TALM"
oc apply -f hub/operators.yaml >/dev/null
wait_for 900 "ACM operator"     csv_ok open-cluster-management advanced-cluster-management
wait_for 900 "GitOps operator"  csv_ok openshift-gitops-operator openshift-gitops-operator
# TALM is checked after step 2: its controller needs the ManifestWork API of the multicluster engine and
# restarts until the MultiClusterHub has created it.

log "2. MultiClusterHub (installs MCE, ~10 min)"
wait_for 300 "MultiClusterHub CRD" oc get crd multiclusterhubs.operator.open-cluster-management.io
oc apply -f hub/multiclusterhub.yaml >/dev/null
wait_for 1800 "MultiClusterHub Running" \
  bash -c '[ "$(oc -n open-cluster-management get multiclusterhub multiclusterhub -o jsonpath={.status.phase})" = Running ]'
wait_for 600 "ClusterInstance API (SiteConfig operator)" oc get crd clusterinstances.siteconfig.open-cluster-management.io
wait_for 300 "default ClusterInstance templates" oc -n open-cluster-management get configmap ai-cluster-templates-v1 ai-node-templates-v1
wait_for 900 "TALM operator" csv_ok openshift-operators topology-aware-lifecycle-manager

log "3. Assisted Installer service (AgentServiceConfig)"
oc apply -f hub/agentserviceconfig.yaml >/dev/null
wait_for 900 "assisted-service" oc -n multicluster-engine rollout status deployment/assisted-service --timeout=10s
wait_for 900 "assisted-image-service" oc -n multicluster-engine rollout status statefulset/assisted-image-service --timeout=10s

log "4. metal3 (Provisioning)"
oc apply -f hub/provisioning.yaml >/dev/null
wait_for 900 "metal3 (Ironic, bare metal operator)" oc -n openshift-machine-api rollout status deployment/metal3 --timeout=10s

log "5. PolicyGenerator plugin in Argo CD"
acm=$(oc -n open-cluster-management get subscriptions.operators.coreos.com advanced-cluster-management -o jsonpath='{.status.installedCSV}')
tag=v$(echo "$acm" | sed -E 's/.*\.v([0-9]+\.[0-9]+).*/\1/')       # advanced-cluster-management.v2.16.1 -> v2.16
wait_for 600 "Argo CD instance openshift-gitops" oc -n openshift-gitops get argocd openshift-gitops
oc -n openshift-gitops patch argocd openshift-gitops --type merge \
  --patch "$(sed "s/ACM_IMAGE_TAG/$tag/" hub/argocd-policy-generator-patch.yaml)" >/dev/null
log "   plugin image tag $tag ($acm)"
wait_for 600 "Argo CD repo server with the plugin" bash -c \
  'oc -n openshift-gitops get deployment openshift-gitops-repo-server -o jsonpath="{.spec.template.spec.initContainers[*].name}" | grep -q policy-generator-install &&
   oc -n openshift-gitops rollout status deployment/openshift-gitops-repo-server --timeout=10s'

log "Hub ready for GitOps ZTP. Argo CD: https://$(oc -n openshift-gitops get route openshift-gitops-server -o jsonpath='{.spec.host}')"
