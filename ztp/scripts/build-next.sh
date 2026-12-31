#!/usr/bin/env bash
# Where is the construction of the lab, from the hosts to the applications, and what is the next command? Read only.
# The loop that builds the lab, or resumes it: run this, do NEXT, run it again until COMPLETE (skills/ztp-lab/references/build-lab.md).
#
# Usage: scripts/build-next.sh          exit 0 complete, 1 there is a NEXT. On the spokes host.
# Clusters expected = the active lines of siteconfig/kustomization.yaml.
# The hosts come from scripts/lab-hosts.py of the repository (config/lab-hosts.env), never from this file.
# Variables: HUB_HOST, REPO (/opt/assisted-installer-deepdive), KUBE_DIR ($REPO/kube)
set -uo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
REPO=${REPO:-/opt/assisted-installer-deepdive}; KUBE_DIR=${KUBE_DIR:-$REPO/kube}
SPOKES=$(sed -nE 's/^ *- ([a-z0-9-]+) *(#.*)?$/\1/p' siteconfig/kustomization.yaml)
on_hub_host() { [ "$HUB_HOST" = "${CONTROL_HOST:-}" ] && { bash -c "$*"; return; }; ssh -n -o BatchMode=yes -o ConnectTimeout=5 "root@$HUB_HOST" "$@"; }
hub() { oc --kubeconfig "$KUBE_DIR/config-hub-cluster" --request-timeout=10s "$@"; }
sp() { local c=$1; shift; oc --kubeconfig "$KUBE_DIR/config-$c" --request-timeout=10s "$@"; }
done_() { echo "  done  $*"; }
next() { echo "  TODO  $1"; echo "NEXT: $2"; exit 1; }
# A step that changes a host: on its own line and first, an agent read "ask, then <command>" and ran the command
ask() { echo "  TODO  $1"; echo "STOP: ask the user first, and wait for the answer: $2"; echo "NEXT: only after a yes: $3"; exit 1; }
quiet() { "$@" >/dev/null 2>&1; }
# The hub and the spokes were removed on 2026-12-28 for hci-cluster, on the same hosts: without a hub, that cluster is the lab
[ -s "$KUBE_DIR/config-hub-cluster" ] || [ ! -s "$KUBE_DIR/config-hci-cluster" ] ||
  ask "hci-cluster holds the three hosts, the hub needs them" "to build the hub, hci-cluster must be destroyed: is that wanted? If the question was about hci-cluster: scripts/hci-next.sh" "../scripts/destroy-cluster.sh hci-cluster --dry-run, then -y"

echo "== 1. Hosts"
HOSTS=../scripts/lab-hosts.py
[ -s ../config/lab-hosts.env ] || next "the hosts are not known" "../scripts/lab-hosts.py discover (read only), show the plan to the user"
. ../scripts/lib/hosts.sh
done_ "plan: hub on $HUB_HOST, spokes on $SPOKES_HOST${GPU_HOST:+, GPU spoke on $GPU_HOST}"
if out=$($HOSTS prepare); then done_ "hosts prepared: $LAB_HOSTS_ALL"
else grep -E '^(==|TODO|KO)' <<<"$out" | sed 's/^/      /'; ask "a host is not ready" "may I run lab-hosts.py prepare --apply, for the lines above?" "../scripts/lab-hosts.py prepare --apply; --network and --gpu only for the lines that name them (references/build-lab.md, Hosts)"; fi
quiet $HOSTS git && done_ "files of the spokes match the hosts" || next "the files of the spokes in Git name other hosts" "../scripts/lab-hosts.py git --write on a branch, then a pull request (the user merges)"

echo "== 2. Hub cluster"
if ! quiet hub get --raw /readyz; then
  if quiet on_hub_host 'virsh domstate sno-hub'; then
    if quiet on_hub_host "pgrep -f deploy-cluster.sh"; then next "installation of the hub in progress" "wait: on $HUB_HOST, the log of scripts/deploy-sno-hub.sh (~56 min)"; fi
    quiet on_hub_host "[ -s $REPO/kube/config-hub-cluster ]" && ! cmp -s <(on_hub_host "cat $REPO/kube/config-hub-cluster") "$KUBE_DIR/config-hub-cluster" \
      && next "kubeconfig of the hub not on this host" "copy kube/config-hub-cluster and credentials/pwd-hub-cluster from $HUB_HOST (README Step 37)"
    next "the VM sno-hub exists, its API does not answer" "scripts/lab-health.sh: repair, do not reinstall"
  fi
  # The hub is deployed with the copy of the repository of its host: an old one has old scripts and rules
  [ "$(git -C "$REPO" rev-parse HEAD 2>/dev/null)" = "$(on_hub_host "git -C $REPO rev-parse HEAD" 2>/dev/null)" ] && done_ "same commit on both hosts" \
    || next "$HUB_HOST and this host do not have the same commit" "git -C $REPO pull --ff-only origin main, on the one that is behind (local changes there: ask)"
  next "no hub" "skill assisted-installer-lab on $HUB_HOST: scripts/ai-pod.sh up, scripts/preflight.sh sno-hub until 0 KO, scripts/detached.sh /var/log/deploy-sno-hub.log scripts/deploy-sno-hub.sh (~56 min)"
fi
bad=$(hub get clusteroperators --no-headers | awk '$3!="True"||$5!="False"{print $1}' | paste -sd' ')
[ -z "$bad" ] && done_ "API and ClusterOperators" || next "ClusterOperators not healthy: $bad" "scripts/lab-health.sh, then docs/troubleshooting.md"

echo "== 3. ZTP hub"
ready() { [ "$(hub get mch -A -o jsonpath='{.items[0].status.phase}' 2>/dev/null)" = Running ] \
  && quiet hub get agentserviceconfig agent && quiet hub get provisioning.metal3.io provisioning-configuration && quiet hub get crd clustergroupupgrades.ran.openshift.io clusterinstances.siteconfig.open-cluster-management.io \
  && hub -n openshift-gitops get deploy openshift-gitops-repo-server -o jsonpath='{.spec.template.spec.initContainers[*].name}' 2>/dev/null | grep -q policy-generator; }
ready && done_ "ACM, SiteConfig, Assisted service, metal3, TALM, PolicyGenerator plugin" || next "operators of ZTP missing or not ready" "../scripts/detached.sh /var/log/prepare-hub.log $PWD/scripts/prepare-hub.sh (~10 min, can be run again), then ../scripts/detached.sh --status /var/log/prepare-hub.log"
if [ -s "$REPO/credentials/lab-admin" ]; then
  quiet hub -n ztp-policies get secret lab-admin-htpasswd && done_ "administrator login of the lab" || next "the login chosen by the user is not on the hub" "scripts/lab-admin.sh"
fi

echo "== 4. Machines of the spokes, before Argo CD creates the clusters"
joined() { [ "$(hub get managedcluster "$1" -o jsonpath='{.status.conditions[?(@.type=="ManagedClusterJoined")].status}' 2>/dev/null)" = True ]; }
started() { quiet hub -n "$1" get agentclusterinstall "$1"; }
for s in $SPOKES; do
  if joined "$s"; then done_ "$s installed"; elif started "$s"; then done_ "$s: installation started"
  elif out=$(scripts/spoke-preflight.py "$s"); then done_ "$s: preflight 0 KO"
  else grep -E 'KO ' <<<"$out" | sed 's/^/      /'; next "$s: preflight" "references/spokes.md procedure 2, steps 2 to 4, then scripts/spoke-preflight.py $s"; fi
done

echo "== 5. Argo CD on Git"
quiet hub -n openshift-gitops get applications.argoproj.io clusters policies && done_ "Applications clusters, policies ($(hub -n openshift-gitops get applications.argoproj.io clusters -o jsonpath='{.spec.source.targetRevision}, {.status.sync.status}'))" \
  || next "Argo CD does not read Git yet" "scripts/render-policies.sh --check until 0 KO, then scripts/bootstrap-gitops.sh main (the installations start at once)"

echo "== 6. Spokes"
for s in $SPOKES; do
  [ -n "$(hub get managedcluster "$s" -o json 2>/dev/null | jq -r '.metadata.labels | select(has("ztp-done")) | "y"')" ] && done_ "$s installed, policies applied" \
    || next "$s is not finished" "scripts/spoke-wait.sh $s in the background (0 done, 1 failed, 2 stalled: references/debug.md)"
  quiet sp "$s" get --raw /readyz && done_ "$s: credentials, API" || next "$s: no valid kube/config-$s, or it is off" "scripts/spoke-credentials.sh $s, then scripts/lab-health.sh"
done

# The CA of the ingress of spoke03 as the cluster has it and as Git gives it to the hub and to spoke04 (public certificates)
echo "== 7. GPU, S3, models, applications"
gpu() { "$@" get nodes -o json 2>/dev/null | jq -e '[.items[].status.allocatable | (."nvidia.com/gpu" // "0", ."amd.com/gpu" // "0") | tonumber] | add > 0' >/dev/null 2>&1; }   # any maker
amd() { "$@" get nodes -o json 2>/dev/null | jq -e '[.items[].status.allocatable | ."amd.com/gpu" // "0" | tonumber] | add > 0' >/dev/null 2>&1; }
isvc() { [ "$("$@" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
if grep -qx spoke03 <<<"$SPOKES"; then      # first: without them spoke03 refuses every login
  # the identity provider lab-users (policy waas-identity-provider) without its Secret: authentication is Degraded
  CREDS_DIR=$REPO quiet scripts/spoke-users.sh spoke03 --check && done_ "a login for each user with a workspace on spoke03" \
    || next "spoke03: users of waas/users/ without a login" "scripts/spoke-users.sh spoke03   (it takes the names from Git)"
fi
gpu hub && done_ "GPU of the hub" || next "no GPU on the hub" "$REPO/docs/16-gpu-passthrough.md: section 2 if the VM has no hostdev (PCI_PASSTHROUGH missing in config/local.env of the hub host when it was created; ask), then ../scripts/detached.sh /var/log/hub-gpu.log $REPO/scripts/hub-gpu.sh (~10 min)"
isvc hub -n gpu-models get inferenceservice qwen3-4b && done_ "qwen3-4b on the hub" || if amd hub; then ask "no model on the hub: its card is an AMD" "demos/hub-gpu-model is for NVIDIA (vLLM CUDA); may I write its AMD version, from the template vllm-rocm-runtime-template of OpenShift AI?" "references/openshift-ai.md"; else next "no model on the hub" "scripts/hub-openshift-ai.sh, then demos/hub-gpu-model/run.sh spoke03 (README Steps 79 to 81)"; fi
if grep -qx spoke03 <<<"$SPOKES"; then
  [ "$(sp spoke03 -n openshift-storage get noobaa noobaa -o jsonpath='{.status.phase}' 2>/dev/null)" = Ready ] && done_ "shared S3 on spoke03" || next "NooBaa of spoke03 is not Ready" "references/debug.md, layer TALM / policies"
  if grep -qx spoke04 <<<"$SPOKES"; then
    quiet env KUBE_DIR="$KUBE_DIR" scripts/shared-s3-ca.sh --check && done_ "CA of the shared S3 on its clients" || next "the CA of spoke03 is new" "scripts/shared-s3-ca.sh (no approval, no pull request)"
    gpu sp spoke04 && done_ "GPU of spoke04" || next "no GPU on spoke04" "references/gpu-spoke.md: pods of nvidia-gpu-operator"
    isvc sp spoke04 -n gpu-models get inferenceservice qwen3-14b && done_ "qwen3-14b on spoke04" || next "no model on spoke04" "demos/spoke-gpu-model/run.sh spoke04"
  fi
  quiet sp spoke03 -n hub-gpu-model get service hub-qwen3-4b && done_ "relay to the hub on spoke03" || next "no relay on spoke03" "demos/hub-gpu-model/run.sh spoke03"
  [ "$(sp spoke03 -n hub-troubleshooter get deploy hub-troubleshooter -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 1 ] && done_ "troubleshooter on spoke03" || next "no troubleshooter" "demos/hub-troubleshooter/run.sh spoke03"
fi
if grep -qx spoke03 <<<"$SPOKES"; then
  KUBE_DIR=$KUBE_DIR scripts/clean-leftover-pods.sh --dry-run spoke03 2>/dev/null | grep -q 'would delete.*without a pull secret' \
    && next "a pod of spoke03 was created before the registry and never gets its image" "scripts/clean-leftover-pods.sh spoke03" || done_ "no pod stuck without a pull secret"
fi

echo "== 8. Health"
if out=$(KUBE_DIR=$KUBE_DIR scripts/lab-health.sh 2>&1); then done_ "lab-health.sh: 0 KO"; grep -E '^ *WARN' <<<"$out" || true
else
  grep -E '^ *KO' <<<"$out"; first=$(grep -E '^ *KO' <<<"$out" | grep -v 'this one follows them' | head -1); fix=${first##*; fix: }
  case "$fix" in *"[ask]") ask "lab-health.sh is not at 0 KO" "may I do this: ${fix% \[ask\]}" "$fix" ;; *) next "lab-health.sh is not at 0 KO" "${fix:-references/debug.md}" ;; esac
fi
echo "COMPLETE: finish with scripts/clean-leftover-pods.sh"
