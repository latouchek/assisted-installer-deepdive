#!/usr/bin/env bash
# Prepares the three projects of the OpenShift AI demo (README part 21) on a spoke, through the API: what holds a
# secret (S3 keys, the key of the LLM) is made here, so the recordings of the dashboard never show one. The
# workbenches are created in the dashboard afterwards.
#   data-exploration   bucket + S3 connection
#   llm-coding         Service remote-llm + connection remote-llm (type openai-compatible) with the key of the LLM
#   pipelines-demo     bucket + S3 connection + pipeline server; the workbench pipeline-lab may use the pipeline API
#
# Usage: ztp/demos/openshift-ai/prepare.sh [spoke]       default: spoke03
# Needs oc logged in to the hub (KUBECONFIG), the spoke with the profile sno-rhoai compliant, its credentials
# (scripts/spoke-credentials.sh) and the key of the LLM in /etc/ztp-lab/llm-api-key.
set -euo pipefail
SPOKE=${1:-spoke03}
HERE=$(cd "$(dirname "$0")" && pwd); ZTP=$(cd "$HERE/../.." && pwd)
KUBE=${CREDS_DIR:-/opt/assisted-installer-deepdive}/kube/config-$SPOKE
SPOKE_OC=(oc --kubeconfig "$KUBE")

"${SPOKE_OC[@]}" apply -f "$HERE/connection-type.yaml" >/dev/null && echo "connection type openai-compatible"
WORKBENCH=no PIPELINE_SERVER=no "$ZTP/scripts/rhoai-project.sh" "$SPOKE" data-exploration
WORKBENCH=no PIPELINE_SERVER=no "$ZTP/scripts/rhoai-project.sh" "$SPOKE" llm-coding
"${SPOKE_OC[@]}" -n llm-coding apply -f "$HERE/remote-llm-service.yaml" >/dev/null && echo "Service remote-llm in llm-coding"
CONNECTION=yes "$ZTP/scripts/llm-key-secret.sh" "$SPOKE" llm-coding
WORKBENCH=no "$ZTP/scripts/rhoai-project.sh" "$SPOKE" pipelines-demo
# The workbench pipeline-lab (created in the dashboard) runs as the service account of its name: let it use the
# pipeline API of the project, the role the pipeline server gives its users.
"${SPOKE_OC[@]}" -n pipelines-demo create rolebinding pipeline-lab-pipelines \
  --role=ds-pipeline-user-access-dspa --serviceaccount=pipelines-demo:pipeline-lab \
  --dry-run=client -o yaml | "${SPOKE_OC[@]}" apply -f - >/dev/null && echo "RoleBinding pipeline-lab-pipelines"
