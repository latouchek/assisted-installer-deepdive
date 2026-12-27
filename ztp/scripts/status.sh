#!/usr/bin/env bash
# Shows where a spoke cluster stands, layer by layer, from Git to compliance. Read only.
#
# Usage: scripts/status.sh [cluster]        default: spoke01
# Hub: KUBECONFIG when it is set, otherwise KUBE_DIR/config-hub-cluster (/opt/assisted-installer-deepdive/kube)
set -uo pipefail
export KUBECONFIG=${KUBECONFIG:-${KUBE_DIR:-/opt/assisted-installer-deepdive/kube}/config-hub-cluster}
C=${1:-spoke01}
h() { printf '\n== %s\n' "$*"; }

h "Argo CD Applications (Git -> hub)"
oc -n openshift-gitops get applications.argoproj.io clusters policies \
  -o custom-columns=APP:.metadata.name,REVISION:.spec.source.targetRevision,SYNC:.status.sync.status,HEALTH:.status.health.status 2>&1

h "ClusterInstance $C (SiteConfig operator)"
oc -n "$C" get clusterinstance "$C" -o json 2>/dev/null \
  | jq -r '.status.conditions[]? | "\(.type)=\(.status) \(.reason // "") \(.message // "" | .[0:110])"' \
  || echo "no ClusterInstance $C"

h "BareMetalHost (metal3 -> Redfish BMC)"
oc -n "$C" get baremetalhost -o custom-columns=HOST:.metadata.name,STATE:.status.provisioning.state,POWER:.status.poweredOn,ONLINE:.spec.online,ERROR:.status.errorMessage 2>&1

h "Agent (discovery ISO booted, host registered)"
oc -n "$C" get agent -o custom-columns=HOST:.spec.hostname,APPROVED:.spec.approved,STATE:.status.debugInfo.state,INFO:.status.debugInfo.stateInfo 2>&1

h "AgentClusterInstall (installation)"
oc -n "$C" get agentclusterinstall "$C" -o json 2>/dev/null \
  | jq -r '"state: \(.status.debugInfo.state) - \(.status.debugInfo.stateInfo // "")", (.status.conditions[]? | select(.type=="Completed" or .type=="Failed" or .type=="RequirementsMet") | "  \(.type)=\(.status) \(.message // "" | .[0:100])")' \
  || echo "no AgentClusterInstall yet"

h "ManagedCluster (ACM)"
oc get managedcluster "$C" -o json 2>/dev/null \
  | jq -r '"available: \([.status.conditions[]? | select(.type=="ManagedClusterConditionAvailable") | .status][0] // "?")  labels: \(.metadata.labels | with_entries(select(.key|test("^(sites|ztp-profile|ztp-done|ztp-running|openshiftVersion)$"))) | to_entries | map("\(.key)=\(.value)") | join(" "))"' \
  || echo "no ManagedCluster yet"

h "TALM ClusterGroupUpgrade (policies applied wave by wave)"
oc -n ztp-install get clustergroupupgrade "$C" -o json 2>/dev/null \
  | jq -r '"\(.status.conditions[]? | select(.type=="Succeeded" or .type=="Progressing") | "\(.type)=\(.status) \(.message // "" | .[0:100])")"' \
  || echo "no ClusterGroupUpgrade for $C (created by TALM once the cluster is Available)"

h "Policies on $C"
oc get policies -n "$C" -o custom-columns=POLICY:.metadata.name,REMEDIATION:.spec.remediationAction,COMPLIANCE:.status.compliant 2>&1
