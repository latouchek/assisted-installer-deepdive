#!/usr/bin/env bash
# README part 24, Steps 84-85: a chat on a spoke that diagnoses the OpenShift platform of the hub and of its managed
# clusters (through ACM), with the model served by OpenShift AI on the GPU of the hub, and a live panel of that GPU.
#
# Usage: demos/hub-troubleshooter/run.sh [spoke]          default spoke03
#        demos/hub-troubleshooter/run.sh [spoke] --stop   delete the namespace hub-troubleshooter of the spoke
#
# 1. hub:   hub/access.yaml: ServiceAccount troubleshooter, read-only ClusterRole (no Secret, no ConfigMap), its token,
#           cluster-monitoring-view (GPU panel); for each managed cluster, hub/spoke-access.yaml (Step 85): a
#           ManagedServiceAccount, a ManifestWork with read-only RBAC on the cluster, the right to read that one token
# 2. spoke: app/hub-api-ca.crt (the CA of the API of the hub, public), the namespace, the secrets: the two tokens go from
#           the API of the hub to the API of the spoke through pipes, never in a file, an argument or the output
# 3. spoke: the app (oc kustomize app/, with the oauth-proxy image of the spoke), then a test from its pod
# Needs the model of the hub and the relay of the spoke: demos/hub-gpu-model/run.sh <spoke> first.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
SPOKE=${1:-spoke03}
CREDS=${CREDS_DIR:-/opt/assisted-installer-deepdive}
HUB="oc --kubeconfig $CREDS/kube/config-hub-cluster"
SP="oc --kubeconfig $CREDS/kube/config-$SPOKE"
NS=hub-troubleshooter
log() { echo "$(date +%T) $*"; }
# Server-side apply of a generated manifest: no last-applied-configuration annotation keeps a token in clear text
ssa() { $SP apply --server-side --force-conflicts --field-manager=hub-troubleshooter -f - >/dev/null; }

if [ "${2:-}" = --stop ]; then
  $SP delete namespace "$NS" --ignore-not-found
  exit 0
fi
$SP -n hub-gpu-model get service hub-qwen3-4b >/dev/null 2>&1 \
  || { echo "no relay hub-qwen3-4b on $SPOKE: run demos/hub-gpu-model/run.sh $SPOKE first" >&2; exit 1; }

log "1. hub: read-only access (hub-troubleshooter-access/troubleshooter), metrics, and each managed cluster through ACM"
$HUB apply -f hub/access.yaml | grep -v unchanged || true
# Each managed cluster but the hub: ManagedServiceAccount, read-only RBAC by ManifestWork, the token readable by the app
for c in $($HUB get managedcluster -l 'local-cluster!=true' -o jsonpath='{.items[*].metadata.name}'); do
  sed "s/@CLUSTER@/$c/g" hub/spoke-access.yaml | $HUB apply -f - | grep -v unchanged || true
  for i in $(seq 1 24); do
    $HUB -n "$c" get secret hub-troubleshooter >/dev/null 2>&1 \
      && [ "$($HUB -n "$c" get manifestwork hub-troubleshooter-read -o jsonpath='{.status.conditions[?(@.type=="Applied")].status}')" = True ] && break
    sleep 5
  done
  log "   $c: token $($HUB -n "$c" get secret hub-troubleshooter -o name 2>/dev/null || echo MISSING), read-only RBAC applied"
done

log "2. $SPOKE: namespace $NS and its secrets"
$HUB config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > app/hub-api-ca.crt
$SP apply -f app/namespace.yaml >/dev/null
$HUB -n hub-troubleshooter-access get secret troubleshooter-token -o jsonpath='{.data.token}' | base64 -d \
  | $SP -n "$NS" create secret generic hub-api-reader --from-file=token=/dev/stdin --dry-run=client -o yaml | ssa
$HUB -n gpu-models get secret spoke-clients-token -o jsonpath='{.data.token}' | base64 -d \
  | $SP -n "$NS" create secret generic hub-qwen3-4b --from-file=OPENAI_API_KEY=/dev/stdin \
      --from-literal=OPENAI_BASE_URL=http://hub-qwen3-4b.hub-gpu-model.svc.cluster.local:8080/v1 \
      --from-literal=OPENAI_MODEL=qwen3-4b --dry-run=client -o yaml | ssa
if ! $SP -n "$NS" get secret hub-troubleshooter-cookie >/dev/null 2>&1; then   # random, kept across runs
  openssl rand -base64 24 | tr -d '\n' \
    | $SP -n "$NS" create secret generic hub-troubleshooter-cookie --from-file=session_secret=/dev/stdin --dry-run=client -o yaml | ssa
fi

log "3. $SPOKE: the app"
IMG=$($SP -n openshift get imagestream oauth-proxy -o jsonpath='{.status.tags[?(@.tag=="v4.4")].items[0].dockerImageReference}')
[ -n "$IMG" ] || { echo "no image in the ImageStream openshift/oauth-proxy:v4.4 of $SPOKE" >&2; exit 1; }
$SP kustomize app/ | sed "s|OAUTH_PROXY_IMAGE|$IMG|" | $SP apply -f - | grep -v unchanged || true
$SP -n "$NS" rollout status deployment/hub-troubleshooter --timeout=300s

log "4. test from the pod: the API of the hub and the model"
$SP -n "$NS" exec deploy/hub-troubleshooter -c app -- python3 -c '
import json, urllib.request
h = json.load(urllib.request.urlopen("http://localhost:8088/healthz", timeout=30))
print("hub API:", h["api"]["ok"], h["api"]["detail"]); print("model:  ", h["llm"]["ok"], h["llm"]["detail"])
assert h["api"]["ok"] and h["llm"]["ok"], "not ready"'
URL=https://$($SP -n "$NS" get route hub-troubleshooter -o jsonpath='{.spec.host}')
log "open $URL (OpenShift login of $SPOKE; users who may get the Services of $NS)"
