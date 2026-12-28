#!/usr/bin/env bash
# GPU of the hub, once the VM has it (docs/16-gpu-passthrough.md, section 3): Node Feature Discovery, NVIDIA GPU Operator with the
# driver that RHCOS 10 accepts, then waits for the GPU on the node. Can be run again. About 10 min: start it with scripts/detached.sh.
#
# Usage: scripts/hub-gpu.sh        exit 0 = the node offers a GPU, 1 = failed or not in time
# Variables: KUBECONFIG (default kube/config-hub-cluster of this repository), TIMEOUT (seconds, 1500)
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
export KUBECONFIG=${KUBECONFIG:-$PWD/kube/config-hub-cluster}; TIMEOUT=${TIMEOUT:-1500}
log() { printf '%s %s\n' "$(date +%T)" "$*"; }
until_ok() { local what=$1 end=$((SECONDS + $2)); shift 2; until "$@" >/dev/null 2>&1; do [ $SECONDS -lt $end ] || { log "KO: $what: not in time"; exit 1; }; sleep 10; done; log "OK: $what"; }
gpus() { [ "$(oc get nodes -o jsonpath='{.items[0].status.allocatable.nvidia\.com/gpu}')" -ge 1 ]; }
oc --request-timeout=15s get nodes >/dev/null || { echo "the hub does not answer with $KUBECONFIG" >&2; exit 1; }
gpus 2>/dev/null && { log "OK: the node already offers a GPU"; exit 0; }
scripts/install-operator.sh nfd
scripts/install-operator.sh gpu-operator-certified -s certified-operators
until_ok "NFD knows its resources" 180 oc get crd nodefeaturediscoveries.nfd.openshift.io
oc apply -f manifests/gpu/nfd-instance.yaml
pci() { [ -n "$(oc get nodes -l feature.node.kubernetes.io/pci-10de.present=true -o name)" ]; }
until_ok "an NVIDIA card in the VM (else docs/16-gpu-passthrough.md, section 2)" 300 pci
until_ok "the GPU operator knows its resources" 180 oc get crd clusterpolicies.nvidia.com
oc apply -f manifests/gpu/clusterpolicy.yaml
until_ok "GPU offered by the node (pods: oc -n nvidia-gpu-operator get pods)" "$TIMEOUT" gpus
