#!/usr/bin/env bash
# qwen3-14b on both cards of hci-cluster: the RTX 5080 (qwen3-14b) and the Radeon (qwen3-14b-amd), one address, llm-d chooses the card of each request.
# The Radeon can hold one model: qwen3-4b stops, its keys and subscriptions are kept. The keys and limits of qwen3-14b do not change.
#
# Usage: ztp/hci/maas/two-cards.sh [cluster]           read only: which cards serve qwen3-14b, requests answered by each
#        ztp/hci/maas/two-cards.sh [cluster] --apply   ask first (qwen3-4b stops): 3 to 6 min, qwen3-14b goes on answering except if its own pod changes
#        ztp/hci/maas/two-cards.sh [cluster] --check   20 s, changes nothing live: does the scheduler accept its settings in qwen3-14b.yaml? A refusal stops it
#        ztp/hci/maas/two-cards.sh [cluster] --undo    ask first: the second copy goes away, qwen3-4b comes back
# Then the test: MODEL=qwen3-14b ztp/hci/maas/publish.sh [cluster] --test.   Variables: CREDS_DIR
set -euo pipefail
D=$(dirname "$(readlink -f "$0")"); C=hci-cluster; MODE=; for a; do case $a in --apply|--undo|--check) MODE=$a ;; -*) sed -n '5,9p' "$0"; exit 2 ;; *) C=$a ;; esac; done
CREDS=${CREDS_DIR:-/opt/assisted-installer-deepdive}; export KUBECONFIG=$CREDS/kube/config-$C; NS=gpu-models; IMG=vllm-rdna2:4569f24-r2
log() { printf '%s %s\n' "$(date +%T)" "$*"; }; die() { log "KO: $*" >&2; exit 1; }
wait_ok() { local end=$((SECONDS + $1)); shift; until "$@" >/dev/null 2>&1; do [ $SECONDS -lt $end ] || return 1; sleep 4; done; }
up() { oc -n $NS rollout status "deploy/$1-kserve" --timeout=3s; }
no_4b() { [ -z "$(oc -n $NS get pods -o name | grep /qwen3-4b-kserve || true)" ]; }
# one document of a file, by kind
doc() { python3 -c 'import re,sys; print(next(d for d in re.split(r"^---$", open(sys.argv[1]).read(), flags=re.M) if re.search("^kind: " + sys.argv[2] + "$", d, re.M)))' "$1" "$2" | sed "s/@BUCKET@/$BUCKET/"; }
# the same program as the live one, with the settings of the file, in a pod that nobody uses. With bad settings the live one would not start: the gateway
# then gives half of the requests to each card, and nothing says so
check() {
  local img w p=scheduler-check s; w=$(mktemp -d); s=0
  img=$(oc -n $NS get deploy qwen3-14b-kserve-router-scheduler -o jsonpath='{.spec.template.spec.containers[?(@.name=="main")].image}' 2>/dev/null || true)
  [ -n "$img" ] || img=$(oc -n redhat-ods-applications get llminferenceserviceconfig -o json | jq -r '[.items[]|select(.metadata.name|endswith("config-llm-scheduler"))|.spec.router.scheduler.template.containers[]|select(.name=="main")|.image][0]')
  doc "$D/qwen3-14b.yaml" LLMInferenceService | python3 -c 'import sys,yaml,json; print(json.dumps(yaml.safe_load(sys.stdin)["spec"]["router"]["scheduler"]["config"]["inline"]))' > "$w/c"
  oc -n $NS delete pod $p --ignore-not-found >/dev/null
  jq -n --arg i "$img" --rawfile c "$w/c" --arg ns $NS '{apiVersion:"v1",kind:"Pod",metadata:{name:"scheduler-check",namespace:$ns},spec:{restartPolicy:"Never",activeDeadlineSeconds:60,containers:[{name:"main",image:$i,
    command:["/app/epp","--pool-name","scheduler-check","--pool-namespace",$ns,"--secure-serving=false","--zap-encoder","json","--config-text",$c]}]}}' | oc apply -f - >/dev/null
  wait_ok 60 sh -c "oc -n $NS logs $p 2>/dev/null | grep -qE 'Instantiated all plugins|Failed to parse'" || s=1; sleep 3; oc -n $NS logs $p > "$w/log" 2>/dev/null || true
  oc -n $NS delete pod $p --ignore-not-found --wait=false >/dev/null
  grep -q 'Failed to parse' "$w/log" && { grep 'Failed to parse' "$w/log" | jq -r .error; s=1; }; rm -rf "$w"; return $s
}
show() {
  oc -n $NS get pods -l app.kubernetes.io/name=qwen3-14b,kserve.io/component=workload -o json | jq -r '.items[]|"\(.metadata.name) \(.spec.nodeName) \(any(.status.conditions[]?; .type=="Ready" and .status=="True"))"' | while read -r p n r; do
    a=$([ "$r" = true ] && oc -n $NS exec "$p" -c main -- python3 -c 'import ssl,urllib.request as u
print(int(sum(float(l.split()[-1]) for l in u.urlopen("https://localhost:8000/metrics",context=ssl._create_unverified_context(),timeout=5).read().decode().splitlines() if l.startswith("vllm:request_success_total"))))' </dev/null 2>/dev/null || echo "?"); echo "     $p on $n, ready: $r, requests answered since its start: $a"; done
  echo "     scheduler: $(oc -n $NS get deploy qwen3-14b-kserve-router-scheduler -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true) ready; qwen3-4b: $(oc -n $NS get llminferenceservice qwen3-4b -o jsonpath='{.spec.replicas}') replica"
}
[ -n "$MODE" ] || { show; exit; }
BUCKET=$(oc -n $NS get secret s3-shared -o jsonpath='{.data.AWS_S3_BUCKET}' | base64 -d)
if [ "$MODE" = --check ]; then check && log "OK: the scheduler accepts its settings" || die "the scheduler refuses its settings: correct qwen3-14b.yaml"; exit; fi
if [ "$MODE" = --undo ]; then
  oc -n $NS delete llminferenceservice qwen3-14b-amd --ignore-not-found --timeout=120s
  oc -n $NS patch llminferenceservice qwen3-4b --type merge -p '{"spec":{"replicas":1}}'; sleep 5; wait_ok 600 up qwen3-4b || die "qwen3-4b does not start: oc -n $NS describe pod"; log "OK: qwen3-4b is back"; show; exit
fi
oc -n $NS get istag $IMG >/dev/null 2>&1 || die "the image $IMG is not in the registry of the cluster"
oc get nodes -o json | jq -e '[.items[].status.allocatable["amd.com/gpu"]//"0"|tonumber]|add>0' >/dev/null || die "no AMD card offered by a node"
doc "$D/qwen3-14b.second-card.yaml" LLMInferenceService | oc apply --dry-run=server -f - >/dev/null || die "manifest refused, nothing changed"
check || die "the scheduler refuses its settings: nothing changed"
log "1. qwen3-4b stops"; oc -n $NS patch llminferenceservice qwen3-4b --type merge -p '{"spec":{"replicas":0}}'; wait_ok 120 no_4b || die "its pod does not stop"
log "2. the rule of the network, then the copy on the Radeon"; doc "$D/qwen3-14b.yaml" AdminNetworkPolicy | oc apply -f -; doc "$D/qwen3-14b.second-card.yaml" LLMInferenceService | oc apply -f -
sleep 5; wait_ok 600 up qwen3-14b-amd || { oc -n $NS logs deploy/qwen3-14b-amd-kserve --all-containers --tail=15 | cut -c1-300; die "the copy does not start; the first card still answers. Way back: $0 $C --undo"; }
log "3. the scheduler of llm-d"; doc "$D/qwen3-14b.yaml" LLMInferenceService | oc apply -f -
# the former scheduler takes 60 s to stop; meanwhile the gateway goes on, half of the requests to each card
sched() { [ "$(oc -n $NS get deploy qwen3-14b-kserve-router-scheduler -o json | jq -r '(.metadata.generation==.status.observedGeneration) and .status.readyReplicas==1 and (.spec.template.spec.containers[0].args|join(" ")|contains("fast-card-first"))')" = true ]; }
wait_ok 240 sched || die "the scheduler does not start: oc -n $NS logs deploy/qwen3-14b-kserve-router-scheduler. The model answers, but half of the requests go to the slow card"
wait_ok 300 up qwen3-14b && wait_ok 300 oc -n $NS wait llminferenceservice/qwen3-14b --for=condition=Ready --timeout=3s || die "qwen3-14b is not Ready: oc -n $NS get llminferenceservice qwen3-14b -o yaml"
log "OK: two cards"; show
