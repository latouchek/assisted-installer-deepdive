#!/usr/bin/env bash
# Runs an ingestion pipeline of the RAG demo on the pipeline server of the project rag-demo (README part 11):
# uploads workloads/rag-demo/pipelines/<pipeline>.yaml (a new version if the pipeline exists), starts a run in the
# experiment rag-demo, waits for it, and prints the state of each step. What the dashboard does with the buttons
# "Import pipeline" and "Create run", through the API of the pipeline server (Kubeflow Pipelines).
#
# Usage: scripts/rag-ingest.sh [spoke] [pipeline] [parameter=value ...]
#   spoke      default spoke03
#   pipeline   rag-ingest (default: chunks and vectors written by the pipeline into pgvector)
#              rag-ingest-ogx (files and vector store of the OGX server of OpenShift AI)
#              law-ingest (French codes, one document per article: docs/law-rag-api.md)
#   example    scripts/rag-ingest.sh spoke03 rag-ingest-ogx vector_store=lab-guides
# Needs the credentials of the spoke (scripts/spoke-credentials.sh) and podman (the kfp client runs in a container).
set -euo pipefail
SPOKE=${1:-spoke03}
PIPELINE=${2:-rag-ingest}
shift $(( $# > 2 ? 2 : $# ))
PACKAGE=$(echo "$PIPELINE" | tr - _).yaml
CREDS=${CREDS_DIR:-/opt/assisted-installer-deepdive}
KUBE=$CREDS/kube/config-$SPOKE
HERE=$(cd "$(dirname "$0")/.." && pwd)
[ -s "$KUBE" ] || { echo "no kubeconfig $KUBE: scripts/spoke-credentials.sh $SPOKE" >&2; exit 1; }
[ -s "$HERE/workloads/rag-demo/pipelines/$PACKAGE" ] || { echo "no pipeline workloads/rag-demo/pipelines/$PACKAGE" >&2; exit 1; }
# parameter=value; a value that is valid JSON (a list, a number) is passed decoded: 'codes=["code-civil"]'
ARGS=$(python3 -c '
import json, sys
def value(v):
    try:
        return json.loads(v)
    except ValueError:
        return v
print(json.dumps({k: value(v) for k, v in (a.split("=", 1) for a in sys.argv[1:])}))' "$@")

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT; chmod 700 "$WORK"
API=$(oc --kubeconfig "$KUBE" whoami --show-server)
oc login --kubeconfig "$WORK/user.kubeconfig" -u kubeadmin -p "$(cat "$CREDS/credentials/pwd-$SPOKE")" "$API" \
  --insecure-skip-tls-verify=true >/dev/null
TOKEN=$(oc --kubeconfig "$WORK/user.kubeconfig" whoami -t)
HOST=$(oc --kubeconfig "$KUBE" -n rag-demo get route ds-pipeline-dspa -o jsonpath='{.spec.host}')
echo "pipeline server: https://$HOST"

cat > "$WORK/run.py" <<'PY'
import datetime, os, sys, urllib3
import kfp
urllib3.disable_warnings()
client = kfp.Client(host="https://" + os.environ["DSP_HOST"], existing_token=os.environ["DSP_TOKEN"], verify_ssl=False)
import json
name, package = os.environ["PIPELINE"], "/pipelines/" + os.environ["PACKAGE"]
arguments = json.loads(os.environ["ARGS"])
found = client.list_pipelines(filter=json.dumps(
    {"predicates": [{"key": "name", "operation": "EQUALS", "stringValue": name}]}))
version = datetime.datetime.now().strftime("v%Y%m%d-%H%M%S")
if found.pipelines:
    pid = found.pipelines[0].pipeline_id
    client.upload_pipeline_version(package, pipeline_version_name=version, pipeline_id=pid)
    print(f"pipeline {name}: new version {version}")
else:
    pid = client.upload_pipeline(package, pipeline_name=name).pipeline_id
    print(f"pipeline {name}: uploaded")
exp = client.create_experiment("rag-demo")
run = client.create_run_from_pipeline_package(package, arguments=arguments, run_name=f"{name}-{version}",
                                              experiment_id=exp.experiment_id)
print(f"run {run.run_id} started")
done = client.wait_for_run_completion(run.run_id, timeout=3 * 3600)  # law-ingest: about an hour
print(f"run state: {done.state}")
for task in (done.run_details.task_details or []):
    if task.display_name and not task.display_name.startswith(("root", "executor")):
        print(f"  {task.display_name}: {task.state}")
sys.exit(0 if done.state == "SUCCEEDED" else 1)
PY

podman run --rm --network host -e DSP_HOST="$HOST" -e DSP_TOKEN="$TOKEN" \
  -e PIPELINE="$PIPELINE" -e PACKAGE="$PACKAGE" -e ARGS="$ARGS" \
  -v "$HERE/workloads/rag-demo/pipelines:/pipelines:ro,Z" -v "$WORK/run.py:/run.py:ro,Z" \
  --authfile "${PULL_SECRET_FILE:-/opt/assisted-installer-deepdive/pull-secret.json}" \
  registry.redhat.io/ubi9/python-312:latest \
  bash -c 'pip install --quiet --no-cache-dir "kfp==2.18.3" 2>/dev/null && python3 /run.py'
