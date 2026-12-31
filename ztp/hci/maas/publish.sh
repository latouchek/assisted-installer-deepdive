#!/usr/bin/env bash
# A model of gpu-models behind Models-as-a-Service (docs/18-compact-three-hosts.md): it changes format (InferenceService -> LLMInferenceService), then gets
# two subscriptions, small and large. 2 to 5 min without this model (one card, one model); the other one is not touched. Its users follow: the
# troubleshooter and the chat on the guides (ztp/hci/rag) take the new address.
#
# Usage: [MODEL=qwen3-14b] ztp/hci/maas/publish.sh [cluster]          publish, test. If the new format does not start, the former one comes back by itself
#        [MODEL=qwen3-14b] ztp/hci/maas/publish.sh [cluster] --test   the test only: two keys, limits, refusals, the direct way closed, speed
#        [MODEL=qwen3-14b] ztp/hci/maas/publish.sh [cluster] --keys   two keys of 30 days in a Secret of maas-clients. Never printed
#        [MODEL=qwen3-14b] ztp/hci/maas/publish.sh [cluster] --undo   back to the former format. The keys of this model are lost for ever, for every user
#        [MODEL=qwen3-14b] ztp/hci/maas/publish.sh [cluster] --fits   read only: is there a card for this model? 0 = yes, 1 = no
# MODEL: qwen3-4b (default) or qwen3-14b, one file each here
# Variables: CREDS_DIR
set -euo pipefail
D=$(dirname "$(readlink -f "$0")"); cd "$D/../../.."
C=${1:-hci-cluster}; MODE=${2:-}; M=${MODEL:-qwen3-4b}; NS=gpu-models
case $MODE in ""|--test|--keys|--undo|--fits) ;; *) sed -n '6,11p' "$0"; exit 2 ;; esac
[ -f "$D/$M.yaml" ] && [[ $M =~ ^qwen3-(4b|14b)$ ]] || { echo "unknown model: $M" >&2; exit 2; }
# tokens of one request of the test, Secret of the keys
case $M in qwen3-4b) TOK=250; KEYS=maas-keys ;; *) TOK=500; KEYS=maas-keys-$M ;; esac
CREDS=${CREDS_DIR:-/opt/assisted-installer-deepdive}; export KUBECONFIG=$CREDS/kube/config-$C
W=$(mktemp -d); umask 077; trap 'rm -rf "$W"' EXIT
log() { printf '%s %s\n' "$(date +%T)" "$*"; }; die() { log "KO: $*" >&2; exit 1; }
wait_ok() { local end=$((SECONDS + $1)); shift; until "$@" >/dev/null 2>&1; do [ $SECONDS -lt $end ] || return 1; sleep 5; done; }
until_ok() { local what=$1; shift; wait_ok "$@" || die "$what: not in time"; log "OK: $what"; }
ready() { [ "$(oc -n $NS get "$1" $M -o json 2>/dev/null | jq -r '.status.conditions[]? | select(.type == "Ready") | .status')" = True ]; }
published() { [ "$(oc -n $NS get maasmodelref $M -o jsonpath='{.status.phase}' 2>/dev/null)" = Ready ]; }
no_pod() { [ -z "$(oc -n $NS get pods -o name | grep "/$M-" || true)" ]; }
URL=https://maas.$(oc --request-timeout=15s get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}') || die "$C does not answer"
oc -n openshift-config-managed get configmap default-ingress-cert -o jsonpath='{.data.ca-bundle\.crt}' > "$W/ca"
ADMIN=$(awk '{print $1; exit}' "$CREDS/credentials/lab-admin" 2>/dev/null || true); ADMIN=${ADMIN:-kubeadmin}

# <model>.amd.yaml: the same service for an AMD card. It takes the place of the first document of <model>.yaml when only that card is there
manifest() { { if [ "$F" = "$D/$M.yaml" ]; then cat "$F"; else cat "$F"; sed -n '/^---$/,$p' "$D/$M.yaml"; fi; } | sed "s/@ADMIN@/$ADMIN/; s/@BUCKET@/$BUCKET/"; }
BUCKET=$(oc -n $NS get secret s3-shared -o jsonpath='{.data.AWS_S3_BUCKET}' | base64 -d)
# a node that offers the card the file asks for: its maker (nvidia.com/gpu...) and its memory. Without it the pod waits, then the way back deletes the keys
fits_file() {   # <file>
  local r k op v; r=$(grep -oE '[a-z]+\.com/gpu: ' "$1" | head -1 | tr -d ': ')
  read -r k op v <<<"$(sed -nE 's/.*\{key: ([a-z.]+\/gpu[a-z.-]*), operator: (Lt|Gt), values: \["([0-9]+)"\]\}.*/\1 \2 \3/p' "$1" | head -1)"
  oc get nodes -o json | jq -e --arg r "$r" --arg k "${k:-}" --arg op "${op:-}" --arg v "${v:-0}" 'any(.items[]; ((.status.allocatable[$r] // "0") | tonumber) > 0
    and ($k == "" or ((.metadata.labels[$k] // "") as $m | $m != "" and (if $op == "Lt" then ($m | tonumber) < ($v | tonumber) else ($m | tonumber) > ($v | tonumber) end))))' >/dev/null
}
F=$D/$M.yaml
fits() { local f; for f in "$D/$M.yaml" "$D/$M.amd.yaml"; do [ -f "$f" ] && fits_file "$f" && { F=$f; return 0; }; done; return 1; }

s3_secret() {   # the keys of s3-shared, with the annotations that KServe reads
  oc -n $NS get secret s3-shared -o json | jq '(.data.AWS_S3_ENDPOINT | @base64d) as $e | {apiVersion: "v1", kind: "Secret", type: "Opaque", metadata: {name: "models-s3", namespace: .metadata.namespace, annotations: {
    "serving.kserve.io/s3-endpoint": ($e | sub("^https?://"; "")), "serving.kserve.io/s3-usehttps": (if ($e | startswith("https")) then "1" else "0" end), "serving.kserve.io/s3-verifyssl": "1",
    "serving.kserve.io/s3-region": (.data.AWS_DEFAULT_REGION | @base64d), "serving.kserve.io/s3-usevirtualbucket": "false"}}, data: (.data | {AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY})}' | oc apply -f - >/dev/null
}
former() {      # the InferenceService of ztp/hci/models, alone
  oc kustomize --load-restrictor LoadRestrictionsNone ztp/hci/models | python3 -c '
import re, sys
print("\n---\n".join(d for d in re.split(r"^---$", sys.stdin.read(), flags=re.M) if re.search(r"^kind: InferenceService$", d, re.M) and re.search(r"^  name: " + sys.argv[1] + "$", d, re.M)))' "$M" | oc apply -f -
}
undo() {
  oc -n models-as-a-service delete maassubscription/$M-small maassubscription/$M-large maasauthpolicy/$M --ignore-not-found --timeout=60s
  oc -n $NS delete maasmodelref/$M llminferenceservice/$M --ignore-not-found --timeout=120s; oc delete adminnetworkpolicy/$M-only-by-the-gateway --ignore-not-found
  wait_ok 180 no_pod || true; former; wait_ok 900 ready inferenceservice
}
follow() {      # the address of the model has changed: its users take the new one
  if [[ $(oc -n rag-demo get deploy llm-relay -o jsonpath='{.spec.template.metadata.annotations.rag-demo/model-host}' 2>/dev/null) == $M-* ]]; then
    CREDS_DIR=$CREDS MODEL=$M ztp/hci/rag/run.sh "$C" --relay > "$W/rag" 2>&1 && log "OK: the chat on the guides uses the new address" || { tail -15 "$W/rag"; die "the chat on the guides does not follow: MODEL=$M ztp/hci/rag/run.sh $C --relay"; }
  fi
  oc -n hub-troubleshooter get deploy hub-troubleshooter >/dev/null 2>&1 || return 0
  local ro=; oc -n hub-troubleshooter get secret hub-api-actions >/dev/null 2>&1 || ro=--read-only
  CREDS_ROOT=$CREDS ztp/demos/hub-troubleshooter/run-single.sh "$C" $ro > "$W/ts" 2>&1 && log "OK: the troubleshooter uses the new address" || { tail -5 "$W/ts"; die "the troubleshooter does not follow: ztp/demos/hub-troubleshooter/run-single.sh $C"; }
}
req() { curl -s -m 60 --cacert "$W/ca" -o "${OUT:-$W/out}" -w '%{http_code}' ${2:+-H "@$2"} ${3:+-H 'Content-Type: application/json' -d "$3"} ${4:-} "$URL$1" || true; }
login() { oc create namespace maas-clients --dry-run=client -o yaml | oc apply -f - >/dev/null; oc -n maas-clients create sa tester --dry-run=client -o yaml | oc apply -f - >/dev/null
  { printf 'Authorization: Bearer '; oc -n maas-clients create token tester --duration=1h; } > "$W/user"; }
key() {         # key <small|large> <name> <duration>: the key in $W/key-<size>, its id in $W/id-<size>
  local code; for _ in $(seq 24); do code=$(req /maas-api/v1/api-keys "$W/user" "{\"name\":\"$2\",\"subscription\":\"$M-$1\",\"expiresIn\":\"$3\"}"); case $code in 20?) break ;; esac; sleep 5; done
  case $code in 20?) ;; *) die "no key for $M-$1: HTTP $code $(head -c 200 "$W/out")" ;; esac
  jq -r .id "$W/out" > "$W/id-$1"; jq -j .key "$W/out" > "$W/raw-$1"; { printf 'Authorization: Bearer '; cat "$W/raw-$1"; } > "$W/key-$1"
}
revoke() { req "/maas-api/v1/api-keys/$1" "$W/user" "" "-XDELETE" >/dev/null; }
test_it() {
  local bad=0 n ok ko k model; login; key small publish-test 1h; key large publish-test 1h
  t() { if [ "$2" = "$3" ]; then echo "  OK  $1: $2"; else echo "  KO  $1: $2, expected $3 ($(head -c 200 "$W/out"))"; bad=1; fi; }
  model() { req /v1/models "$W/key-large" >/dev/null; jq -er --arg m "$M" '.data[] | select(.id | endswith("/" + $m)) | .id' "$W/out"; }
  until_ok "$M is in the list" 180 model; model=$(model)
  body() { jq -nc --arg m "$model" --arg q "$1" --argjson n "$2" '{model: $m, max_tokens: $n, temperature: 0, chat_template_kwargs: {enable_thinking: false}, messages: [{role: "user", content: $q}]}'; }
  answers() { [ "$(req /v1/chat/completions "$W/key-large" "$(body 'Say hello' 10)")" = 200 ]; }; until_ok "it answers with a key" 240 answers
  t "a true answer (capital of France)" "$(req /v1/chat/completions "$W/key-large" "$(body 'Capital of France? One word.' 10)" >/dev/null; jq -r '.choices[0].message.content' "$W/out" | tr -d ' .')" Paris
  t "without a key" "$(req /v1/chat/completions "" "$(body Hi 5)")" 401
  echo 'Authorization: Bearer sk-oai-wrong' > "$W/wrong"; t "with a wrong key" "$(req /v1/chat/completions "$W/wrong" "$(body Hi 5)")" 403
  jq -c '. + {tools: [{type: "function", function: {name: "get_pods", description: "List the pods of a project", parameters: {type: "object", properties: {namespace: {type: "string"}}, required: ["namespace"]}}}]}' <<<"$(body 'List the pods of the project demo' 80)" > "$W/tools"
  req /v1/chat/completions "$W/key-large" "$(cat "$W/tools")" >/dev/null; t "calls a tool" "$(jq -r '.choices[0].message.tool_calls[0].function.name' "$W/out")" get_pods
  # the limit is counted for the user, whatever the key: a test less than a minute ago has used it
  fresh() { [ "$(req /v1/chat/completions "$W/key-small" "$(body Hi 5)")" = 200 ]; }; until_ok "a new minute for the small limit" 80 fresh
  for k in small large; do
    # small: one after the other, the tokens are counted after each answer. large: together, to be quick
    : > "$W/codes"; one() { local W2=$W/req-$1; mkdir -p "$W2"; echo "$(OUT=$W2/out req /v1/chat/completions "$W/key-$k" "$(body "Write $1 sentences about Kubernetes, then a long story" $TOK)")" >> "$W/codes"; }
    for n in $(seq 8); do if [ $k = small ]; then one $n; else one $n & fi; done; wait
    ok=$(grep -c 200 "$W/codes" || true); ko=$(grep -c 429 "$W/codes" || true)
    echo "      key $k: $ok answered, $ko refused (429) of 8 requests of about $TOK tokens"
    [ $((ok + ko)) = 8 ] || { echo "  KO  neither answered nor refused: HTTP $(grep -vE '200|429' "$W/codes" | xargs) (000 = no answer in 60 s)"; bad=1; }
    if [ $k = small ]; then [ $ok -gt 0 ] && [ $ko -gt 0 ] || bad=1; else [ $ok = 8 ] || bad=1; fi
  done; [ $bad = 0 ] && echo "  OK  each limit is respected"
  # the same limit when the answer is streamed: vLLM with --enable-force-include-usage sends a running total and the gateway kept the first one, the question alone
  until_ok "a new minute, streamed" 80 fresh; ok=0; ko=0; : > "$W/stream"
  for n in $(seq 8); do case $(OUT=$W/stream req /v1/chat/completions "$W/key-small" "$(body "Write $n sentences about Linux, then a long story" $TOK | jq -c '. + {stream: true}')") in 200) ok=$((ok + 1)) ;; 429) ko=$((ko + 1)) ;; esac; done
  echo "      key small, streamed: $ok answered, $ko refused (429) of 8"; [ $ok -gt 0 ] && [ $ko -gt 0 ] && echo "  OK  streamed answers are counted" || { echo "  KO  streamed answers are not counted"; bad=1; }
  # many at once: the gateway of OpenShift AI lets 8 through unless run.sh has raised it, the others get HTTP 500
  body Hi 1 > "$W/hi"; seq 100 | xargs -P 32 -I{} curl -s -m 60 --cacert "$W/ca" -o /dev/null -w '%{http_code}\n' -H "@$W/key-large" -H 'Content-Type: application/json' -d "@$W/hi" "$URL/v1/chat/completions" > "$W/codes" || true
  t "100 requests, 32 at the same time" "$(sort "$W/codes" | uniq -c | awk '{printf "%s%s x%s", s, $2, $1; s=", "}')" "200 x100"
  n=$(oc -n $NS get svc -o json | jq -r --arg m "$M" '[.items[] | select((.metadata.name | startswith($m)) and any(.spec.ports[]; .port == 8000)) | .metadata.name][0]')
  # from a project that is not in the rule: must not connect
  oc -n maas-clients delete pod direct --ignore-not-found >/dev/null
  oc -n maas-clients run direct --restart=Never --image="$(oc -n openshift get istag cli:latest -o jsonpath='{.image.dockerImageReference}')" --command -- sh -c "curl -sk -m 8 -o /dev/null -w '%{http_code}' https://$n.$NS.svc:8000/v1/models; echo" >/dev/null 2>&1
  finished() { oc -n maas-clients get pod direct -o jsonpath='{.status.phase}' | grep -qE 'Succeeded|Failed'; }; wait_ok 90 finished || true
  t "directly, around the gateway" "$(oc -n maas-clients logs direct 2>/dev/null | tail -1)" 000; oc -n maas-clients delete pod direct --ignore-not-found --wait=false >/dev/null
  s=$(date +%s%N); req /v1/chat/completions "$W/key-large" "$(body 'Write a long story about a data center' 400)" >/dev/null; e=$(date +%s%N)
  echo "      speed: $(jq --argjson ns $((e - s)) '.usage.completion_tokens / ($ns / 1e9) | floor' "$W/out") tokens per second for one user"
  revoke "$(cat "$W/id-small")"; revoke "$(cat "$W/id-large")"; [ $bad = 0 ] || die "the test failed"; log "OK: $M tested, test keys revoked"
}

[ "$MODE" != --fits ] || { fits && { log "OK: a node has the card of $M ($(basename "$F"))"; exit; } || { log "KO: no node has the card that $M asks for (another card in its host? docs/19-card-swap.md)"; exit 1; }; }
case $MODE in
  --test) test_it; exit ;;
  --undo) undo || die "the former model does not start: oc -n $NS describe pod"; log "OK: $M is back in its former format. Its keys are deleted: after a new publication, everyone makes a new one (--keys for the two of the tests)"; follow; exit ;;
  --keys)
    login; for k in small large; do key $k "$k" 30d; done
    oc -n maas-clients create secret generic $KEYS --from-file=small="$W/raw-small" --from-file=large="$W/raw-large" --dry-run=client -o yaml | oc apply -f - >/dev/null
    log "OK: two keys, 30 days. Read one: oc -n maas-clients extract secret/$KEYS --to=- --keys=small"; exit ;;
esac

CREDS_DIR=$CREDS "$D/run.sh" "$C" --check || die "Models-as-a-Service is not healthy: scripts/hci-day2.sh maas"
[ "$M" != qwen3-4b ] || [ -z "$(oc -n $NS get llminferenceservice qwen3-14b-amd -o name 2>/dev/null)" ] || die "the Radeon serves the second copy of qwen3-14b: nothing changed. To have qwen3-4b back: ztp/hci/maas/two-cards.sh $C --undo (ask)"
fits || die "no node has the card that $M asks for: nothing changed, its keys are kept. Another card in the host? docs/19-card-swap.md"
oc label namespace $NS maas.opendatahub.io/gateway-access=true --overwrite >/dev/null; s3_secret
NEW=; if [ -z "$(oc -n $NS get llminferenceservice $M -o name 2>/dev/null)" ]; then NEW=1
  manifest | oc apply --dry-run=server -f - >/dev/null || die "the manifest is refused: nothing changed"
  log "1. the former $M stops: one card, one model"; oc -n $NS delete inferenceservice $M --ignore-not-found --timeout=120s; wait_ok 180 no_pod || die "its pod does not stop"
fi
log "2. $M in the new format"; manifest | oc apply -f -
# its pod too: KServe says Ready for a moment before the pod exists
loaded() { oc -n $NS rollout status deploy/$M-kserve --timeout=5s; }
if ! wait_ok 900 loaded || ! wait_ok 180 ready llminferenceservice || ! wait_ok 180 published; then
  oc -n $NS get pods | grep "$M" || true; oc -n $NS logs deploy/$M-kserve --all-containers --tail=15 2>&1 | cut -c1-300 || true
  # already published before this run: its keys exist, and the way back would delete them
  [ -n "$NEW" ] || die "$M does not start. Nothing is deleted, its keys are kept: correct $(basename "$F"), then run this again"
  log "the new format does not start: the former model comes back"; undo && { follow; die "$M not published, the former model answers again"; } || die "$M does not start in any format: oc -n $NS describe pod"
fi
log "OK: $M is loaded and published"; follow
test_it
