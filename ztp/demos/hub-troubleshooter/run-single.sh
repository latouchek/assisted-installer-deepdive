#!/usr/bin/env bash
# The troubleshooter on the cluster that it reads, without a hub and without ACM: hci-cluster (docs/18-compact-three-hosts.md). For a hub and its
# spokes: run.sh. Run it again after a change of app.py, or when a model has moved to another node.
#
# Usage: demos/hub-troubleshooter/run-single.sh [cluster]               default hci-cluster
#        demos/hub-troubleshooter/run-single.sh [cluster] --read-only   without the actions (removes their access)
# Needs both models Ready in gpu-models (scripts/hci-day2.sh models). Tokens go through pipes: never in a file, an argument or the output.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
C=${1:-hci-cluster}; MODE=${2:-}
[ -z "$MODE" ] || [ "$MODE" = --read-only ] || { sed -n '5,7p' "$0"; exit 2; }
CREDS=${CREDS_ROOT:-/opt/assisted-installer-deepdive}; export KUBECONFIG=$CREDS/kube/config-$C; NS=hub-troubleshooter; ACC=hub-troubleshooter-access
[ -s "$KUBECONFIG" ] || { echo "no $KUBECONFIG" >&2; exit 1; }
log() { echo "$(date +%T) $*"; }
quiet() { grep -v unchanged || true; }
copy() { oc -n "$1" get secret "$2" -o jsonpath='{.data.token}' | base64 -d | oc -n $NS create secret generic "$3" --from-file="$4"=/dev/stdin --dry-run=client -o yaml \
  | oc apply --server-side --force-conflicts --field-manager=hub-troubleshooter -f - >/dev/null; }
# A model published by Models-as-a-Service (LLMInferenceService) is asked directly, not by the gateway: no key that expires, and an answer even if the gateway is broken
llm() { [ -n "$(oc -n gpu-models get llminferenceservice "$1" -o name 2>/dev/null)" ]; }
node_of() { local l="serving.kserve.io/inferenceservice=$1"; llm "$1" && l="app.kubernetes.io/component=llminferenceservice-workload,app.kubernetes.io/name=$1"
  oc -n gpu-models get pods -l "$l" --field-selector=status.phase=Running -o jsonpath='{.items[0].spec.nodeName}'; }
url_of() { if llm "$1"; then echo "https://$1-kserve-workload-svc.gpu-models.svc:8000"; else oc -n gpu-models get inferenceservice "$1" -o jsonpath='{.status.url}'; fi; }
newest() { oc -n $NS get pods -l app=hub-troubleshooter --field-selector=status.phase=Running --sort-by=.metadata.creationTimestamp -o name | tail -1; }

T=$(python3 test_actions.py 2>&1) || { echo "offline tests of the app failed, nothing deployed: $(tail -1 <<<"$T")" >&2; exit 1; }
# qwen3-14b on both cards (ztp/hci/maas/two-cards.sh): no qwen3-4b, the address of qwen3-14b covers the two cards
if [ -n "$(oc -n gpu-models get llminferenceservice qwen3-14b-amd -o name 2>/dev/null)" ]; then
  oc -n $NS get deploy hub-troubleshooter >/dev/null 2>&1 || { echo "qwen3-14b runs on both cards, the app needs qwen3-4b too: ztp/hci/maas/two-cards.sh $C --undo first (ask)" >&2; exit 1; }
  echo "qwen3-14b runs on both cards: the app keeps its settings, its address already covers the two. To change it: ztp/hci/maas/two-cards.sh $C --undo first" >&2; exit 0; fi
N1=$(node_of qwen3-14b) && N2=$(node_of qwen3-4b) && U1=$(url_of qwen3-14b) && U2=$(url_of qwen3-4b) && [ -n "$N1" ] && [ -n "$N2" ] || { echo "a model does not run in gpu-models: scripts/hci-day2.sh models" >&2; exit 1; }
log "1. access: read only$([ "$MODE" = --read-only ] || echo ', actions with their admission policies')"
oc apply -f hub/access.yaml -f single/access-storage.yaml -f single/access-more.yaml | quiet
oc apply -f app/namespace.yaml | quiet
if [ "$MODE" = --read-only ]; then
  oc delete --ignore-not-found -f hub/actions.yaml -f single/apps-access.yaml >/dev/null; oc -n $NS delete secret hub-api-actions --ignore-not-found >/dev/null
else
  oc apply -f hub/actions.yaml -f single/apps-project.yaml | quiet
  # The policy must refuse a pod of the control plane (dry run, as this account), else no token of the actions reaches the app
  pod=$(oc -n openshift-kube-apiserver get pods -l app=openshift-kube-apiserver -o name | head -1); refused=
  for _ in $(seq 15); do
    grep -q ValidatingAdmissionPolicy <<<"$(oc -n openshift-kube-apiserver delete "$pod" --dry-run=server --as=system:serviceaccount:$ACC:troubleshooter-actions 2>&1 || true)" && { refused=1; break; }; sleep 2
  done
  [ -n "$refused" ] || { oc delete --ignore-not-found -f hub/actions.yaml >/dev/null; echo "the admission policy is not in force: access of the actions removed" >&2; exit 1; }
  # The same for the applications: a Secret that would give the token of an account must be refused, a plain one accepted
  oc apply -f single/apps-access.yaml | quiet
  try() { printf '{"apiVersion":"v1","kind":"Secret","type":"%s","metadata":{"name":"policy-test","namespace":"troubleshooter-apps","labels":{"app.kubernetes.io/managed-by":"hub-troubleshooter"},"annotations":{"kubernetes.io/service-account.name":"default"}}}' "$1" \
    | oc create --dry-run=server --as=system:serviceaccount:$ACC:troubleshooter-actions -f - 2>&1 || true; }
  refused=
  for _ in $(seq 15); do grep -q 'never the token' <<<"$(try kubernetes.io/service-account-token)" && { refused=1; break; }; sleep 2; done
  [ -n "$refused" ] && grep -q created <<<"$(try Opaque)" || { oc delete --ignore-not-found -f single/apps-access.yaml >/dev/null; echo "the admission policy of the applications is not right: their access removed" >&2; exit 1; }
fi
log "2. secrets of $NS"
for s in troubleshooter-token $([ "$MODE" = --read-only ] || echo troubleshooter-actions-token); do for _ in $(seq 15); do [ -n "$(oc -n $ACC get secret $s -o jsonpath='{.data.token}')" ] && break; sleep 2; done; done
copy $ACC troubleshooter-token hub-api-reader token
[ "$MODE" = --read-only ] || copy $ACC troubleshooter-actions-token hub-api-actions token
copy gpu-models model-clients-token llm-token OPENAI_API_KEY
oc -n $NS create configmap ingress-ca --from-literal=ca.crt="$(oc -n openshift-config-managed get configmap default-ingress-cert -o jsonpath='{.data.ca-bundle\.crt}'; echo; oc -n $NS get configmap openshift-service-ca.crt -o jsonpath='{.data.service-ca\.crt}')" --dry-run=client -o yaml | oc apply -f - | quiet
oc -n $NS get secret hub-troubleshooter-cookie >/dev/null 2>&1 || openssl rand -base64 24 | tr -d '\n' | oc -n $NS create secret generic hub-troubleshooter-cookie --from-file=session_secret=/dev/stdin >/dev/null
log "3. the app: qwen3-14b on $N1 first, qwen3-4b on $N2 as the backup"
IMG=$(oc -n openshift get imagestream oauth-proxy -o jsonpath='{.status.tags[?(@.tag=="v4.4")].items[0].dockerImageReference}')
[ -n "$IMG" ] || { echo "no image in the ImageStream openshift/oauth-proxy:v4.4" >&2; exit 1; }
oc kustomize --load-restrictor LoadRestrictionsNone single/ | sed "s|OAUTH_PROXY_IMAGE|$IMG|; s|@CLUSTER@|$C|; s|@NODE_PRIMARY@|$N1|; s|@NODE_BACKUP@|$N2|; s|@URL_PRIMARY@|$U1|; s|@URL_BACKUP@|$U2|" | oc apply -f - | quiet
oc -n $NS rollout status deployment/hub-troubleshooter --timeout=300s
want=yes; [ "$MODE" = --read-only ] && want=no       # a Secret created or deleted reaches a running pod late
[ "$(oc -n $NS exec "$(newest)" -c app -- sh -c '[ -s /var/run/hub-actions/token ] && echo yes || echo no')" = $want ] || { oc -n $NS rollout restart deployment/hub-troubleshooter; oc -n $NS rollout status deployment/hub-troubleshooter --timeout=300s; }
log "4. test from the pod: the API, both models, the storage, the GPUs"
oc -n $NS exec "$(newest)" -c app -- python3 -c '
import json, sys, urllib.request
h = json.load(urllib.request.urlopen("http://localhost:8088/healthz", timeout=30))
print("API:    ", h["api"]["ok"], h["api"]["detail"]); [print("model:  ", m["name"], m["ok"]) for m in h["models"]]; print("actions:", h["actions"])
sys.dont_write_bytecode = True; sys.path.insert(0, "/app"); import app
s, g = app.run_tool("storage_status", {}), app.run_tool("gpu_metrics", {}); print(s.splitlines()[0]); print("\n".join(l for l in g.splitlines() if l.startswith(("GPU of", "Now"))))
assert h["api"]["ok"] and all(m["ok"] for m in h["models"]) and s.startswith("Ceph") and "not readable" not in g, "not ready"'
log "open https://$(oc -n $NS get route hub-troubleshooter -o jsonpath='{.spec.host}') (login of $C; users who may get the Secrets of $NS)"
