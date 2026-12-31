#!/usr/bin/env bash
# The RAG application (ztp/README.md part 11) on a cluster that serves its own LLM, without hub: hci-cluster. Run it again after a change of the app or of
# the model. The model is found, not written: the first one Ready of gpu-models that answers, the largest first.
#
# Usage: ztp/hci/rag/run.sh [cluster]            install, index the guides, ask one question to each engine (default hci-cluster)
#        ztp/hci/rag/run.sh [cluster] --test     the questions only
#        ztp/hci/rag/run.sh [cluster] --relay    the model has a new address: the relay follows, then the questions
# Variables: MODEL (force a model of gpu-models), CREDS_DIR. The token goes through pipes: never in a file, an argument or the output.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/../../.."
C=${1:-hci-cluster}; MODE=${2:-}; NS=rag-demo
[ -z "$MODE" ] || [ "$MODE" = --test ] || [ "$MODE" = --relay ] || { sed -n '5,8p' "$0"; exit 2; }
export CREDS_DIR=${CREDS_DIR:-/opt/assisted-installer-deepdive}; export KUBECONFIG=$CREDS_DIR/kube/config-$C
log() { printf '%s %s\n' "$(date +%T)" "$*"; }; die() { log "KO: $*" >&2; exit 1; }
until_ok() { local what=$1 end=$((SECONDS + $2)); shift 2; until "$@" >/dev/null 2>&1; do [ $SECONDS -lt $end ] || die "$what: not in time (oc -n $NS get pods,events)"; sleep 10; done; log "OK: $what"; }
o() { oc -n $NS "$@"; }

if [ "$MODE" != --test ]; then
  # model of chat, Ready, largest memory asked first; published by Models-as-a-Service (LLMInferenceService) or not
  [ -n "${MODEL:-}" ] || MODEL=$(oc -n gpu-models get inferenceservice,llminferenceservice -o json | jq -r '[.items[] | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))]
    | sort_by(.spec.predictor.model.resources.limits.memory // .spec.template.containers[0].resources.limits.memory // "0" | sub("Gi$"; "") | tonumber? // 0) | last | .metadata.name // empty')
  [ -n "$MODEL" ] || die "no model Ready in gpu-models: scripts/hci-day2.sh models"
  if [ -n "$(oc -n gpu-models get llminferenceservice "$MODEL" -o name 2>/dev/null)" ]; then
    HOST=$MODEL-kserve-workload-svc.gpu-models.svc:8000; CA_MAP=openshift-service-ca.crt; CA_KEY=service-ca.crt      # directly: no key that expires (its AdminNetworkPolicy lets rag-demo in)
  else HOST=$(oc -n gpu-models get inferenceservice "$MODEL" -o jsonpath='{.status.url}'); HOST=${HOST#https://}; CA_MAP=kube-root-ca.crt; CA_KEY=ca.crt; fi
  [ -n "$HOST" ] || die "the model $MODEL has no address"
  log "1. project $NS, answers by $MODEL ($HOST)"
  R=$(oc kustomize --load-restrictor LoadRestrictionsNone ztp/hci/rag | sed "s|@MODEL@|$MODEL|g; s|@MODEL_HOST@|$HOST|g; s|@MODEL_TLS@|${HOST%:*}|g; s|@CA_MAP@|$CA_MAP|; s|@CA_KEY@|$CA_KEY|")
  oc apply --server-side --force-conflicts --field-manager=rag-demo -f - <<<"$R" | grep -v unchanged || true
  # label ogx.io/watch: the OGX server may read it
  oc -n gpu-models get secret model-clients-token -o jsonpath='{.data.token}' | base64 -d | o create secret generic remote-llm-key --from-file=OPENAI_API_KEY=/dev/stdin --dry-run=client -o yaml \
    | oc label --local -f - ogx.io/watch=true -o yaml | oc apply --server-side --force-conflicts --field-manager=rag-demo -f - >/dev/null
  if [ "$MODE" = --relay ]; then until_ok "relay to $MODEL" 300 o rollout status deploy/llm-relay --timeout=5s; else
  log "2. bucket, database, embedding model, images, pipeline server, OGX"
  until_ok "S3 connection" 600 o wait job/s3-connection --for=condition=Complete --timeout=5s
  until_ok "embedding model copied" 1200 o wait job/embedding-model-upload --for=condition=Complete --timeout=5s
  until_ok "database" 600 o rollout status deploy/rag-db --timeout=5s
  until_ok "embedding model served" 1200 o wait inferenceservice/embeddings --for=condition=Ready --timeout=5s
  until_ok "image of the pipelines" 900 o get istag rag-pipeline-base:latest
  until_ok "relay to $MODEL" 300 o rollout status deploy/llm-relay --timeout=5s
  until_ok "pipeline server" 900 o wait dspa/dspa --for=condition=Ready --timeout=5s
  until_ok "OGX server" 900 o wait ogxserver/rag-ogx --for=jsonpath='{.status.phase}'=Ready --timeout=5s
  until_ok "chat page" 900 o rollout status deploy/rag-chat --timeout=5s
  log "3. the guides of the lab, read from GitHub and indexed, once per engine"
  for p in rag-ingest rag-ingest-ogx; do ztp/scripts/rag-ingest.sh "$C" $p; done
  fi
fi
log "test: one question to each engine, through the chat page"
o exec -i deploy/rag-chat -- python3 - <<'PY'
import sys, time
from gradio_client import Client
c, bad = Client("http://localhost:7860", verbose=False), 0
for engine in ("OpenShift AI (OGX)", "Hand-made"):
    t = time.time(); a = c.predict("Which tool emulates the BMC of the machines of the lab?", engine, api_name="/chat"); s = time.time() - t
    ok = "sushy" in a.split("Sources")[0].lower(); bad += not ok
    print(f"{'OK' if ok else 'KO'}: {engine}, {s:.1f} s\n{a}\n")
sys.exit(bad)
PY
oc annotate namespace $NS lab/tested="$(date -Is)" --overwrite >/dev/null      # read by scripts/hci-next.sh
log "OK: open https://$(o get route rag-chat -o jsonpath='{.spec.host}') (no login: anyone on the network of the lab)"
