#!/usr/bin/env bash
# OpenShift AI on the hub (README part 24, Step 79): the operator, then the dashboard and KServe. Can be run again.
# The CSV is Succeeded a few seconds before the webhooks of the operator answer ("no endpoints available for service
# rhods-operator-service"): a server-side dry run tells when the configuration is really accepted.
#
# Usage: scripts/hub-openshift-ai.sh          exit 0 ready, 1 not ready in time (TIMEOUT, seconds for each wait, 900)
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
CREDS=${CREDS_DIR:-/opt/assisted-installer-deepdive}; TIMEOUT=${TIMEOUT:-900}; EVERY=${EVERY:-10}
hub() { oc --kubeconfig "$CREDS/kube/config-hub-cluster" "$@"; }
log() { echo "$(date +%T) $*"; }
until_ok() {   # until_ok <what> <command...>
  local what=$1 end=$((SECONDS + TIMEOUT)); shift
  log "waiting: $what"
  until "$@" >/dev/null 2>&1; do
    [ $SECONDS -lt $end ] || { log "NOT READY after ${TIMEOUT}s: $what. Last answer:"; "$@" 2>&1 | tail -5; exit 1; }
    sleep "$EVERY"
  done
}
csv() { hub -n redhat-ods-operator get csv -o json | jq -e 'any(.items[]; (.metadata.name | startswith("rhods-operator.")) and .status.phase == "Succeeded")'; }
accepted() { hub apply --dry-run=server -f hub/openshift-ai.yaml; }
ready() { [ "$(hub get datasciencecluster default-dsc -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }

hub apply -f hub/openshift-ai-operator.yaml
until_ok "operator installed" csv
until_ok "configuration accepted by the webhooks of the operator" accepted
hub apply -f hub/openshift-ai.yaml
until_ok "DataScienceCluster default-dsc Ready" ready
# The file has no CA (it changes with spoke03): put it back. Without spoke03 yet, build-next.sh asks for it later
if [ -s "$CREDS/kube/config-spoke03" ]; then KUBE_DIR=$CREDS/kube scripts/shared-s3-ca.sh || log "CA of the shared S3 not applied: scripts/shared-s3-ca.sh, once spoke03 answers"; fi
log "OpenShift AI is ready on the hub; next: demos/hub-gpu-model/run.sh spoke03"
