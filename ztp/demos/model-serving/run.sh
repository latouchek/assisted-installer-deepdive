#!/usr/bin/env bash
# Demo "any model, any source" (README part 23): a model of Hugging Face that is not in the catalog of OpenShift AI,
# checked, brought into the platform and served from three sources (hf://, s3://, oci://) by one runtime.
#
#   1. the project model-serving: bucket and S3 connection, vLLM CPU runtime, pipeline server, images (kustomize)
#   2. the pipeline serve-any-model (pipeline/serve_any_model.yaml): uploaded, run, followed step by step
#   3. the three endpoints called from outside the cluster, through their Routes (OpenAI API)
#   4. where to look in the dashboard
#
# Usage: demos/model-serving/run.sh [spoke] [--pause] [parameter=value ...]
#   spoke       default spoke03; hci-cluster: scripts/hci-day2.sh serving
#   --pause     wait for Enter before each step (live demo)
#   parameters  of the pipeline: model_id (default HuggingFaceTB/SmolLM2-360M-Instruct), revision (main), name
#               (from the model id), question, max_size_gb (4), omp_bind (nobind on several nodes)
#   example     demos/model-serving/run.sh spoke03 --pause model_id=Qwen/Qwen3-0.6B
# Needs the credentials of the spoke (scripts/spoke-credentials.sh), podman (the kfp client runs in a container),
# the profile sno-rhoai compliant (DSC Ready, ODF for the bucket, internal registry), about 4 free CPUs and 12 GiB.
# FREE=yes: deletes the three deployments at the end, once they have answered (the copy, the image, the runs stay). By hand: oc -n model-serving delete inferenceservice -l app.kubernetes.io/part-of=model-serving-demo
set -euo pipefail
SPOKE=spoke03
PAUSE=no
PARAMS=()
for a in "$@"; do
  case $a in
    --pause) PAUSE=yes ;;
    *=*) PARAMS+=("$a") ;;
    *) SPOKE=$a ;;
  esac
done
HERE=$(cd "$(dirname "$0")" && pwd)
CREDS=${CREDS_DIR:-/opt/assisted-installer-deepdive}
KUBE=$CREDS/kube/config-$SPOKE
NS=model-serving
[ -s "$KUBE" ] || { echo "no kubeconfig $KUBE (a spoke: scripts/spoke-credentials.sh $SPOKE)" >&2; exit 1; }
export KUBECONFIG=$KUBE
ARGS=$(python3 -c '
import json, sys
print(json.dumps({k: v for k, v in (a.split("=", 1) for a in sys.argv[1:])}))' "${PARAMS[@]}")
QUESTION=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("question", "In two sentences, what is Kubernetes?"))' "$ARGS")

step() {
  echo; echo "=== $*"
  if [ "$PAUSE" = yes ]; then read -rp "    [Enter] " _; fi
}

step "1. Project $NS: bucket, S3 connection, vLLM CPU runtime, pipeline server, images"
S3_ROUTE=$(oc -n openshift-storage get route s3 -o jsonpath='{.spec.host}')    # object store of the pipeline server
oc kustomize "$HERE" | sed "s/S3_ROUTE_HOST/$S3_ROUTE/" | oc apply --server-side --force-conflicts -f -
# The model registry (policy sno-rhoai-model-registry): the pipeline registers what it serves, if there is one
REGISTRY=""
if oc -n rhoai-model-registries get modelregistry model-registry >/dev/null 2>&1; then
  oc apply --server-side --force-conflicts -f "$HERE/registry-access.yaml"
  REGISTRY=https://$(oc -n rhoai-model-registries get route -l app=model-registry -o jsonpath='{.items[0].spec.host}')
fi
oc -n $NS wait job/s3-connection --for=condition=complete --timeout=10m
echo "waiting for the image model-pipeline-base (OpenShift Builds)"
until oc -n $NS get istag model-pipeline-base:latest >/dev/null 2>&1; do
  phase=$(oc -n $NS get builds -l buildconfig=model-pipeline-base -o jsonpath='{.items[-1:].status.phase}' 2>/dev/null)
  case $phase in Failed|Error|Cancelled) echo "build $phase: oc -n $NS logs bc/model-pipeline-base" >&2; exit 1 ;; esac
  sleep 10
done
oc -n $NS wait dspa/dspa --for=condition=Ready --timeout=15m
oc -n $NS get servingruntime,dspa,istag

# The registry found above, unless the command line gives registry_url
if [ -n "$REGISTRY" ] && ! printf '%s\n' "${PARAMS[@]}" | grep -q '^registry_url='; then
  ARGS=$(python3 -c 'import json,sys; a=json.loads(sys.argv[1]); a["registry_url"]=sys.argv[2]; print(json.dumps(a))' "$ARGS" "$REGISTRY")
fi
# The pipeline gives each deployment its own cores, numbered for one large node; on several nodes, of several sizes: no binding
if [ "$(oc get nodes -o name | wc -l)" -gt 1 ] && ! printf '%s\n' "${PARAMS[@]}" | grep -q '^omp_bind='; then
  ARGS=$(python3 -c 'import json,sys; a=json.loads(sys.argv[1]); a["omp_bind"]="nobind"; print(json.dumps(a))' "$ARGS")
fi
step "2. Pipeline serve-any-model ($ARGS)"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT; chmod 700 "$WORK"
API=$(oc whoami --show-server)
oc login --kubeconfig "$WORK/user.kubeconfig" -u kubeadmin -p "$(cat "$CREDS/credentials/pwd-$SPOKE")" "$API" \
  --insecure-skip-tls-verify=true >/dev/null
TOKEN=$(oc --kubeconfig "$WORK/user.kubeconfig" whoami -t)
HOST=$(oc -n $NS get route ds-pipeline-dspa -o jsonpath='{.spec.host}')
echo "pipeline server: https://$HOST"
cat > "$WORK/run.py" <<'PY'
import datetime, json, os, sys, time, urllib3
import kfp
urllib3.disable_warnings()
client = kfp.Client(host="https://" + os.environ["DSP_HOST"], existing_token=os.environ["DSP_TOKEN"], verify_ssl=False)
name, package = "serve-any-model", "/pipeline/serve_any_model.yaml"
found = client.list_pipelines(filter=json.dumps(
    {"predicates": [{"key": "name", "operation": "EQUALS", "stringValue": name}]}))
version = datetime.datetime.now().strftime("v%Y%m%d-%H%M%S")
if found.pipelines:
    client.upload_pipeline_version(package, pipeline_version_name=version, pipeline_id=found.pipelines[0].pipeline_id)
    print(f"pipeline {name}: new version {version}")
else:
    client.upload_pipeline(package, pipeline_name=name)
    print(f"pipeline {name}: uploaded")
exp = client.create_experiment("model-serving")
run = client.create_run_from_pipeline_package(package, arguments=json.loads(os.environ["ARGS"]),
                                              run_name=f"{name}-{version}", experiment_id=exp.experiment_id)
print(f"run {run.run_id} started: Develop & train > Pipelines > Runs, project model-serving", flush=True)
seen = {}
while True:
    r = client.get_run(run.run_id)
    for t in (r.run_details.task_details or []) if r.run_details else []:
        if t.display_name and not t.display_name.startswith(("root", "executor", "serve-any-model")) \
                and not t.display_name.endswith("-driver") and seen.get(t.display_name) != t.state:
            seen[t.display_name] = t.state
            print(f"  {datetime.datetime.now():%H:%M:%S}  {t.display_name:<18} {t.state}", flush=True)
    if r.state in ("SUCCEEDED", "FAILED", "CANCELED", "SKIPPED"):
        break
    time.sleep(10)
print(f"run state: {r.state}")
sys.exit(0 if r.state == "SUCCEEDED" else 1)
PY
podman run --rm --network host -e DSP_HOST="$HOST" -e DSP_TOKEN="$TOKEN" -e ARGS="$ARGS" \
  -v "$HERE/pipeline:/pipeline:ro,Z" -v "$WORK/run.py:/run.py:ro,Z" \
  registry.access.redhat.com/ubi9/python-312:latest \
  bash -c 'pip install --quiet --no-cache-dir "kfp==2.18.3" 2>/dev/null && python3 /run.py'

step "3. The three endpoints, from outside the cluster (OpenAI API through the Routes)"
oc -n $NS get inferenceservice -l app.kubernetes.io/part-of=model-serving-demo \
  -o custom-columns='NAME:.metadata.name,SOURCE:.metadata.labels.model-serving\.lab/source,READY:.status.conditions[?(@.type=="Ready")].status,URL:.status.url'
for isvc in $(oc -n $NS get inferenceservice -l app.kubernetes.io/part-of=model-serving-demo -o name); do
  name=${isvc#*/}
  url=$(oc -n $NS get "$isvc" -o jsonpath='{.status.url}')
  echo; echo "--- $name  $url"
  echo "\$ curl $url/v1/models"
  curl -sk --max-time 30 "$url/v1/models" | jq -c '[.data[] | {id, max_model_len, root}]'
  if oc -n $NS get "$isvc" -o jsonpath='{.metadata.annotations.opendatahub\.io/genai-use-case}' | grep -q '^embeddings'; then
    echo "\$ curl $url/v1/embeddings -d '{\"model\": \"$name\", \"input\": ...}'"
    body=$(jq -n --arg m "$name" --arg q "$QUESTION" '{model: $m, input: $q}')
    curl -sk --max-time 120 "$url/v1/embeddings" -H 'Content-Type: application/json' -d "$body" \
      -w '\n%{time_total}\n' | { read -r json; read -r t
        echo "$json" | jq -r --arg t "$t" '"(\($t) s) a vector of \(.data[0].embedding | length) dimensions"'; }
    continue
  fi
  echo "\$ curl $url/v1/chat/completions -d '{\"model\": \"$name\", \"messages\": [...]}'"
  body=$(jq -n --arg m "$name" --arg q "$QUESTION" \
    '{model: $m, messages: [{role: "user", content: $q}], max_tokens: 128, temperature: 0}')
  curl -sk --max-time 300 "$url/v1/chat/completions" -H 'Content-Type: application/json' -d "$body" \
    -w '\n%{time_total}\n' | { read -r json; read -r t
      echo "$json" | jq -r --arg t "$t" '"(\($t) s, \(.usage.completion_tokens) tokens) " + .choices[0].message.content'; }
done

oc annotate namespace $NS lab/tested="$(date -Is)" --overwrite >/dev/null      # all of it passed: read by scripts/hci-next.sh
if [ "${FREE:-no}" = yes ]; then
  oc -n $NS delete inferenceservice -l app.kubernetes.io/part-of=model-serving-demo
  echo "deployments deleted, their CPU is free: run this script without FREE=yes to keep them"
fi
step "4. In the dashboard: https://rh-ai.apps.$SPOKE.lab.test"
cat <<EOF
  Develop & train > Pipelines > Runs, project $NS   the graph of the run, the model card (inspect-model), the copy
                                                     (copy-to-s3), the image (package-oci), the comparison (compare)
  Projects > $NS > Deployments                       the three deployments, same runtime, three sources
  Gen AI studio > AI asset endpoints > Playground    chat with any of the three
  Builds > ImageStreams > modelcar (OpenShift console, https://console-openshift-console.apps.$SPOKE.lab.test)
                                                     the model as an image, tagged <name>-<revision>
EOF
