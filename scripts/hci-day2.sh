#!/usr/bin/env bash
# hci-cluster after its installation (docs/18-compact-three-hosts.md): Argo CD, OpenShift AI, logins, GPU operators, models, workspaces.
# One stage at a time, each can be run again. The next one: scripts/hci-next.sh. Long ones: scripts/detached.sh <log> scripts/hci-day2.sh <stage>
#
# Usage: scripts/hci-day2.sh gitops       Argo CD in the cluster, and its Applications (ztp/hci/apps)
#        scripts/hci-day2.sh logins       the administrator (credentials/lab-admin) and the users of ztp/waas/users; passwords never printed
#        scripts/hci-day2.sh gpu          operator of each card found, NVIDIA or AMD (scripts/hub-gpu.sh)
#        scripts/hci-day2.sh models       bucket, copy of the model, qwen3-14b and qwen3-4b each on its card
#        scripts/hci-day2.sh workspaces   one per user, once OpenShift AI and the registry are ready
#        scripts/hci-day2.sh troubleshooter   the assistant that diagnoses this cluster, without ACM (both models first)
#        scripts/hci-day2.sh rag          chat on the guides of the lab, answers by a model of gpu-models (ztp/hci/rag)
#        scripts/hci-day2.sh serving      a model of Hugging Face served from three sources by a pipeline, tested, then removed: node 0 is full (FREE=no keeps it)
#        scripts/hci-day2.sh maas         optional: Models-as-a-Service, keys and token limits (ztp/hci/maas/run.sh; --check, --test, --remove there)
# Variables: CREDS_DIR (/opt/assisted-installer-deepdive), REVISION (main)
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
CREDS=${CREDS_DIR:-/opt/assisted-installer-deepdive}; C=hci-cluster; REV=${REVISION:-main}
export KUBECONFIG=$CREDS/kube/config-$C
log() { printf '%s %s\n' "$(date +%T)" "$*"; }; die() { log "KO: $*" >&2; exit 1; }
until_ok() { local what=$1 end=$((SECONDS + $2)); shift 2; until "$@" >/dev/null 2>&1; do [ $SECONDS -lt $end ] || die "$what: not in time"; sleep 10; done; log "OK: $what"; }
[ -s "$KUBECONFIG" ] && oc --request-timeout=15s get nodes >/dev/null || die "$C does not answer ($KUBECONFIG)"
# One stage at a time: on 2026-12-28 two at once filled the disk of node 0, etcd took 1 s per write and 20 controllers restarted
exec 9> /var/lock/hci-day2.lock; flock -n 9 || die "another stage of hci-day2.sh is running: wait for its end"
dsc() { [ "$(oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}')" = Ready ]; }
rev() { sed -E "s|(targetRevision\|revision): main|\1: $REV|"; }
case ${1:-} in
  gitops)
    scripts/install-operator.sh openshift-gitops-operator
    until_ok "Argo CD" 600 oc -n openshift-gitops rollout status deploy/openshift-gitops-server --timeout=5s
    # it installs operators: administrator of its own cluster. The option lets ztp/hci use the manifests of ztp/policies/source-crs
    oc adm policy add-cluster-role-to-user cluster-admin -z openshift-gitops-argocd-application-controller -n openshift-gitops >/dev/null
    oc -n openshift-gitops patch argocd openshift-gitops --type merge -p '{"spec":{"kustomizeBuildOptions":"--load-restrictor LoadRestrictionsNone"}}' >/dev/null
    oc kustomize ztp/hci/apps | rev | oc apply -f -
    until_ok "OpenShift AI Ready" 2400 dsc ;;
  logins)
    [ -s "$CREDS/credentials/lab-admin" ] || die "no $CREDS/credentials/lab-admin: a person runs ztp/scripts/lab-admin.sh set, in a terminal"
    W=$(mktemp -d); trap 'rm -rf "$W"' EXIT; umask 077; read -r U P < "$CREDS/credentials/lab-admin"
    oc -n openshift-config get secret lab-admin-htpasswd -o jsonpath='{.data.htpasswd}' 2>/dev/null | base64 -d > "$W/h" || true
    grep -q "^$U:" "$W/h" && htpasswd -i -v "$W/h" "$U" <<<"$P" >/dev/null 2>&1 || htpasswd -i -B -c "$W/h" "$U" <<<"$P" 2>/dev/null
    oc -n openshift-config create secret generic lab-admin-htpasswd --from-file=htpasswd="$W/h" --dry-run=client -o yaml | oc apply --server-side --force-conflicts --field-manager=lab-admin -f - >/dev/null
    oc create clusterrolebinding lab-admin --clusterrole=cluster-admin --user="$U" --dry-run=client -o yaml | oc apply -f - >/dev/null
    CREDS_DIR=$CREDS ztp/scripts/spoke-users.sh $C
    oc apply --server-side --force-conflicts --field-manager=lab-admin -f ztp/hci/login/oauth.yaml >/dev/null
    sleep 20; until_ok "login service restarted" 600 oc -n openshift-authentication rollout status deploy/oauth-openshift --timeout=5s
    api=$(oc whoami --show-server)
    can() { oc login --kubeconfig "$W/k" -u "$U" -p "$P" "$api" --insecure-skip-tls-verify=true && [ "$(oc --kubeconfig "$W/k" auth can-i '*' '*' -A)" = yes ]; }
    until_ok "$U logs in, administrator" 300 can ;;
  gpu) KUBECONFIG=$KUBECONFIG scripts/hub-gpu.sh ;;
  models)
    dsc || die "OpenShift AI is not Ready: scripts/hci-day2.sh gitops first"
    oc -n openshift-config-managed get configmap default-ingress-cert -o json | jq '{spec: {trustedCABundle: {customCABundle: .data["ca-bundle.crt"]}}}' > /tmp/.hci-ca.$$
    oc patch dscinitialization default-dsci --type merge --patch-file /tmp/.hci-ca.$$ >/dev/null; rm -f /tmp/.hci-ca.$$
    oc apply -f ztp/demos/spoke-gpu-model/project.yaml
    S3_CLUSTER=$C KUBE_DIR=$CREDS/kube ztp/scripts/shared-s3.sh $C gpu-models
    until_ok "CA known by the project" 120 oc -n gpu-models get configmap odh-trusted-ca-bundle
    oc -n gpu-models get job copy-qwen3-14b-to-s3 -o jsonpath='{.status.succeeded}' 2>/dev/null | grep -q 1 || { oc -n gpu-models delete job copy-qwen3-14b-to-s3 --ignore-not-found; oc -n gpu-models apply -f ztp/demos/spoke-gpu-model/copy-to-s3.yaml; }
    until_ok "copy of qwen3-14b to the bucket (else: oc -n gpu-models logs job/copy-qwen3-14b-to-s3)" 2400 oc -n gpu-models wait job/copy-qwen3-14b-to-s3 --for=condition=Complete --timeout=5s
    # published by Models-as-a-Service (ztp/hci/maas/publish.sh): the same card, never both
    pub=$(oc -n gpu-models get llminferenceservice -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)
    oc kustomize --load-restrictor LoadRestrictionsNone ztp/hci/models | PUB=$pub python3 -c '
import os, re, sys
pub = os.environ["PUB"].split()
print("\n---\n".join(d for d in re.split(r"^---$", sys.stdin.read(), flags=re.M) if not (re.search(r"^kind: InferenceService$", d, re.M) and any(re.search(rf"^  name: {m}$", d, re.M) for m in pub))))' | oc apply -f -
    for m in qwen3-14b qwen3-4b; do case " $pub " in *" $m "*) log "$m: published by Models-as-a-Service, left as it is"; continue ;; esac; until_ok "model $m" 1500 oc -n gpu-models wait inferenceservice/$m --for=condition=Ready --timeout=5s; done ;;
  workspaces)
    dsc || die "OpenShift AI is not Ready: scripts/hci-day2.sh gitops first"
    [ "$(oc get configs.imageregistry cluster -o jsonpath='{.status.readyReplicas}')" -ge 1 ] || die "no internal registry: scripts/day2.sh hci-cluster"
    rev < ztp/hci/apps/waas.yaml | oc apply -f -
    n=$(ls ztp/waas/users/*.yaml | wc -l); wb() { [ "$(oc get pods -A -o json | jq '[.items[] | select(.metadata.namespace | startswith("ws-")) | select(.metadata.name == "workbench-0" and all(.status.containerStatuses[]?; .ready) and .status.phase == "Running")] | length')" -ge "$n" ]; }
    until_ok "$n workbenches running" 1500 wb ;;
  troubleshooter)
    dsc || die "OpenShift AI is not Ready: scripts/hci-day2.sh gitops first"
    CREDS_ROOT=$CREDS ztp/demos/hub-troubleshooter/run-single.sh $C ;;
  rag|serving)
    dsc || die "OpenShift AI is not Ready: scripts/hci-day2.sh gitops first"
    [ "$(oc get configs.imageregistry cluster -o jsonpath='{.status.readyReplicas}')" -ge 1 ] || die "no internal registry: scripts/day2.sh hci-cluster"
    if [ "$1" = rag ]; then CREDS_DIR=$CREDS ztp/hci/rag/run.sh $C; else FREE=${FREE:-yes} CREDS_DIR=$CREDS ztp/demos/model-serving/run.sh $C; fi ;;
  maas)
    dsc || die "OpenShift AI is not Ready: scripts/hci-day2.sh gitops first"
    rev < ztp/hci/apps/rhoai.yaml | oc apply -f -          # the field of MaaS is not the one of Git
    CREDS_DIR=$CREDS ztp/hci/maas/run.sh $C ;;
  *) sed -n '5,15p' "$0"; exit 2 ;;
esac
