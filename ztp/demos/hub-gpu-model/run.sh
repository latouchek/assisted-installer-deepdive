#!/usr/bin/env bash
# README part 24: a model served by OpenShift AI on the GPU of the hub, used by the OpenShift AI of a spoke.
#
# Usage: demos/hub-gpu-model/run.sh [spoke]          default spoke03
#        demos/hub-gpu-model/run.sh [spoke] --stop   delete the project hub-gpu-model of the spoke (the hub keeps serving)
#
# 1. hub:   oc apply -k hub/ (project gpu-models, runtime vLLM CUDA, GPU hardware profile, InferenceService qwen3-4b
#           behind a token, ServiceAccount spoke-clients and its token), wait until the model is Ready
# 2. spoke: write spoke/hub-ingress-ca.crt (the CA of the Routes of the hub, public), the project hub-gpu-model
# 3. spoke: connection hub-qwen3-4b (type openai-compatible): the token of the hub goes from the API of the hub to the
#           API of the spoke through a pipe, never in a file, an argument or the output; then oc apply -k spoke/
#           (TLS relay, workbench, notebook)
# 4. test:  from the workbench, through the relay: the models, a question
# Needs OpenShift AI on the hub (ztp/hub/openshift-ai-operator.yaml, ztp/hub/openshift-ai.yaml), the GPU Operator on the
# hub (deepdive docs/16-gpu-passthrough.md) and OpenShift AI on the spoke (profile sno-rhoai).
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
SPOKE=${1:-spoke03}
CREDS=${CREDS_DIR:-/opt/assisted-installer-deepdive}
HUB="oc --kubeconfig $CREDS/kube/config-hub-cluster"
SP="oc --kubeconfig $CREDS/kube/config-$SPOKE"
NS=hub-gpu-model
log() { echo "$(date +%T) $*"; }

if [ "${2:-}" = --stop ]; then
  $SP delete namespace "$NS" --ignore-not-found
  exit 0
fi

log "1. hub: model qwen3-4b in gpu-models"
$HUB apply -f hub/project.yaml >/dev/null
$HUB apply -k hub/ | grep -v unchanged || true
for i in $(seq 1 90); do
  [ "$($HUB -n gpu-models get inferenceservice qwen3-4b -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ] && break
  sleep 10
done
$HUB -n gpu-models get inferenceservice qwen3-4b

log "2. $SPOKE: project $NS"
$HUB -n openshift-config-managed get configmap default-ingress-cert -o jsonpath='{.data.ca-bundle\.crt}' > spoke/hub-ingress-ca.crt
$SP apply -f spoke/project.yaml >/dev/null

log "3. $SPOKE: connection hub-qwen3-4b (token of the ServiceAccount spoke-clients of the hub)"
# Before the workbench: a webhook of OpenShift AI refuses a Notebook whose connection Secret does not exist yet
# Server-side apply of a generated manifest: no last-applied-configuration annotation keeps the token in clear text
$HUB -n gpu-models get secret spoke-clients-token -o jsonpath='{.data.token}' | base64 -d \
  | $SP -n "$NS" create secret generic hub-qwen3-4b --from-file=OPENAI_API_KEY=/dev/stdin \
      --from-literal=OPENAI_BASE_URL="http://hub-qwen3-4b.$NS.svc.cluster.local:8080/v1" \
      --from-literal=OPENAI_MODEL=qwen3-4b --dry-run=client -o yaml \
  | $SP label --local -f - opendatahub.io/dashboard=true -o yaml \
  | $SP annotate --local -f - opendatahub.io/connection-type-ref=openai-compatible \
      openshift.io/display-name="Qwen3 4B on the GPU of the hub" \
      openshift.io/description="qwen3-4b served by OpenShift AI on the hub, through the relay of the project" -o yaml \
  | $SP apply --server-side --force-conflicts --field-manager=hub-gpu-model -f - >/dev/null
$SP apply -k spoke/ | grep -v unchanged || true
# The workbench reads the connection at startup: restart it when the token changed
$SP -n "$NS" rollout status deployment/hub-qwen3-4b-relay --timeout=180s
for i in $(seq 1 60); do
  [ "$($SP -n "$NS" get pod workbench-0 -o jsonpath='{.status.containerStatuses[?(@.name=="workbench")].ready}' 2>/dev/null)" = true ] && break
  sleep 5
done

log "4. test from the workbench of $SPOKE, through the relay"
$SP -n "$NS" exec -i workbench-0 -c workbench -- python3 - <<'PYTEST'
import json, os, time, urllib.request
base, key, model = os.environ["OPENAI_BASE_URL"], os.environ["OPENAI_API_KEY"], os.environ["OPENAI_MODEL"]
h = {"Authorization": "Bearer " + key, "Content-Type": "application/json"}
models = json.load(urllib.request.urlopen(urllib.request.Request(base + "/models", headers=h)))
print("models:", [m["id"] for m in models["data"]])
body = {"model": model, "temperature": 0, "max_tokens": 60,
        "messages": [{"role": "user", "content": "In one sentence, where are you running?"}]}
t = time.time()
r = json.load(urllib.request.urlopen(urllib.request.Request(base + "/chat/completions", json.dumps(body).encode(), h)))
dt = time.time() - t
print("answer:", r["choices"][0]["message"]["content"])
print(f"{r['usage']['completion_tokens']} tokens in {dt:.2f} s")
assert r["choices"][0]["message"]["content"], "empty answer"
PYTEST
log "workbench: https://rh-ai.apps.$SPOKE.lab.test, project $NS, notebook hub-gpu-model/hub-gpu-model.ipynb"
