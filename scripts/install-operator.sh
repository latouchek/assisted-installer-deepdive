#!/usr/bin/env bash
# Installs an OLM operator on a running cluster (day 2): Namespace + OperatorGroup + Subscription,
# then waits for the CSV. Channel, namespace and install mode come from the catalog (PackageManifest).
#
# Usage: scripts/install-operator.sh <package> [options]
#   -c, --channel <name>      default: the package's default channel
#   -n, --namespace <ns>      default: suggested namespace of the CSV, else openshift-operators
#                             (AllNamespaces operators), else <package>
#   -s, --source <catalog>    default: redhat-operators
#   -a, --approval <mode>     Automatic (default) or Manual
#   --dry-run                 print the YAML that would be applied, change nothing
#   --no-wait                 do not wait for the CSV
# Needs oc logged in (KUBECONFIG). Examples:
#   scripts/install-operator.sh openshift-cert-manager-operator
#   scripts/install-operator.sh web-terminal --dry-run
#   scripts/install-operator.sh kubernetes-nmstate-operator -c stable -n openshift-nmstate
set -o pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"

PKG=""; CHANNEL=""; NS=""; SOURCE=redhat-operators; APPROVAL=Automatic; DRY=0; WAIT=1
while [ $# -gt 0 ]; do
  case "$1" in
    -c|--channel) CHANNEL=$2; shift ;;
    -n|--namespace) NS=$2; shift ;;
    -s|--source) SOURCE=$2; shift ;;
    -a|--approval) APPROVAL=$2; shift ;;
    --dry-run) DRY=1 ;;
    --no-wait) WAIT=0 ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    -*) die "unknown option $1" ;;
    *) PKG=$1 ;;
  esac
  shift
done
[ -n "$PKG" ] || { sed -n '2,17p' "$0"; exit 2; }
oc whoami >/dev/null 2>&1 || die "oc is not logged in (KUBECONFIG=${KUBECONFIG:-unset})"

# 1. What the catalog says about the package
# (just after a start of the cluster its catalog is still loading: wait for it, CATALOG_WAIT seconds at most)
package() {
  oc get packagemanifests -n openshift-marketplace -o json \
    | jq --arg p "$PKG" --arg s "$SOURCE" '.items[] | select(.metadata.name == $p and .status.catalogSource == $s)'
}
catalog_ready() {
  [ "$(oc get catalogsource "$SOURCE" -n openshift-marketplace -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null)" = READY ]
}
END=$((SECONDS + ${CATALOG_WAIT:-180})); PM=$(package) || PM=
while [ -z "$PM" ] && [ $SECONDS -lt $END ]; do
  # READY and still absent 20 s later: the package does not exist
  if catalog_ready; then sleep "${CATALOG_SETTLE:-20}"; PM=$(package) || PM=; break; fi
  log "catalog $SOURCE not ready yet: waiting"; sleep 5; PM=$(package) || PM=
done
[ -n "$PM" ] || die "package '$PKG' not found in catalog '$SOURCE' (oc get packagemanifests -n openshift-marketplace | grep -i <name>)"
SOURCE_NS=$(jq -r .status.catalogSourceNamespace <<<"$PM")
CHANNEL=${CHANNEL:-$(jq -r .status.defaultChannel <<<"$PM")}
CH=$(jq --arg c "$CHANNEL" '.status.channels[] | select(.name == $c)' <<<"$PM")
[ -n "$CH" ] || die "channel '$CHANNEL' not found. Channels: $(jq -r '[.status.channels[].name] | join(", ")' <<<"$PM")"
CSV=$(jq -r .currentCSV <<<"$CH")
ALLNS=$(jq -r '[.currentCSVDesc.installModes[]? | select(.type == "AllNamespaces" and .supported)] | length > 0' <<<"$CH")
OWNNS=$(jq -r '[.currentCSVDesc.installModes[]? | select(.type == "OwnNamespace" and .supported)] | length > 0' <<<"$CH")
SUGGESTED=$(jq -r '.currentCSVDesc.annotations["operatorframework.io/suggested-namespace"] // empty' <<<"$CH")

if [ -z "$NS" ]; then
  if [ -n "$SUGGESTED" ]; then NS=$SUGGESTED
  elif [ "$ALLNS" = true ]; then NS=openshift-operators
  else NS=$PKG
  fi
fi
log "Package $PKG: channel $CHANNEL, CSV $CSV, catalog $SOURCE, namespace $NS (AllNamespaces=$ALLNS, OwnNamespace=$OWNNS)"

# 2. OperatorGroup: one per namespace. openshift-operators already has the global one.
OG_YAML=""
EXISTING_OG=$(oc get operatorgroup -n "$NS" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
if [ -n "$EXISTING_OG" ]; then
  log "Reusing OperatorGroup $NS/$EXISTING_OG"
elif [ "$ALLNS" = true ]; then
  OG_YAML="---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: $PKG
  namespace: $NS
spec: {}"
elif [ "$OWNNS" = true ]; then
  OG_YAML="---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: $PKG
  namespace: $NS
spec:
  targetNamespaces:
  - $NS"
else
  die "$CSV supports neither AllNamespaces nor OwnNamespace: create the OperatorGroup by hand"
fi

# The Namespace is only created if it does not exist: never relabel an existing one (openshift-operators...)
NS_YAML=""
if ! oc get namespace "$NS" >/dev/null 2>&1; then
  NS_YAML="apiVersion: v1
kind: Namespace
metadata:
  name: $NS
  labels:
    openshift.io/cluster-monitoring: \"true\""
fi
YAML="$NS_YAML
$OG_YAML
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: $PKG
  namespace: $NS
spec:
  name: $PKG
  channel: $CHANNEL
  source: $SOURCE
  sourceNamespace: $SOURCE_NS
  installPlanApproval: $APPROVAL"

if [ $DRY = 1 ]; then echo "$YAML"; exit 0; fi
echo "$YAML" | oc apply -f - || die "oc apply failed"
[ $WAIT = 1 ] || exit 0
[ "$APPROVAL" = Manual ] && { log "Manual approval: oc get installplan -n $NS, then oc patch installplan <name> -n $NS --type merge -p '{\"spec\":{\"approved\":true}}'"; exit 0; }

csv_ok() {
  local c
  c=$(oc get subscriptions.operators.coreos.com "$PKG" -n "$NS" -o jsonpath='{.status.installedCSV}')
  [ -n "$c" ] && [ "$(oc get csv "$c" -n "$NS" -o jsonpath='{.status.phase}')" = Succeeded ]
}
wait_for 900 "CSV of $PKG Succeeded in $NS" csv_ok \
  || die "CSV not Succeeded: oc get subscription,installplan,csv -n $NS"
oc get csv -n "$NS" --no-headers | grep -i "${CSV%%.*}" | head -1
