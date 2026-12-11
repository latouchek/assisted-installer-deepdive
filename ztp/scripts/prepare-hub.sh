#!/usr/bin/env bash
# Turns an OpenShift cluster into a GitOps ZTP hub, in the order of the README (part 3):
#   1. operators: ACM, OpenShift GitOps, TALM (hub/operators.yaml)
#   2. MultiClusterHub with the SiteConfig operator (hub/multiclusterhub.yaml)
#   3. Assisted Installer service of MCE (hub/agentserviceconfig.yaml)
#   4. metal3, to drive BMCs (hub/provisioning.yaml)
#   5. PolicyGenerator plugin in Argo CD (hub/argocd-policy-generator-patch.yaml)
# Each step waits for its result and can be run again. Needs oc logged in to the hub as cluster-admin.
#
# Disconnected lab (docs/14-disconnected.md of the repository): with MIRROR_REGISTRY set in config/local.env,
# the Assisted Installer of the hub takes the RHCOS ISOs from IMAGES_URL and hands the mirrors of
# ZTP_MIRROR_RESOURCES_DIRS (registries.conf) and the CA of the registry to the spokes (mirrorRegistryRef).
#
# Usage: scripts/prepare-hub.sh
set -euo pipefail
cd "$(dirname "$0")/.."
REPO_ROOT=$(cd .. && pwd)
# shellcheck disable=SC1091
[ -f "$REPO_ROOT/config/lab.env" ] && source "$REPO_ROOT/config/lab.env"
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
if [ -n "${MIRROR_REGISTRY:-}" ]; then
  for v in ZTP_MIRROR_RESOURCES_DIRS MIRROR_CA_FILE IMAGES_URL; do [ -n "${!v:-}" ] || die "disconnected hub: $v is empty"; done
  PY=$(command -v python3) || die "python3 with PyYAML needed"
  regconf=$(mktemp); trap 'rm -f "$regconf"' EXIT
  "$PY" -I "$REPO_ROOT/scripts/lib/mirror.py" registries-conf "$ZTP_MIRROR_RESOURCES_DIRS" > "$regconf"
  # The ConfigMap must be in the namespace of the AgentServiceConfig, with the label app=assisted-service
  oc -n multicluster-engine create configmap mirror-registry-config --from-file=registries.conf="$regconf" \
    --from-file=ca-bundle.crt="$MIRROR_CA_FILE" --dry-run=client -o yaml \
    | oc label --local -f - app=assisted-service -o yaml | oc apply -f - >/dev/null
  sed "s#https://mirror.openshift.com#${IMAGES_URL%/}#" hub/agentserviceconfig.yaml | oc apply -f - >/dev/null
  oc patch agentserviceconfig agent --type merge -p '{"spec":{"mirrorRegistryRef":{"name":"mirror-registry-config"}}}' >/dev/null
  log "   disconnected: ISOs from $IMAGES_URL, mirrors of $(grep -c '^\[\[registry\]\]' "$regconf") sources handed to the spokes"
else
  oc apply -f hub/agentserviceconfig.yaml >/dev/null
fi
wait_for 900 "assisted-service" oc -n multicluster-engine rollout status deployment/assisted-service --timeout=10s
wait_for 900 "assisted-image-service" oc -n multicluster-engine rollout status statefulset/assisted-image-service --timeout=10s

log "4. metal3 (Provisioning)"
oc apply -f hub/provisioning.yaml >/dev/null
wait_for 900 "metal3 (Ironic, bare metal operator)" oc -n openshift-machine-api rollout status deployment/metal3 --timeout=10s

log "5. PolicyGenerator plugin in Argo CD"
acm=$(oc -n open-cluster-management get subscriptions.operators.coreos.com advanced-cluster-management -o jsonpath='{.status.installedCSV}')
# The image of the ACM release installed, by digest, from the relatedImages of its CSV: a digest is redirected to
# a mirror registry (ImageDigestMirrorSet), a tag is not. Fallback: the tag of the minor version.
img=$(oc -n open-cluster-management get csv "$acm" -o json \
  | jq -r '[.spec.relatedImages[]?.image | select(test("/multicluster-operators-subscription-rhel9@sha256:"))][0] // empty')
[ -n "$img" ] || img=registry.redhat.io/rhacm2/multicluster-operators-subscription-rhel9:v$(echo "$acm" | sed -E 's/.*\.v([0-9]+\.[0-9]+).*/\1/')
wait_for 600 "Argo CD instance openshift-gitops" oc -n openshift-gitops get argocd openshift-gitops
oc -n openshift-gitops patch argocd openshift-gitops --type merge \
  --patch "$(sed "s#registry.redhat.io/rhacm2/multicluster-operators-subscription-rhel9:ACM_IMAGE_TAG#$img#" hub/argocd-policy-generator-patch.yaml)" >/dev/null
log "   plugin image $img ($acm)"
wait_for 600 "Argo CD repo server with the plugin" bash -c \
  'oc -n openshift-gitops get deployment openshift-gitops-repo-server -o jsonpath="{.spec.template.spec.initContainers[*].name}" | grep -q policy-generator-install &&
   oc -n openshift-gitops rollout status deployment/openshift-gitops-repo-server --timeout=10s'

log "Hub ready for GitOps ZTP. Argo CD: https://$(oc -n openshift-gitops get route openshift-gitops-server -o jsonpath='{.spec.host}')"
