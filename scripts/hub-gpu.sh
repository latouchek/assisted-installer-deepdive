#!/usr/bin/env bash
# GPU operators of a cluster whose VMs have a card (docs/16-gpu-passthrough.md, section 3). It finds out by itself which cards the nodes
# have (Node Feature Discovery), installs the operator of each maker that is there, and waits until each node with a card offers it.
#   NVIDIA (10de): GPU Operator, driver that RHCOS 10 accepts     -> nvidia.com/gpu
#   AMD    (1002): AMD GPU Operator, amdgpu driver of RHCOS       -> amd.com/gpu   (written 2026-12-28, not run with a card yet)
# Can be run again. About 10 min: start it with scripts/detached.sh.
#
# Usage: scripts/hub-gpu.sh            exit 0 = every card is offered, 1 = failed or not in time
#        scripts/hub-gpu.sh --check    read only: 0 = every card is offered, 1 = one is missing, 2 = no card known in the cluster
# Variables: KUBECONFIG (default kube/config-hub-cluster of this repository), TIMEOUT (seconds, 1500)
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
export KUBECONFIG=${KUBECONFIG:-$PWD/kube/config-hub-cluster}; TIMEOUT=${TIMEOUT:-1500}
log() { printf '%s %s\n' "$(date +%T)" "$*"; }
until_ok() { local what=$1 end=$((SECONDS + $2)); shift 2; until "$@" >/dev/null 2>&1; do [ $SECONDS -lt $end ] || { log "KO: $what: not in time"; exit 1; }; sleep 10; done; log "OK: $what"; }
declare -A RES=([10de]=nvidia.com/gpu [1002]=amd.com/gpu) NAME=([10de]=NVIDIA [1002]=AMD)
# "<maker> <node> <number offered>" for each node with a card of a known maker
cards() {
  oc --request-timeout=15s get nodes -o json | jq -r '.items[] | . as $n | [["10de","nvidia.com/gpu"],["1002","amd.com/gpu"]][]
    | select($n.metadata.labels["feature.node.kubernetes.io/pci-\(.[0]).present"] == "true" or (($n.status.allocatable[.[1]] // "0") | tonumber) > 0)
    | "\(.[0]) \($n.metadata.name) \($n.status.allocatable[.[1]] // 0)"'
}
seen() { [ -n "$(cards)" ]; }
offered() { local c; c=$(cards | grep "^$1 ") && ! grep -q ' 0$' <<<"$c"; }
all_offered() { local c; c=$(cards) && [ -n "$c" ] && ! grep -q ' 0$' <<<"$c"; }
show() { cards | while read -r v n q; do log "$n: ${NAME[$v]}, ${RES[$v]} $q"; done; }

oc --request-timeout=15s get nodes >/dev/null || { echo "the cluster does not answer with $KUBECONFIG" >&2; exit 1; }
if [ "${1:-}" = --check ]; then show; seen || { log "no card known (Node Feature Discovery not installed, or no card in the VM)"; exit 2; }; all_offered; exit; fi
[ $# = 0 ] || { sed -n '9,11p' "$0"; exit 2; }

oc get nodefeaturediscoveries.nfd.openshift.io -A -o name 2>/dev/null | grep -q . || {
  scripts/install-operator.sh nfd
  until_ok "NFD knows its resources" 180 oc get crd nodefeaturediscoveries.nfd.openshift.io
  oc apply -f manifests/gpu/nfd-instance.yaml; }
until_ok "a card in a VM (else docs/16-gpu-passthrough.md, section 2)" 300 seen
sleep 20      # the other nodes get their labels in the same minute
show; MAKERS=$(cards | cut -d' ' -f1 | sort -u)
for v in $MAKERS; do
  offered "$v" && { log "OK: ${NAME[$v]}: already offered"; continue; }
  case $v in
    10de)
      scripts/install-operator.sh gpu-operator-certified -s certified-operators
      until_ok "the NVIDIA operator knows its resources" 180 oc get crd clusterpolicies.nvidia.com
      oc apply -f manifests/gpu/clusterpolicy.yaml ;;
    1002)
      scripts/install-operator.sh kernel-module-management      # the operator of AMD watches its resources, even with the driver of RHCOS
      scripts/install-operator.sh amd-gpu-operator -s certified-operators
      until_ok "the AMD operator knows its resources" 180 oc get crd deviceconfigs.amd.com
      ns=$(oc get subscriptions.operators.coreos.com -A -o json | jq -r '.items[] | select(.spec.name == "amd-gpu-operator") | .metadata.namespace' | head -1)
      oc -n "$ns" apply -f manifests/gpu/amd-deviceconfig.yaml ;;
  esac
done
for v in $MAKERS; do until_ok "${NAME[$v]}: ${RES[$v]} on each node that has a card" "$TIMEOUT" offered "$v"; done
show
