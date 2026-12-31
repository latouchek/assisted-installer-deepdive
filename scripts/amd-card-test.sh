#!/usr/bin/env bash
# What can an AMD card of the cluster run? (docs/19-card-swap.md). In a project of its own, amd-card-test, removed at the end. The card must be free.
#   1. vLLM of Red Hat (ROCm): the chips it was built for, the chip of the card, one calculation. 11 GB, 7 min the first time
#   2. llama.cpp (Vulkan, image of its project, ghcr.io): qwen3-14b, 9 GB from Hugging Face, an answer and its speed. 2 to 3 min
#
# Usage: scripts/amd-card-test.sh [vllm|llama]     both by default. Start it with scripts/detached.sh
# Exit code: 0 = vLLM computes on this card, 3 = llama.cpp only, 1 = neither, or not tested
# Variables: KUBECONFIG (default: the one of hci-cluster), LLAMA_MODEL (Qwen/Qwen3-14B-GGUF:Q4_K_M)
set -euo pipefail
export KUBECONFIG=${KUBECONFIG:-/opt/assisted-installer-deepdive/kube/config-hci-cluster}
WHAT=${1:-both}; case $WHAT in both|vllm|llama) ;; *) sed -n '6,8p' "$0"; exit 2 ;; esac
NS=amd-card-test; MODEL=${LLAMA_MODEL:-Qwen/Qwen3-14B-GGUF:Q4_K_M}
LLAMA=ghcr.io/ggml-org/llama.cpp@sha256:980b9747963bf9cfbd58845e547f09974cd201a19369505d880b33144d2877be    # server-vulkan, 2026-12-29
log() { printf '%s %s\n' "$(date +%T)" "$*"; }; die() { log "KO: $*" >&2; exit 1; }
[ "$(oc get nodes -o json | jq '[.items[].status.allocatable["amd.com/gpu"] // "0" | tonumber] | add')" -gt 0 ] || die "no node offers amd.com/gpu: scripts/hub-gpu.sh"
oc get ns $NS >/dev/null 2>&1 && die "the project $NS exists: another test runs, or look at it, then oc delete namespace $NS"
used=$(oc get pods -A -o json | jq -r --arg n $NS '[.items[] | select(.status.phase == "Running" and any(.spec.containers[]; .resources.limits["amd.com/gpu"] != null)) | "\(.metadata.namespace)/\(.metadata.name)"] | join(" ")')
[ -z "$used" ] || die "the card is used by $used"
# an image of 28 GB, a model of 9 GB: under 15 % free Kubernetes closes the node to new pods, then evicts (seen on 2026-12-29)
node=$(oc get nodes -o json | jq -r '[.items[] | select((.status.allocatable["amd.com/gpu"] // "0" | tonumber) > 0) | .metadata.name][0]')
left=$(oc get --raw "/api/v1/nodes/$node/proxy/stats/summary" | jq '(.node.fs.availableBytes - .node.fs.capacityBytes * 0.15) / 1e9 | floor')
[ "$left" -ge 45 ] || die "$node can only take $left GB more before Kubernetes closes it, the test needs 45"
trap 'oc delete namespace $NS --wait=false >/dev/null 2>&1' EXIT
oc create namespace $NS >/dev/null; for _ in $(seq 20); do oc get ns $NS -o yaml | grep sa.scc.uid-range >/dev/null && break; sleep 1; done
pod() {  # pod <name> <image> <command and args, JSON> <readiness, JSON>
  oc -n $NS apply -f - >/dev/null <<Y
apiVersion: v1
kind: Pod
metadata: {name: $1}
spec:
  restartPolicy: Never
  securityContext: {runAsNonRoot: true, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: t
      image: $2
      command: $3
      env: [{name: HOME, value: /tmp}, {name: LLAMA_CACHE, value: /tmp/m}]
      readinessProbe: $4
      resources: {requests: {cpu: "1", memory: 4Gi, amd.com/gpu: "1"}, limits: {memory: 16Gi, amd.com/gpu: "1"}}
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
Y
  oc -n $NS wait pod/$1 --for=condition=Ready --timeout=1500s >/dev/null || { oc -n $NS get events --sort-by=.lastTimestamp | tail -3; oc -n $NS logs $1 --tail=5 || true; return 1; }
}
vllm=no llama=no
if [ $WHAT != llama ]; then
  img=$(oc -n redhat-ods-applications get template vllm-rocm-runtime-template -o json | jq -r '.objects[0].spec.containers[0].image'); log "1. vLLM of Red Hat for AMD: $img"
  pod vllm "$img" '[sleep, "3600"]' '{exec: {command: ["true"]}}' || die "its pod does not start"
  out=$(oc -n $NS exec vllm -- python -c '
import torch
c = torch.cuda.get_device_properties(0); print("card:", c.name, c.gcnArchName, round(c.total_memory / 2**30), "GiB"); print("built for:", *torch.cuda.get_arch_list())
try: a = torch.rand(2000, 2000, device="cuda"); (a @ a).sum().item(); print("computes: yes")
except Exception as e: print("computes: no,", str(e).splitlines()[0])' 2>/dev/null) || true
  sed 's/^/      /' <<<"$out"; if grep -q 'computes: yes' <<<"$out"; then vllm=yes; log "OK: vLLM runs on this card"; else log "vLLM does not run on this card"; fi
  oc -n $NS delete pod vllm --grace-period=2 >/dev/null
fi
if [ $WHAT != vllm ]; then
  log "2. llama.cpp: $MODEL"
  pod llama "$LLAMA" "[/app/llama-server, -hf, '$MODEL', -ngl, '99', -c, '16384', --host, 0.0.0.0, --port, '8080', --jinja]" '{httpGet: {path: /health, port: 8080}, periodSeconds: 5}' || die "llama.cpp does not start"
  r=$(oc -n $NS exec llama -- curl -s -m 120 localhost:8080/v1/chat/completions -H 'Content-Type: application/json' -d '{"max_tokens":400,"temperature":0,"chat_template_kwargs":{"enable_thinking":false},"messages":[{"role":"user","content":"Write a long story about a data center"}]}')
  s=$(jq '.timings.predicted_per_second // 0 | floor' <<<"$r"); echo "      $s tokens per second for one user"
  # a processor gives less than 10 with this model: over 20, the card works
  if [ "$s" -ge 20 ]; then llama=yes; log "OK: llama.cpp runs on this card"; else log "llama.cpp does not use the card"; fi
fi
[ $vllm = yes ] && exit 0; [ $llama = yes ] && exit 3; exit 1
