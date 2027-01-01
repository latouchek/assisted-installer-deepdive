#!/usr/bin/env bash
# Models-as-a-Service of OpenShift AI 3.6: models published behind one address, with keys and a limit of tokens per user (docs/18-compact-three-hosts.md).
# Optional. It does not touch the models of gpu-models. Can be run again.
#
# Usage: ztp/hci/maas/run.sh [cluster]            install, check, test with a simulated model (default hci-cluster)
#        ztp/hci/maas/run.sh [cluster] --check    read only: what works, what does not
#        ztp/hci/maas/run.sh [cluster] --test     the test only: keys, limits, refusals. KEEP=yes leaves the simulated model
#        ztp/hci/maas/run.sh [cluster] --remove   removes all of it, the keys included. Refuses while a model is published
# Variables: MAAS_IP (address of the gateway, default: .65 of the network of the cluster), CREDS_DIR. No password, token or key is printed.
set -euo pipefail
D=$(dirname "$(readlink -f "$0")"); cd "$D/../../.."
C=${1:-hci-cluster}; MODE=${2:-}
case $MODE in ""|--check|--test|--remove) ;; *) sed -n '5,9p' "$0"; exit 2 ;; esac
export KUBECONFIG=${CREDS_DIR:-/opt/assisted-installer-deepdive}/kube/config-$C
INFRA=redhat-ai-gateway-infra; W=$(mktemp -d); umask 077; trap 'rm -rf "$W"' EXIT
log() { printf '%s %s\n' "$(date +%T)" "$*"; }; die() { log "KO: $*" >&2; exit 1; }
until_ok() { local what=$1 end=$((SECONDS + $2)); shift 2; until "$@" >/dev/null 2>&1; do [ $SECONDS -lt $end ] || die "$what: not in time"; sleep 5; done; log "OK: $what"; }
is() { [ "$(oc get "$@" 2>/dev/null)" = "$WANT" ]; }
cond() { local t=$1; shift; [ "$(oc get "$@" -o json 2>/dev/null | jq -r --arg t "$t" '.status.conditions[]? | select(.type == $t) | .status')" = True ]; }
DOMAIN=$(oc --request-timeout=15s get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}') || die "$C does not answer"
# the network is the one of the cluster, not the one of config/: a clone without its local configuration has another prefix
VIP=$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.baremetal.apiServerInternalIPs[0]}'); IP=${MAAS_IP:-${VIP%.*}.65}
HOST=maas.$DOMAIN; URL=https://$HOST; SVC=maas-default-gateway-openshift-default
oc -n openshift-config-managed get configmap default-ingress-cert -o jsonpath='{.data.ca-bundle\.crt}' > "$W/ca"
# every policy enforced. Without it, a request WITHOUT a key is answered
enforced() { oc get authpolicies.kuadrant.io,tokenratelimitpolicies.kuadrant.io -A -o json | jq -e '(.items | length) > 0 and all(.items[]; any(.status.conditions[]?; .type == "Enforced" and .status == "True"))'; }
address() { [ "$(oc -n openshift-ingress get svc $SVC -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)" = "$IP" ]; }
health() { [ "$(curl -s -m 10 --cacert "$W/ca" -o /dev/null -w '%{http_code}' "$URL/maas-api/health")" = 200 ]; }
authorino_tls() { [ -n "$(oc -n kuadrant-system get secret authorino-server-cert -o name 2>/dev/null)" ] && [ "$(oc -n kuadrant-system get authorino authorino -o jsonpath='{.spec.listener.tls.enabled}')" = true ] && [ -n "$(oc -n openshift-ingress get envoyfilter maas-default-gateway-authn-ssl -o name 2>/dev/null)" ]; }
# requests at the same time: OpenShift AI lets 8 through, the others get HTTP 500 (318 of 400 lost with 16 at once, 2026-12-29). Its own setting raises it.
# 64 requests x 1 MiB each stay under the 512 MiB of its pods (it counts 5 times the size). "experimental" in its name: check it after an update of OpenShift AI
PARALLEL=64; BODY=1048576
parallel() { oc -n openshift-ingress get envoyfilter payload-processing -o json | jq -e --argjson n $PARALLEL '[.spec.configPatches[] | select(.applyTo == "CLUSTER") | .patch.value.circuit_breakers.thresholds[0].max_requests] | length > 0 and all(. == $n)'; }

aigateway() { oc patch dsc default-dsc --type merge -p "{\"spec\":{\"components\":{\"aigateway\":{\"managementState\":\"$1\",\"modelsAsAService\":{\"managementState\":\"$2\"}}}}}" >/dev/null; }

own_secret() { oc get sa -A -o json | jq -e '[.items[] | .metadata.namespace as $n | (.metadata.annotations["openshift.io/internal-registry-pull-secret-ref"] // empty) | "\($n)/\(.)"] | length == (unique | length)'; }
running() { oc -n gpu-models get deploy -o json | jq -e 'all(.items[]; (.status.readyReplicas // 0) >= .spec.replicas)'; }   # KServe says Ready with a Pending pod
check() {
  local bad=0; c() { local what=$1; shift; if "$@" >/dev/null 2>&1; then echo "  OK  $what"; else echo "  KO  $what"; bad=1; fi; }
  echo "Models-as-a-Service on $C, $URL"
  c "gateway programmed" cond Programmed gateway/maas-default-gateway -n openshift-ingress
  c "gateway has the address $IP" address
  c "Kuadrant ready" cond Ready kuadrant/kuadrant -n kuadrant-system
  c "encrypted link between the gateway and Authorino" authorino_tls
  c "database" oc -n maas-db rollout status deploy/maas-db --timeout=5s
  c "MaaS ready in OpenShift AI" cond ModelsAsAServiceReady dsc/default-dsc
  c "tenant ready" cond Ready maastenantconfigs.maas.opendatahub.io/default-tenant -n models-as-a-service
  c "keys and limits enforced (a KO here: requests without a key may be answered)" enforced
  c "$PARALLEL requests at the same time (a KO here: HTTP 500 above 8)" parallel
  c "the API answers through the gateway" health
  c "each published model has its pods (a KO here: nobody gets an answer, whatever the lines above say; scripts/hci-rebalance.sh)" running
  c "one pull secret per account (a KO here: OpenShift rewrites it 70 times per second and wears the disks; docs/18-compact-three-hosts.md)" own_secret
  return $bad
}

req() {  # req <file of the header, or -> <path> [body]: prints the code, the answer is in $W/out
  local h=(); [ "$1" = - ] || h=(-H "@$1")
  curl -s -m 30 --cacert "$W/ca" -o "$W/out" -w '%{http_code}' "${h[@]}" ${3:+-H 'Content-Type: application/json' -d "$3"} "$URL$2" || true
}
clean_test() {
  oc -n models-as-a-service delete maassubscription/maas-test-small maassubscription/maas-test-large maasauthpolicy/maas-test --ignore-not-found --timeout=90s >/dev/null 2>&1 || true
  oc -n maas-test delete maasmodelref/simulated llminferenceservice/simulated --ignore-not-found --timeout=90s >/dev/null 2>&1 || true
  oc delete namespace maas-test --ignore-not-found --timeout=180s >/dev/null
}
revoke() { local k; for k in small large; do [ ! -s "$W/id-$k" ] || curl -s -m 15 --cacert "$W/ca" -o /dev/null -X DELETE -H "@$W/user" "$URL/maas-api/v1/api-keys/$(cat "$W/id-$k")" || true; done; }
run_test() {
  local k code n ok ko bad=0 model body
  t() { if [ "$2" = "$3" ]; then echo "  OK  $1: $2"; else echo "  KO  $1: $2, expected $3 ($(head -c 200 "$W/out"))"; bad=1; fi; }
  log "test: simulated model"
  oc apply -f "$D/test-model.yaml" >/dev/null
  until_ok "simulated model ready" 600 cond Ready llminferenceservice/simulated -n maas-test
  WANT=Ready until_ok "model published" 300 is maasmodelref/simulated -n maas-test -o jsonpath='{.status.phase}'
  until_ok "keys and limits enforced" 300 enforced
  { printf 'Authorization: Bearer '; oc -n maas-test create token maas-tester --duration=1h; } > "$W/user"
  for k in small large; do
    code=000; for n in $(seq 24); do code=$(req "$W/user" /maas-api/v1/api-keys "{\"name\":\"maas-test-$k\",\"subscription\":\"maas-test-$k\",\"expiresIn\":\"1h\"}"); case $code in 20?) break ;; esac; sleep 5; done
    case $code in 20?) ;; *) die "no key for the subscription maas-test-$k: HTTP $code $(head -c 300 "$W/out")" ;; esac
    jq -r '.id // empty' "$W/out" > "$W/id-$k"; { printf 'Authorization: Bearer '; jq -r .key "$W/out"; } > "$W/key-$k"
  done; echo "  OK  two keys made"
  listed() { req "$W/key-large" /v1/models >/dev/null; jq -e '.data[0].id' "$W/out"; }
  until_ok "the model is in the list" 180 listed; model=$(jq -r '.data[0].id' "$W/out")
  body=$(jq -nc --arg m "$model" '{model: $m, max_tokens: 20, messages: [{role: "user", content: "Hello from the lab"}]}')
  # a new route takes up to 2 min to reach the gateway: 404 until then
  answers() { [ "$(req "$W/key-large" /v1/chat/completions "$body")" = 200 ]; }; until_ok "the model answers with a key" 240 answers
  jq -e '.usage.total_tokens > 0' "$W/out" >/dev/null && echo "  OK  tokens counted: $(jq .usage.total_tokens "$W/out")" || { echo "  KO  no count of tokens"; bad=1; }
  t "without a key" "$(req - /v1/chat/completions "$body")" 401
  echo 'Authorization: Bearer sk-oai-wrong' > "$W/wrong"; t "with a wrong key" "$(req "$W/wrong" /v1/chat/completions "$body")" 403
  # the limit is counted for the user, whatever the key: a test less than a minute ago has used it
  fresh() { [ "$(req "$W/key-small" /v1/chat/completions "$body")" = 200 ]; }; until_ok "a new minute for the small limit" 80 fresh
  for k in small large; do
    ok=0; ko=0; for n in $(seq 16); do case $(req "$W/key-$k" /v1/chat/completions "$body") in 200) ok=$((ok + 1)) ;; 429) ko=$((ko + 1)) ;; esac; done; echo "      key $k: $ok answered, $ko refused (429) of 16"
    [ $k = small ] && { [ $ok -gt 0 ] && [ $ko -gt 0 ] && echo "  OK  the small limit stops it" || { echo "  KO  limit of 100 tokens per minute"; bad=1; }; }
    [ $k = large ] && { [ $ok = 16 ] && echo "  OK  the large limit lets it through" || { echo "  KO  the large key is refused"; bad=1; }; }
  done
  req - /v1/models >/dev/null; curl -s -m 15 --cacert "$W/ca" -o /dev/null -X DELETE -H "@$W/user" "$URL/maas-api/v1/api-keys/$(cat "$W/id-large")"
  revoked() { [ "$(req "$W/key-large" /v1/chat/completions "$body")" = 403 ]; }; until_ok "a revoked key is refused" 180 revoked
  revoke; [ "${KEEP:-no}" = yes ] && log "kept: project maas-test (remove: this command without KEEP)" || { clean_test; log "simulated model removed"; }
  [ $bad = 0 ] || die "the test failed"
  oc annotate gateway maas-default-gateway -n openshift-ingress lab/tested="$(date +%F)" --overwrite >/dev/null; log "OK: test passed"
}

if [ "$MODE" = --check ]; then check; exit; fi
if [ "$MODE" = --test ]; then run_test; exit; fi

if [ "$MODE" = --remove ]; then
  n=$(oc get maasmodelrefs.maas.opendatahub.io -A --no-headers 2>/dev/null | grep -v '^maas-test ' || true)
  [ -z "$n" ] || die "models are still published, remove them first: $(awk '{print $1 "/" $2}' <<<"$n" | paste -sd' ')"
  log "1. test model, MaaS"; clean_test
  # MaaS first, then the gateway of OpenShift AI: both at once stops the controller before it cleans, and its tenant stays for ever
  tenants() { oc get aitenants.maas.opendatahub.io,maastenantconfigs.maas.opendatahub.io -A -o name 2>/dev/null | grep -q .; }
  controller() { oc -n redhat-ods-applications rollout status deploy/maas-controller --timeout=5s; }
  gone() { ! tenants && ! oc -n $INFRA get deploy maas-api && ! oc -n redhat-ods-applications get deploy maas-controller; }
  if tenants && ! controller >/dev/null 2>&1; then log "MaaS was switched off without its cleaning: on again, to clean"; aigateway Managed Managed; until_ok "its controller" 300 controller; fi
  if [ "$(oc get dsc default-dsc -o jsonpath='{.spec.components.aigateway.managementState}')" = Managed ]; then aigateway Managed Removed; until_ok "MaaS stopped, its objects cleaned" 300 gone; aigateway Removed Removed; fi
  oc -n redhat-ods-applications patch odhdashboardconfig odh-dashboard-config --type merge -p '{"spec":{"dashboardConfig":{"modelAsService":false,"vLLMDeploymentOnMaaS":false}}}' >/dev/null
  log "2. Kuadrant, gateway, address, database"
  oc -n kuadrant-system delete kuadrant kuadrant --ignore-not-found --timeout=180s >/dev/null 2>&1 || true
  oc delete -f <(sed "s|@HOST@|$HOST|g; s|@CERT@|x|" "$D/gateway.yaml") --ignore-not-found --timeout=120s
  oc delete -f <(sed "s|@ADDRESS@|$IP|" "$D/metallb.yaml") --ignore-not-found --timeout=60s 2>/dev/null || true
  oc -n metallb-system delete metallb metallb --ignore-not-found --timeout=120s 2>/dev/null || true
  oc delete namespace maas-db kuadrant-system --ignore-not-found --timeout=240s
  log "3. operators"
  operator() {
    local csv; csv=$(oc -n "$2" get subscriptions.operators.coreos.com "$1" -o jsonpath='{.status.installedCSV}' 2>/dev/null || true)
    oc -n "$2" delete subscriptions.operators.coreos.com "$1" --ignore-not-found 2>/dev/null || true; [ -z "$csv" ] || oc -n "$2" delete csv "$csv" --ignore-not-found
  }
  operator rhcl-operator openshift-operators; operator metallb-operator metallb-system
  # what the operators leave behind. KuadrantControlPlane owns Authorino, Limitador, DNS and MCP: after its operator, which would make it again
  oc delete kuadrantcontrolplanes.kuadrant.io default --ignore-not-found --timeout=60s 2>/dev/null || true
  oc -n openshift-operators delete deploy,svc,configmap,sa -l app.kubernetes.io/part-of=kuadrant-console-plugin --ignore-not-found; oc delete consoleplugin kuadrant-console-plugin --ignore-not-found
  oc delete namespace metallb-system --ignore-not-found --timeout=240s
  used=$(oc get certificates.cert-manager.io -A --no-headers 2>/dev/null | wc -l)
  if [ "$used" != 0 ]; then log "cert-manager kept: $used certificates use it"; else
    operator openshift-cert-manager-operator cert-manager-operator
    oc delete certmanagers.operator.openshift.io cluster --ignore-not-found --timeout=60s 2>/dev/null || true
    oc delete validatingwebhookconfiguration,mutatingwebhookconfiguration,clusterrole,clusterrolebinding -l app.kubernetes.io/instance=cert-manager --ignore-not-found >/dev/null
    oc delete namespace cert-manager-operator cert-manager --ignore-not-found --timeout=240s
  fi
  log "OK: removed. Left on purpose: the CRDs of the operators, the namespaces of OpenShift AI, the monitoring of user projects"; exit
fi

log "1. operators: MetalLB, cert-manager"
[ "$(oc get dsc default-dsc -o jsonpath='{.status.phase}')" = Ready ] || die "OpenShift AI is not Ready: scripts/hci-day2.sh gitops"
address || ! ping -c2 -W1 "$IP" >/dev/null 2>&1 || die "$IP already answers on the network: choose a free address, MAAS_IP=..."
oc get nodes -o jsonpath='{.items[*].status.addresses[*].address}' | tr ' ' '\n' | grep -qxF "$IP" && die "$IP is the address of a node" || true
scripts/install-operator.sh metallb-operator -n metallb-system > "$W/metallb" 2>&1 & a=$!
scripts/install-operator.sh openshift-cert-manager-operator -n cert-manager-operator > "$W/cert" 2>&1 & b=$!
wait $a || { tail -5 "$W/metallb"; die "MetalLB"; }; wait $b || { tail -5 "$W/cert"; die "cert-manager"; }
until_ok "cert-manager running" 300 oc -n cert-manager rollout status deploy/cert-manager-webhook --timeout=5s

log "2. address $IP and gateway $HOST"
echo '{"apiVersion":"metallb.io/v1beta1","kind":"MetalLB","metadata":{"name":"metallb","namespace":"metallb-system"}}' > "$W/metallb.json"
until_ok "MetalLB accepts its configuration" 300 oc apply -f "$W/metallb.json"
sed "s|@ADDRESS@|$IP|" "$D/metallb.yaml" > "$W/pool.yaml"; until_ok "one address, for the gateway only" 300 oc apply -f "$W/pool.yaml"
CERT=$(oc -n openshift-ingress-operator get ingresscontroller default -o jsonpath='{.spec.defaultCertificate.name}'); sed "s|@HOST@|$HOST|g; s|@CERT@|${CERT:-router-certs-default}|" "$D/gateway.yaml" | oc apply -f -
until_ok "gateway has its address" 300 address
until_ok "gateway programmed" 300 cond Programmed gateway/maas-default-gateway -n openshift-ingress

# after the gateway: an operator that starts before it does not enforce anything
log "3. Connectivity Link: keys and limits"
scripts/install-operator.sh rhcl-operator -n openshift-operators > "$W/rhcl" 2>&1 || { tail -5 "$W/rhcl"; die "Connectivity Link"; }
# Time limits of the gateway: 200 ms for the key, then HTTP 500 (seen once in 300 requests, 2026-12-29); 100 ms for the tokens, then the request passes without being counted
oc -n openshift-operators patch subscriptions.operators.coreos.com rhcl-operator --type merge -p '{"spec":{"config":{"resources":{"requests":{"cpu":"100m","memory":"512Mi"},"limits":{"memory":"2Gi"}},"env":[
  {"name":"AUTH_SERVICE_TIMEOUT","value":"2s"},{"name":"RATELIMIT_SERVICE_TIMEOUT","value":"1s"},{"name":"RATELIMIT_CHECK_SERVICE_TIMEOUT","value":"1s"},{"name":"RATELIMIT_REPORT_SERVICE_TIMEOUT","value":"1s"},
  {"name":"RATELIMIT_COMMIT_SERVICE_TIMEOUT","value":"1s"},{"name":"RATELIMIT_RESERVE_SERVICE_TIMEOUT","value":"1s"}]}}}' >/dev/null
oc create namespace kuadrant-system --dry-run=client -o yaml | oc apply -f - >/dev/null
until_ok "Kuadrant asked" 180 oc apply -f "$D/kuadrant.yaml"
until_ok "Authorino created" 300 oc -n kuadrant-system get deploy/authorino svc/authorino-authorino-authorization
oc -n kuadrant-system annotate svc authorino-authorino-authorization service.beta.openshift.io/serving-cert-secret-name=authorino-server-cert --overwrite >/dev/null
until_ok "certificate of Authorino" 120 oc -n kuadrant-system get secret authorino-server-cert
oc -n kuadrant-system patch authorino authorino --type merge -p '{"spec":{"listener":{"tls":{"enabled":true,"certSecretRef":{"name":"authorino-server-cert"}}}}}' >/dev/null
S=/var/run/secrets/kubernetes.io/serviceaccount/service-ca.crt; oc -n kuadrant-system set env deploy/authorino SSL_CERT_FILE=$S REQUESTS_CA_BUNDLE=$S >/dev/null
until_ok "Authorino restarted" 300 oc -n kuadrant-system rollout status deploy/authorino --timeout=5s
end=$((SECONDS + 120)); until cond Ready kuadrant/kuadrant -n kuadrant-system || [ $SECONDS -ge $end ]; do sleep 5; done
cond Ready kuadrant/kuadrant -n kuadrant-system || { log "Kuadrant does not see the gateway: its operator restarts"; oc -n openshift-operators rollout restart deploy/kuadrant-operator-controller-manager >/dev/null; }
until_ok "Kuadrant ready" 300 cond Ready kuadrant/kuadrant -n kuadrant-system

log "4. database, monitoring of user projects"
for n in maas-db $INFRA; do oc create namespace $n --dry-run=client -o yaml | oc apply -f - >/dev/null; done
oc -n maas-db get secret maas-db >/dev/null 2>&1 || openssl rand -hex 24 | tr -d '\n' | oc -n maas-db create secret generic maas-db --from-file=password=/dev/stdin >/dev/null
oc -n maas-db get secret maas-db -o jsonpath='{.data.password}' | base64 -d | sed 's|^|postgresql://maas:|; s|$|@maas-db.maas-db.svc:5432/maas?sslmode=require|' | tr -d '\n' \
  | oc -n $INFRA create secret generic maas-db-config --from-file=DB_CONNECTION_URL=/dev/stdin --dry-run=client -o yaml | oc apply -f - >/dev/null
oc apply -f "$D/database.yaml" >/dev/null; until_ok "database" 600 oc -n maas-db rollout status deploy/maas-db --timeout=5s
cfg=$(oc -n openshift-monitoring get configmap cluster-monitoring-config -o jsonpath='{.data.config\.yaml}' 2>/dev/null || true)
grep -q '^enableUserWorkload: true' <<<"$cfg" || { { grep -v '^enableUserWorkload:' <<<"$cfg" || true; echo 'enableUserWorkload: true'; } | sed '/^$/d' | oc -n openshift-monitoring create configmap cluster-monitoring-config --from-file=config.yaml=/dev/stdin --dry-run=client -o yaml | oc apply -f - >/dev/null; }
until_ok "monitoring of user projects" 600 oc -n openshift-user-workload-monitoring rollout status statefulset/prometheus-user-workload --timeout=5s

log "5. MaaS in OpenShift AI"
# Argo CD follows Git, where it is Removed: this one field is left to this script
if oc -n openshift-gitops get applications.argoproj.io rhoai >/dev/null 2>&1; then
  oc -n openshift-gitops get applications.argoproj.io rhoai -o json | jq -e '[.spec.ignoreDifferences[]?.jsonPointers[]?] | index("/spec/components/aigateway")' >/dev/null || die "Argo CD would switch MaaS off again: apply ztp/hci/apps/rhoai.yaml first (scripts/hci-day2.sh maas does it)"
fi
aigateway Managed Managed
oc -n redhat-ods-applications patch odhdashboardconfig odh-dashboard-config --type merge -p '{"spec":{"dashboardConfig":{"modelAsService":true,"vLLMDeploymentOnMaaS":true}}}' >/dev/null
# the tenant first: MaaS says ready for a moment before its controller has started. The tenant can take a minute to appear
until_ok "tenant ready" 900 cond Ready maastenantconfigs.maas.opendatahub.io/default-tenant -n models-as-a-service
until_ok "MaaS ready" 300 cond ModelsAsAServiceReady dsc/default-dsc
oc -n models-as-a-service annotate maastenantconfigs.maas.opendatahub.io default-tenant maas.opendatahub.io/experimental-extproc-max-requests=$PARALLEL maas.opendatahub.io/experimental-extproc-max-body-bytes=$BODY --overwrite >/dev/null
# two copies of what every request crosses: with one, the loss of its node stops the gateway for all, both cards included
oc -n models-as-a-service patch maastenantconfigs.maas.opendatahub.io default-tenant --type merge -p '{"spec":{"maasApi":{"replicas":2},"payloadPreProcessing":{"replicas":2},"payloadProcessing":{"replicas":2}}}' >/dev/null
# an annotation does not wake the controller: it reads it when it starts
if ! parallel >/dev/null 2>&1; then
  oc -n redhat-ods-applications rollout restart deploy/ai-gateway-controller >/dev/null; until_ok "$PARALLEL requests at the same time" 180 parallel
  for d in payload-pre-processing payload-processing; do until_ok "$d" 180 oc -n openshift-ingress rollout status deploy/$d --timeout=5s; done
fi
end=$((SECONDS + 120)); until authorino_tls || [ $SECONDS -ge $end ]; do sleep 5; done
authorino_tls || { oc -n openshift-ingress annotate gateway maas-default-gateway maas.opendatahub.io/tls-resync="$(date +%s)" --overwrite >/dev/null; until_ok "encrypted link to Authorino" 180 authorino_tls; }
end=$((SECONDS + 180)); until enforced >/dev/null 2>&1 || [ $SECONDS -ge $end ]; do sleep 5; done
enforced >/dev/null 2>&1 || { log "policies not enforced: the operator of Connectivity Link restarts"; oc -n openshift-operators rollout restart deploy/kuadrant-operator-controller-manager >/dev/null; until_ok "keys and limits enforced" 300 enforced; }
until_ok "the API answers" 300 health
check
run_test
