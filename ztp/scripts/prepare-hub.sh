#!/usr/bin/env bash
# Turns an OpenShift cluster into a GitOps ZTP hub, in the order of the README (part 3):
#   1. operators: ACM, OpenShift GitOps, TALM (hub/operators.yaml)
#   2. MultiClusterHub with the SiteConfig operator (hub/multiclusterhub.yaml)
#   3. Assisted Installer service of MCE (hub/agentserviceconfig.yaml)
#   4. metal3, to drive BMCs (hub/provisioning.yaml)
#   5. PolicyGenerator plugin in Argo CD (hub/argocd-policy-generator-patch.yaml)
#   6. the administrator login of the lab, if one was chosen (lab-admin.sh)
# Each step waits for its result and can be run again. Needs oc logged in to the hub as cluster-admin.
#
# Disconnected lab (docs/14-disconnected.md of the repository): with MIRROR_REGISTRY set in config/local.env,
# the Assisted Installer of the hub takes the RHCOS ISOs from IMAGES_URL and hands the mirrors of
# ZTP_MIRROR_RESOURCES_DIRS (registries.conf) and the CA of the registry to the spokes (mirrorRegistryRef).
#
# OKD hub (part 18): detected from the release of the cluster (quay.io/okd/...), or HUB_FLAVOR=okd. The community
# counterparts come from hub-okd/ and the catalog okd-lab-operators (step 0): stolostron (upstream of ACM),
# argocd-operator with the instance openshift-gitops, TALM upstream. The catalog image is in the registry of the lab:
# step 0 makes the hub trust its CA and adds its credentials to the global pull secret.
#   OKD_CATALOG_IMAGE   (default registry.lab.test:8443/mirror/okd/okd-lab-operators:v1)
#   LAB_CA_FILE         (default MIRROR_CA_FILE, else /opt/airgap/ca/lab-ca.pem)
#   REGISTRY_AUTH_FILE  (default /opt/airgap/auth.json: only its entry for the registry of the catalog is used)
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
HUB_FLAVOR=${HUB_FLAVOR:-auto}
if [ "$HUB_FLAVOR" = auto ]; then
  # OKD: version x.y.z-okd-scos.n, release image quay.io/okd/... or its mirror .../okd/... (disconnected)
  case "$(oc get clusterversion version -o jsonpath='{.status.desired.version} {.status.desired.image}')" in
    *-okd-*|*/okd/*) HUB_FLAVOR=okd ;; *) HUB_FLAVOR=ocp ;;
  esac
fi
case "$HUB_FLAVOR" in
  ocp) HUB_DIR=hub; ACM_NS=open-cluster-management; ACM_PKG=advanced-cluster-management
       GITOPS_NS=openshift-gitops-operator; GITOPS_PKG=openshift-gitops-operator; TALM_PKG=topology-aware-lifecycle-manager ;;
  okd) HUB_DIR=hub-okd; ACM_NS=open-cluster-management; ACM_PKG=stolostron
       GITOPS_NS=openshift-operators; GITOPS_PKG=argocd-operator; TALM_PKG=cluster-group-upgrades-operator ;;
  *) die "HUB_FLAVOR=$HUB_FLAVOR: expected auto, ocp or okd" ;;
esac
oc get storageclass -o jsonpath='{.items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")].metadata.name}' \
  | grep -q . || die "no default StorageClass: the hub services need persistent volumes (LVM Storage)"

if [ "$HUB_FLAVOR" = okd ]; then
  log "0. Catalog of the OKD lab (okd-lab-operators)"
  OKD_CATALOG_IMAGE=${OKD_CATALOG_IMAGE:-registry.lab.test:8443/mirror/okd/okd-lab-operators:v1}
  LAB_CA_FILE=${LAB_CA_FILE:-${MIRROR_CA_FILE:-/opt/airgap/ca/lab-ca.pem}}
  REGISTRY_AUTH_FILE=${REGISTRY_AUTH_FILE:-/opt/airgap/auth.json}
  reg=${OKD_CATALOG_IMAGE%%/*}
  [ -s "$LAB_CA_FILE" ] || die "LAB_CA_FILE not found: $LAB_CA_FILE (CA of $reg)"
  [ -s "$REGISTRY_AUTH_FILE" ] || die "REGISTRY_AUTH_FILE not found: $REGISTRY_AUTH_FILE (credentials of $reg)"
  # The nodes trust the CA of the registry for pulls (key: host..port)
  oc -n openshift-config create configmap lab-registry-ca --from-file="${reg/:/..}=$LAB_CA_FILE" \
    --dry-run=client -o yaml | oc apply -f - >/dev/null
  oc patch image.config.openshift.io cluster --type merge -p '{"spec":{"additionalTrustedCA":{"name":"lab-registry-ca"}}}' >/dev/null
  # Global pull secret: add the entry of the registry, keep the others
  ps=$(mktemp); trap 'rm -f "$ps"' EXIT
  oc -n openshift-config get secret pull-secret -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d \
    | python3 -I -c 'import json,sys; ps=json.load(sys.stdin); a=json.load(open(sys.argv[1]))["auths"][sys.argv[2]]; ps.setdefault("auths",{})[sys.argv[2]]=a; print(json.dumps(ps))' \
      "$REGISTRY_AUTH_FILE" "$reg" > "$ps"
  oc -n openshift-config set data secret/pull-secret --from-file=.dockerconfigjson="$ps" >/dev/null
  sed "s#OKD_CATALOG_IMAGE#$OKD_CATALOG_IMAGE#" hub-okd/catalogsource.yaml | oc apply -f - >/dev/null
  wait_for 900 "catalog okd-lab-operators READY" bash -c \
    '[ "$(oc -n openshift-marketplace get catalogsource okd-lab-operators -o jsonpath={.status.connectionState.lastObservedState})" = READY ]'
fi

log "1. Operators: ACM, Argo CD (OpenShift GitOps or argocd-operator), TALM ($HUB_FLAVOR)"
oc apply -f $HUB_DIR/operators.yaml >/dev/null
wait_for 900 "ACM operator ($ACM_PKG)"     csv_ok $ACM_NS $ACM_PKG
wait_for 900 "GitOps operator ($GITOPS_PKG)"  csv_ok $GITOPS_NS $GITOPS_PKG
if [ "$HUB_FLAVOR" = okd ]; then
  # argocd-operator creates no instance: openshift-gitops, as with OpenShift GitOps
  wait_for 300 "ArgoCD CRD" oc get crd argocds.argoproj.io
  # CA of the ingress for the Argo CD server (hub-okd/argocd.yaml, OpenShift login through Dex)
  oc create namespace openshift-gitops --dry-run=client -o yaml | oc apply -f - >/dev/null
  oc -n openshift-config-managed get configmap default-ingress-cert -o jsonpath='{.data.ca-bundle\.crt}' |
    oc -n openshift-gitops create configmap okd-lab-ingress-ca --from-file=ca-bundle.crt=/dev/stdin \
      --dry-run=client -o yaml | oc apply -f - >/dev/null
  oc apply -f hub-okd/argocd.yaml >/dev/null
fi
# TALM is checked after step 2: its controller needs the ManifestWork API of the multicluster engine and
# restarts until the MultiClusterHub has created it.

log "2. MultiClusterHub (installs MCE, ~10 min)"
wait_for 300 "MultiClusterHub CRD" oc get crd multiclusterhubs.operator.open-cluster-management.io
oc apply -f $HUB_DIR/multiclusterhub.yaml >/dev/null
wait_for 1800 "MultiClusterHub Running" \
  bash -c '[ "$(oc -n open-cluster-management get multiclusterhub multiclusterhub -o jsonpath={.status.phase})" = Running ]'
wait_for 600 "ClusterInstance API (SiteConfig operator)" oc get crd clusterinstances.siteconfig.open-cluster-management.io
wait_for 300 "default ClusterInstance templates" oc -n open-cluster-management get configmap ai-cluster-templates-v1 ai-node-templates-v1
wait_for 900 "TALM operator ($TALM_PKG)" csv_ok openshift-operators $TALM_PKG
if [ "$HUB_FLAVOR" = okd ]; then
  # Image service able to read the EROFS root of CentOS Stream 10 CoreOS ISOs (hub-okd/image-overrides.yaml)
  mce_ns=$(oc get multiclusterengine -o jsonpath='{.items[0].spec.targetNamespace}')
  oc -n "$mce_ns" apply -f hub-okd/image-overrides.yaml >/dev/null
  oc annotate multiclusterengine multiclusterengine --overwrite \
    installer.multicluster.openshift.io/image-overrides-configmap=okd-image-overrides >/dev/null
  # Console plugins of the 5.0 line (PatternFly 6, like the OKD 5.0 console): hub-okd/*image-overrides.yaml
  oc apply -f hub-okd/console-rbac.yaml >/dev/null
  oc apply -f hub-okd/acm-image-overrides.yaml >/dev/null
  oc -n open-cluster-management annotate multiclusterhub multiclusterhub --overwrite \
    installer.open-cluster-management.io/image-overrides-configmap=okd-acm-image-overrides >/dev/null
  log "   image overrides: assisted-image-service of the Assisted Installer project, console plugins of the 5.0 line"
fi

log "3. Assisted Installer service (AgentServiceConfig)"
# Namespace of the multicluster engine: multicluster-engine (MCE), stolostron-engine (community, OKD)
MCE_NS=$(oc get multiclusterengine -o jsonpath='{.items[0].spec.targetNamespace}' 2>/dev/null)
MCE_NS=${MCE_NS:-multicluster-engine}
if [ -n "${MIRROR_REGISTRY:-}" ]; then
  for v in ZTP_MIRROR_RESOURCES_DIRS MIRROR_CA_FILE IMAGES_URL; do [ -n "${!v:-}" ] || die "disconnected hub: $v is empty"; done
  PY=$(command -v /usr/bin/python3) || die "python3 with PyYAML needed"
  regconf=$(mktemp); trap 'rm -f "$regconf"' EXIT
  "$PY" -I "$REPO_ROOT/scripts/lib/mirror.py" registries-conf "$ZTP_MIRROR_RESOURCES_DIRS" > "$regconf"
  # The ConfigMap must be in the namespace of the AgentServiceConfig, with the label app=assisted-service
  oc -n $MCE_NS create configmap mirror-registry-config --from-file=registries.conf="$regconf" \
    --from-file=ca-bundle.crt="$MIRROR_CA_FILE" --dry-run=client -o yaml \
    | oc label --local -f - app=assisted-service -o yaml | oc apply -f - >/dev/null
  # RHCOS (mirror.openshift.com) and SCOS (rhcos.mirror.openshift.com) ISOs: same paths on the image server of the lab
  sed -e "s#https://rhcos.mirror.openshift.com#${IMAGES_URL%/}#" -e "s#https://mirror.openshift.com#${IMAGES_URL%/}#" \
    $HUB_DIR/agentserviceconfig.yaml | oc apply -f - >/dev/null
  oc patch agentserviceconfig agent --type merge -p '{"spec":{"mirrorRegistryRef":{"name":"mirror-registry-config"}}}' >/dev/null
  log "   disconnected: ISOs from $IMAGES_URL, mirrors of $(grep -c '^\[\[registry\]\]' "$regconf") sources handed to the spokes"
else
  # The latest ISOs of 4.22 and later and of 5.x (rule of the lab); without an answer of the mirror, those of the file
  if [ "$HUB_DIR" = hub ] && asc=$(../scripts/update-ai-versions.sh --hub 2>/dev/null) && [ -n "$asc" ]; then oc apply -f - <<<"$asc" >/dev/null
  else log "   ISOs of the file: the latest ones could not be read"; oc apply -f $HUB_DIR/agentserviceconfig.yaml >/dev/null; fi
fi
wait_for 900 "assisted-service" oc -n $MCE_NS rollout status deployment/assisted-service --timeout=10s
wait_for 900 "assisted-image-service" oc -n $MCE_NS rollout status statefulset/assisted-image-service --timeout=10s

log "4. metal3 (Provisioning)"
oc apply -f $HUB_DIR/provisioning.yaml >/dev/null
wait_for 900 "metal3 (Ironic, bare metal operator)" oc -n openshift-machine-api rollout status deployment/metal3 --timeout=10s

log "5. PolicyGenerator plugin in Argo CD"
acm=$(oc -n $ACM_NS get subscriptions.operators.coreos.com $ACM_PKG -o jsonpath='{.status.installedCSV}')
# The image of the ACM release installed, by digest, from the relatedImages of its CSV: a digest is redirected to
# a mirror registry (ImageDigestMirrorSet), a tag is not. Fallback: the tag of the minor version.
img=$(oc -n $ACM_NS get csv "$acm" -o json \
  | jq -r '[.spec.relatedImages[]?.image | select(test("/multicluster-operators-subscription(-rhel9)?@sha256:"))][0] // empty')
[ -n "$img" ] || [ "$HUB_FLAVOR" = okd ] || img=registry.redhat.io/rhacm2/multicluster-operators-subscription-rhel9:v$(echo "$acm" | sed -E 's/.*\.v([0-9]+\.[0-9]+).*/\1/')
[ -n "$img" ] || die "no PolicyGenerator image in the relatedImages of $acm"
wait_for 600 "Argo CD instance openshift-gitops" oc -n openshift-gitops get argocd openshift-gitops
oc -n openshift-gitops patch argocd openshift-gitops --type merge \
  --patch "$(sed -e "s#registry.redhat.io/rhacm2/multicluster-operators-subscription-rhel9:ACM_IMAGE_TAG#$img#" -e "s#PLUGIN_IMAGE#$img#" $HUB_DIR/argocd-policy-generator-patch.yaml)" >/dev/null
log "   plugin image $img ($acm)"
wait_for 600 "Argo CD repo server with the plugin" bash -c \
  'oc -n openshift-gitops get deployment openshift-gitops-repo-server -o jsonpath="{.spec.template.spec.initContainers[*].name}" | grep -q policy-generator-install &&
   oc -n openshift-gitops rollout status deployment/openshift-gitops-repo-server --timeout=10s'

log "6. The administrator login of the lab"
# Not CREDS_DIR: config/lab.env, read above, gives it another meaning (the folder credentials itself)
if [ -s "$REPO_ROOT/credentials/lab-admin" ]; then CREDS_DIR=$REPO_ROOT scripts/lab-admin.sh || log "   not applied: run scripts/lab-admin.sh again (the hub is ready without it)"
else log "   none chosen: scripts/lab-admin.sh set, in a terminal, by the user (kubeadmin until then)"; fi

log "Hub ready for GitOps ZTP. Argo CD: https://$(oc -n openshift-gitops get route openshift-gitops-server -o jsonpath='{.spec.host}')"
