#!/usr/bin/env bash
# README part 24, Steps 84-85: a chat on a spoke that diagnoses the OpenShift platform of the hub and of its managed
# clusters (through ACM), with the model served by OpenShift AI on the GPU of the hub, and a live panel of that GPU.
#
# Usage: demos/hub-troubleshooter/run.sh [spoke]          default spoke03
#        demos/hub-troubleshooter/run.sh [spoke] --read-only   the same without the actions (removes their access)
#        demos/hub-troubleshooter/run.sh [spoke] --stop   delete the namespace hub-troubleshooter of the spoke
#
# 1. hub:   hub/access.yaml: ServiceAccount troubleshooter, read-only ClusterRole (no Secret, no ConfigMap), its token,
#           cluster-monitoring-view (GPU panel); for each managed cluster, hub/spoke-access.yaml (Step 85): a
#           ManagedServiceAccount, a ManifestWork with read-only RBAC on the cluster, the right to read that one token
#           hub/actions.yaml and hub/spoke-actions.yaml (Step 87): the same with a second identity for the actions that the
#           operator approves in the page (delete a pod that comes back, refresh an Application), narrowed by admission policies
# 2. spoke: app/hub-api-ca.crt (the CA of the API of the hub, public), the namespace, the secrets: the tokens go from
#           the API of the hub to the API of the spoke through pipes, never in a file, an argument or the output
# 3. spoke: the app (oc kustomize app/, with the oauth-proxy image of the spoke), then a test from its pod
# The model asked first is qwen3-14b of LLM_SPOKE (spoke04, demos/spoke-gpu-model/run.sh); the one of the hub is the backup,
# and the only one when LLM_SPOKE has no such model or with LLM_SPOKE=none.
# Needs the model of the hub and the relay of the spoke: demos/hub-gpu-model/run.sh <spoke> first.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
SPOKE=${1:-spoke03}
LLM_SPOKE=${LLM_SPOKE:-spoke04}
CREDS=${CREDS_DIR:-/opt/assisted-installer-deepdive}
HUB="oc --kubeconfig $CREDS/kube/config-hub-cluster"
SP="oc --kubeconfig $CREDS/kube/config-$SPOKE"
NS=hub-troubleshooter
log() { echo "$(date +%T) $*"; }
# Server-side apply of a generated manifest: no last-applied-configuration annotation keeps a token in clear text
ssa() { $SP apply --server-side --force-conflicts --field-manager=hub-troubleshooter -f - >/dev/null; }

# The admission policy of a managed cluster refuses a pod of the control plane to the account of the actions (dry run, as
# this account; "forbidden" by RBAC, before the first run, is not the answer of the policy: the policy must exist too)
guarded() {
  local pod out
  oc --kubeconfig "$1" get validatingadmissionpolicybinding hub-troubleshooter-pods >/dev/null 2>&1 || return 1
  pod=$(oc --kubeconfig "$1" -n openshift-kube-apiserver get pods -l app=openshift-kube-apiserver -o name | head -1)
  for _ in $(seq 1 10); do       # a new policy takes a few seconds to be in force
    out=$(oc --kubeconfig "$1" -n openshift-kube-apiserver delete "$pod" --dry-run=server \
      --as=system:serviceaccount:open-cluster-management-agent-addon:hub-troubleshooter-actions 2>&1) && { sleep 2; continue; }
    grep -qE "ValidatingAdmissionPolicy|cannot delete resource" <<<"$out" && return 0
    sleep 2
  done
  return 1
}

# The pod of the last rollout (the one before it may still be stopping)
newest() { $SP -n "$NS" get pods -l app=hub-troubleshooter --sort-by=.metadata.creationTimestamp -o name | tail -1; }

if [ "${2:-}" = --stop ]; then
  $SP delete namespace "$NS" --ignore-not-found
  exit 0
fi
$SP -n hub-gpu-model get service hub-qwen3-4b >/dev/null 2>&1 \
  || { echo "no relay hub-qwen3-4b on $SPOKE: run demos/hub-gpu-model/run.sh $SPOKE first" >&2; exit 1; }

python3 test_actions.py > /dev/null || { echo "offline tests of the app failed, nothing deployed: python3 $PWD/test_actions.py" >&2; exit 1; }
log "1. hub: read-only access (hub-troubleshooter-access/troubleshooter), metrics, and each managed cluster through ACM"
$HUB apply -f hub/access.yaml | grep -v unchanged || true
# Each managed cluster but the hub: ManagedServiceAccount, read-only RBAC by ManifestWork, the token readable by the app
CLUSTERS=$($HUB get managedcluster -l 'local-cluster!=true' -o jsonpath='{.items[*].metadata.name}')
for c in $CLUSTERS; do
  sed "s/@CLUSTER@/$c/g" hub/spoke-access.yaml | $HUB apply -f - | grep -v unchanged || true
  for i in $(seq 1 24); do
    $HUB -n "$c" get secret hub-troubleshooter >/dev/null 2>&1 \
      && [ "$($HUB -n "$c" get manifestwork hub-troubleshooter-read -o jsonpath='{.status.conditions[?(@.type=="Applied")].status}')" = True ] && break
    sleep 5
  done
  log "   $c: token $($HUB -n "$c" get secret hub-troubleshooter -o name 2>/dev/null || echo MISSING), read-only RBAC applied"
done

if [ "${2:-}" = --read-only ]; then
  log "   actions: off, their access removed (each managed cluster, then the hub)"
  for c in $CLUSTERS; do
    sed "s/@CLUSTER@/$c/g" hub/spoke-actions.yaml | $HUB delete --ignore-not-found -f - >/dev/null
    # its admission policy stays: it limits an account that no longer exists
  done
  $HUB delete --ignore-not-found -f hub/actions.yaml >/dev/null
  $SP -n "$NS" delete secret hub-api-actions --ignore-not-found >/dev/null
else
  log "   actions: hub-troubleshooter-access/troubleshooter-actions and its admission policies"
  $HUB apply -f hub/actions.yaml | grep -v unchanged || true
  for c in $CLUSTERS; do
    # The guard first, checked with a pod it must refuse; without it, no write access to this cluster
    K=$CREDS/kube/config-$c
    if ! { [ -s "$K" ] && oc --kubeconfig "$K" apply -f hub/spoke-guard.yaml >/dev/null && guarded "$K"; }; then
      sed "s/@CLUSTER@/$c/g" hub/spoke-actions.yaml | $HUB delete --ignore-not-found -f - >/dev/null
      log "   $c: actions OFF, the admission policy is not in force (needs $K, admin of $c)"
      continue
    fi
    sed "s/@CLUSTER@/$c/g" hub/spoke-actions.yaml | $HUB apply -f - | grep -v unchanged || true
    for i in $(seq 1 12); do
      ready=$($HUB -n "$c" get manifestwork hub-troubleshooter-actions -o jsonpath='{.status.conditions[?(@.type=="Applied")].status}')
      [ "$ready" = True ] && $HUB -n "$c" get secret hub-troubleshooter-actions >/dev/null 2>&1 && break
      ready=; sleep 5
    done
    [ "$ready" = True ] && log "   $c: actions ready, limited by its admission policy" \
      || log "   $c: actions NOT ready (oc -n $c get manifestwork hub-troubleshooter-actions -o yaml)"
  done
fi

log "2. $SPOKE: namespace $NS and its secrets"
$HUB config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > app/hub-api-ca.crt
$SP apply -f app/namespace.yaml >/dev/null
$HUB -n hub-troubleshooter-access get secret troubleshooter-token -o jsonpath='{.data.token}' | base64 -d \
  | $SP -n "$NS" create secret generic hub-api-reader --from-file=token=/dev/stdin --dry-run=client -o yaml | ssa
if [ "${2:-}" != --read-only ]; then
  $HUB -n hub-troubleshooter-access get secret troubleshooter-actions-token -o jsonpath='{.data.token}' | base64 -d \
    | $SP -n "$NS" create secret generic hub-api-actions --from-file=token=/dev/stdin --dry-run=client -o yaml | ssa
fi
$HUB -n gpu-models get secret spoke-clients-token -o jsonpath='{.data.token}' | base64 -d \
  | $SP -n "$NS" create secret generic hub-qwen3-4b --from-file=OPENAI_API_KEY=/dev/stdin \
      --from-literal=OPENAI_BASE_URL=http://hub-qwen3-4b.hub-gpu-model.svc.cluster.local:8080/v1 \
      --from-literal=OPENAI_MODEL=qwen3-4b --dry-run=client -o yaml | ssa
# The first model: its URL, its token and the CA of the ingress of its cluster, in one Secret
L="oc --kubeconfig $CREDS/kube/config-$LLM_SPOKE --request-timeout=10s"
LURL=
if [ "$LLM_SPOKE" != none ]; then
  LURL=$($L -n gpu-models get inferenceservice qwen3-14b -o jsonpath='{.status.url}' 2>/dev/null || true)
fi
if [ -n "$LURL" ]; then
  CA=$($L -n openshift-config-managed get configmap default-ingress-cert -o jsonpath='{.data.ca-bundle\.crt}')
  $L -n gpu-models get secret model-clients-token -o jsonpath='{.data.token}' | base64 -d \
    | $SP -n "$NS" create secret generic llm-primary --from-file=OPENAI_API_KEY=/dev/stdin --from-literal=ca.crt="$CA" \
        --from-literal=OPENAI_BASE_URL="$LURL/v1" --from-literal=OPENAI_MODEL=qwen3-14b --dry-run=client -o yaml | ssa
  sed "s/@CLUSTER@/$LLM_SPOKE/g" hub/spoke-monitoring.yaml | $HUB apply -f - | grep -v unchanged || true   # GPU panel
  log "   first model: qwen3-14b on $LLM_SPOKE, backup: qwen3-4b on the hub"
elif [ "$LLM_SPOKE" = none ]; then
  $SP -n "$NS" delete secret llm-primary --ignore-not-found >/dev/null
  for c in $CLUSTERS; do $HUB -n "$c" delete manifestwork hub-troubleshooter-monitoring --ignore-not-found >/dev/null; done
  log "   only model: qwen3-4b on the hub"
else
  log "   WARNING: qwen3-14b of $LLM_SPOKE not found: its connection is left as it is, the model of the hub is the backup"
fi
if ! $SP -n "$NS" get secret hub-troubleshooter-cookie >/dev/null 2>&1; then   # random, kept across runs
  openssl rand -base64 24 | tr -d '\n' \
    | $SP -n "$NS" create secret generic hub-troubleshooter-cookie --from-file=session_secret=/dev/stdin --dry-run=client -o yaml | ssa
fi

log "3. $SPOKE: the app"
IMG=$($SP -n openshift get imagestream oauth-proxy -o jsonpath='{.status.tags[?(@.tag=="v4.4")].items[0].dockerImageReference}')
[ -n "$IMG" ] || { echo "no image in the ImageStream openshift/oauth-proxy:v4.4 of $SPOKE" >&2; exit 1; }
$SP kustomize app/ | sed "s|OAUTH_PROXY_IMAGE|$IMG|" | $SP apply -f - | grep -v unchanged || true
$SP -n "$NS" rollout status deployment/hub-troubleshooter --timeout=300s
# The kubelet follows a Secret created or deleted within a minute or two: a restart makes the page tell the truth now
want=yes; [ "${2:-}" = --read-only ] && want=no
has=$($SP -n "$NS" exec "$(newest)" -c app -- sh -c '[ -s /var/run/hub-actions/token ] && echo yes || echo no')
if [ "$has" != "$want" ]; then
  $SP -n "$NS" rollout restart deployment/hub-troubleshooter >/dev/null
  $SP -n "$NS" rollout status deployment/hub-troubleshooter --timeout=300s
fi

log "4. test from the pod: the API of the hub and the model"
$SP -n "$NS" exec "$(newest)" -c app -- python3 -c '
import json, urllib.request
h = json.load(urllib.request.urlopen("http://localhost:8088/healthz", timeout=30))
print("hub API:", h["api"]["ok"], h["api"]["detail"]); [print("model:  ", m["name"], m["ok"], m["detail"]) for m in h["models"]]; print("actions:", h["actions"])
assert h["api"]["ok"] and h["llm"]["ok"], "not ready"'
URL=https://$($SP -n "$NS" get route hub-troubleshooter -o jsonpath='{.spec.host}')
log "open $URL (OpenShift login of $SPOKE; users who may get the Secrets of $NS)"
