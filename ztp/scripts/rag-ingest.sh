#!/usr/bin/env bash
# Runs the ingestion pipeline of the RAG demo on the pipeline server of the project rag-demo (README part 10):
# uploads workloads/rag-demo/pipelines/rag_ingest.yaml (a new version if the pipeline exists), starts a run in the
# experiment rag-demo, waits for it, and prints the state of each step. What the dashboard does with the buttons
# "Import pipeline" and "Create run", through the API of the pipeline server (Kubeflow Pipelines).
#
# Usage: scripts/rag-ingest.sh [spoke]          default: spoke03
# Needs the credentials of the spoke (scripts/spoke-credentials.sh) and podman (the kfp client runs in a container).
set -euo pipefail
SPOKE=${1:-spoke03}
CREDS=${CREDS_DIR:-/opt/assisted-installer-deepdive}
KUBE=$CREDS/kube/config-$SPOKE
HERE=$(cd "$(dirname "$0")/.." && pwd)
[ -s "$KUBE" ] || { echo "no kubeconfig $KUBE: scripts/spoke-credentials.sh $SPOKE" >&2; exit 1; }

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
package = "/pipelines/rag_ingest.yaml"
found = client.list_pipelines(filter='{"predicates":[{"key":"name","operation":"EQUALS","stringValue":"rag-ingest"}]}')
version = datetime.datetime.now().strftime("v%Y%m%d-%H%M%S")
if found.pipelines:
    pid = found.pipelines[0].pipeline_id
    client.upload_pipeline_version(package, pipeline_version_name=version, pipeline_id=pid)
    print(f"pipeline rag-ingest: new version {version}")
else:
    pid = client.upload_pipeline(package, pipeline_name="rag-ingest",
                                 description="Documentation of the lab -> chunks -> embeddings -> pgvector").pipeline_id
    print("pipeline rag-ingest: uploaded")
exp = client.create_experiment("rag-demo")
run = client.create_run_from_pipeline_package(package, arguments={}, run_name=f"rag-ingest-{version}",
                                              experiment_id=exp.experiment_id)
print(f"run {run.run_id} started")
done = client.wait_for_run_completion(run.run_id, timeout=3600)
print(f"run state: {done.state}")
for task in (done.run_details.task_details or []):
    if task.display_name and not task.display_name.startswith(("root", "executor")):
        print(f"  {task.display_name}: {task.state}")
sys.exit(0 if done.state == "SUCCEEDED" else 1)
PY

podman run --rm --network host -e DSP_HOST="$HOST" -e DSP_TOKEN="$TOKEN" \
  -v "$HERE/workloads/rag-demo/pipelines:/pipelines:ro,Z" -v "$WORK/run.py:/run.py:ro,Z" \
  --authfile "${PULL_SECRET_FILE:-/opt/assisted-installer-deepdive/pull-secret.json}" \
  registry.redhat.io/ubi9/python-312:latest \
  bash -c 'pip install --quiet --no-cache-dir "kfp==2.18.3" 2>/dev/null && python3 /run.py'
