#!/usr/bin/env bash
# README part 25: a model on the GPU of a spoke, stored on the shared S3 of the lab.
#
# Usage: demos/spoke-gpu-model/run.sh [spoke]          default spoke04
# 1. project gpu-models and its bucket on the shared S3 (scripts/shared-s3.sh)
# 2. copy of the model from Hugging Face to the bucket (Job, ~10 GB the first time)
# 3. runtime, hardware profile, InferenceService; wait until Ready
# 4. test through the Route with the token of the ServiceAccount model-clients (never printed)
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
SPOKE=${1:-spoke04}
KUBE_DIR=${KUBE_DIR:-/opt/assisted-installer-deepdive/kube}
SP="oc --kubeconfig $KUBE_DIR/config-$SPOKE -n gpu-models"
log() { echo "$(date +%T) $*"; }

log "1. project and bucket"
$SP apply -f project.yaml
../../scripts/shared-s3.sh "$SPOKE" gpu-models
for _ in $(seq 1 30); do $SP get configmap odh-trusted-ca-bundle >/dev/null 2>&1 && break; sleep 2; done

log "2. copy of the model to the bucket"
$SP delete job copy-qwen3-14b-to-s3 --ignore-not-found
$SP apply -f copy-to-s3.yaml
for _ in $(seq 1 360); do
  s=$($SP get job copy-qwen3-14b-to-s3 -o jsonpath='{.status.conditions[?(@.status=="True")].type}')
  case "$s" in *Complete*) break ;; *Failed*) $SP logs job/copy-qwen3-14b-to-s3 --tail=20; exit 1 ;; esac
  sleep 5
done
$SP wait job/copy-qwen3-14b-to-s3 --for=condition=Complete --timeout=5s
$SP logs job/copy-qwen3-14b-to-s3 | tail -20

log "3. model"
$SP apply -k .
$SP wait inferenceservice/qwen3-14b --for=condition=Ready --timeout=1200s

log "4. test"
URL=$($SP get inferenceservice qwen3-14b -o jsonpath='{.status.url}')
$SP get secret model-clients-token -o jsonpath='{.data.token}' | base64 -d | sed 's/^/Authorization: Bearer /' \
  | curl -sk -m 120 -H @- -H 'Content-Type: application/json' "$URL/v1/chat/completions" -d '{"model": "qwen3-14b",
    "messages": [{"role": "user", "content": "In one sentence: what is PCI passthrough?"}], "max_tokens": 200,
    "chat_template_kwargs": {"enable_thinking": false}}' \
  | jq '{answer: .choices[0].message.content, usage}'
echo "without a token: HTTP $(curl -sk -o /dev/null -w '%{http_code}' "$URL/v1/models")"
log "done: $URL"
