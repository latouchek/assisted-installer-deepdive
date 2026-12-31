#!/usr/bin/env bash
# hci-cluster: what is done and the ONE next command (docs/18-compact-three-hosts.md). Read only. Run it after each stage.
# Exit code: 0 = COMPLETE, 1 = NEXT says what to do. A line STOP: ask the user first.
set -uo pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
load_config hci-cluster
CREDS=${CREDS_ROOT:-/opt/assisted-installer-deepdive}; export KUBECONFIG=$CREDS/kube/config-hci-cluster
R=$REPO_DIR
done_() { echo "  done  $*"; }
STAGES=(prepare installation start-at-boot gitops logins gpu models workspaces troubleshooter rag serving)
declare -A WHAT=([prepare]="updates and starts the Assisted Installer" [installation]="creates the 3 VMs, installs OpenShift, then the storage (Ceph, NooBaa) and the image registry" [start-at-boot]="each VM will start with its host"
  [gitops]="installs the Argo CD operator, which then installs OpenShift AI" [logins]="creates the administrator and the users, then OpenShift restarts its login service" [gpu]="installs the operators of the cards: Node Feature Discovery, then the GPU driver"
  [models]="copies the models to the S3 bucket, then loads them on the cards" [workspaces]="creates a project and a workbench for each user" [troubleshooter]="builds and starts the assistant that diagnoses the cluster"
  [rag]="installs the chat on the guides of the lab and indexes them" [serving]="downloads a model of Hugging Face, serves it in three ways, tests it, removes it")
next() {
  local i n=""; echo "  TODO  $1"
  case $2 in *deploy-cluster.sh*|*hci-deploy.log*) n=installation ;; *hci-ai.log*) n=prepare ;; *"--wait /var/log/hci-day2.log"*) n=$(sed -nE '1s/^START .* //p' /var/log/hci-day2.log) ;; *) n=${2##* } ;; esac
  for i in "${!STAGES[@]}"; do [ "${STAGES[$i]}" != "$n" ] || echo "STATUS (tell the user): $(date +%H:%M), stage $((i + 1)) of ${#STAGES[@]}, $n (${WHAT[$n]}): $1"; done
  [ -z "${3:-}" ] || echo "STOP: $3"; case $1 in *runs*|*starting*|*"in progress"*) echo "Right now (tell the user):"; timeout 14 "$R/scripts/hci-progress.py" 2>/dev/null ;; esac
  echo "NEXT: $2"
  [ -z "${3:-}" ] || { echo "DO NOW: write the STATUS and the question of STOP to the user. Run NEXT only if the user has already said yes to it."; exit 1; }
  echo "DO NOW, in this order: 1. write a message to the user, in plain words: the STATUS above and what NEXT will do (the user does not see this output). 2. In the same answer, run NEXT."; exit 1
}
quiet() { "$@" >/dev/null 2>&1; }
o() { oc --request-timeout=15s "$@" 2>/dev/null; }
inst() { [ "$(curl -s -m 8 "$API/clusters" | jq -r '.[] | select(.name == "hci-cluster") | .status' 2>/dev/null)" = "$1" ]; }

echo "== 1. Hosts and VMs"
vms=$("$R/scripts/hci-vms.sh" status); n=$(grep -c ': running$' <<<"$vms")
if [ "$n" != 3 ]; then
  old=""; while read -r h _; do for v in $(virsh -c "$(ip -4 -o addr show | grep -qF " $h/" && echo qemu:///system || echo "qemu+ssh://root@$h/system")" list --all --name 2>/dev/null); do case $v in sno-hub|spoke0[0-9]-node*) old+=" $v";; esac; done; done <<<"$HCI_NODES"
  [ -z "$old" ] || next "former VMs:$old" "cd $CREDS && ztp/scripts/wipe-lab.sh -y" "the wipe was approved by the user on 2026-12-28 for sno-hub, spoke03 and spoke04 only; first show wipe-lab.sh --dry-run and check that it names nothing else"
  grep -q ': no VM$' <<<"$vms" || next "a node is stopped: $(grep -v running <<<"$vms" | paste -sd';')" "virsh start on its host"
  [ "$(dig +short +time=2 +tries=1 @"$DNS_SERVER" "api.hci-cluster.$BASE_DOMAIN")" = "$API_VIP" ] || next "no DNS name" "on this host and on $HUB_HOST: cp $R/config/dnsmasq-hci-cluster.conf /etc/dnsmasq.d/hci-cluster.conf && systemctl restart dnsmasq"
  # each one alone, in this order: the second needs the first
  curl -s -m 8 -o /dev/null -w '%{http_code}' "$API/clusters" | grep -q 200 || next "the Assisted Installer does not answer" "$R/scripts/detached.sh /var/log/hci-ai.log ssh root@$AI_HOST 'cd $CREDS && scripts/ai-pod.sh up'; then $R/scripts/detached.sh --wait /var/log/hci-ai.log (it answers a few minutes after)"
  "$R/scripts/detached.sh" --status /var/log/hci-deploy.log >/dev/null 2>&1; [ $? = 3 ] && next "the installation is starting" "$R/scripts/detached.sh --wait /var/log/hci-deploy.log"
  echo "  First, each one alone: 1. $R/scripts/detached.sh /var/log/hci-ai.log ssh root@$AI_HOST 'cd $CREDS && scripts/ai-pod.sh up', then detached.sh --wait /var/log/hci-ai.log   (always the latest)"
  echo "                         2. $R/scripts/preflight.sh hci-cluster   (0 KO. A KO on /ready or /health after step 1: it downloads its ISOs, again every 2 min, 15 min at most)"
  next "the cluster is not there" "$R/scripts/detached.sh /var/log/hci-deploy.log $R/scripts/deploy-cluster.sh hci-cluster"
fi
done_ "3 VMs running, one per host"
# deploy-cluster.sh also does the storage and the registry: nothing else before its end
"$R/scripts/detached.sh" --status /var/log/hci-deploy.log >/dev/null 2>&1; [ $? = 3 ] && next "the installation runs (about 50 min with the storage)" "$R/scripts/detached.sh --wait /var/log/hci-deploy.log"
echo "== 2. Cluster"
[ -s "$KUBECONFIG" ] || { inst installed && next "no kubeconfig" "download it: end of deploy-cluster.sh"; next "installation in progress" "$R/scripts/detached.sh --wait /var/log/hci-deploy.log"; }
[ "$(o get nodes --no-headers | grep -c ' Ready ')" = 3 ] || next "not 3 nodes Ready" "oc get nodes; the VM and its host"; done_ "3 nodes Ready"
bad=$(o get co -o json | jq -r '[.items[] | select(any(.status.conditions[]; (.type == "Available" and .status != "True") or (.type == "Degraded" and .status == "True"))) | .metadata.name] | join(" ")'); [ -z "$bad" ] && done_ "operators of OpenShift" || next "operators not well: $bad" "wait 5 min, then oc describe co $bad"
[ "$(o -n openshift-storage get cephcluster -o jsonpath='{.items[0].status.ceph.health}')" = HEALTH_OK ] && done_ "Ceph HEALTH_OK" || next "Ceph is not HEALTH_OK" "$R/scripts/day2.sh hci-cluster; still there after 20 min: oc -n openshift-storage describe cephcluster"
[ "$(o get configs.imageregistry cluster -o jsonpath='{.status.readyReplicas}')" -ge 1 ] 2>/dev/null && done_ "registry" || next "no registry" "$R/scripts/day2.sh hci-cluster"
echo "== 3. Start with the host"
if [ "$(virsh dominfo "${NODE_NAMES[2]}" 2>/dev/null | awk '/^Autostart:/{print $2}')" = enable ] && ssh -n -o BatchMode=yes "root@$HUB_HOST" "grep -q '^VM=${NODE_NAMES[0]}$' /usr/local/sbin/gpu-vm-start.sh" && ssh -n -o BatchMode=yes "root@$GPU_HOST" "grep -q '^VM=${NODE_NAMES[1]}$' /usr/local/sbin/gpu-vm-start.sh"; then done_ "each VM starts with its host"; else next "a VM does not start with its host" "$R/scripts/hci-vms.sh start-at-boot"; fi
"$R/scripts/detached.sh" --status /var/log/hci-day2.log >/dev/null 2>&1; [ $? = 3 ] && next "a stage of day 2 runs" "$R/scripts/detached.sh --wait /var/log/hci-day2.log"
D="$R/scripts/detached.sh /var/log/hci-day2.log $R/scripts/hci-day2.sh"
for i in 0 1; do c=$("$R/scripts/hci-vms.sh" card $i 2>&1) || next "the card of the host of ${NODE_NAMES[$i]} is not in its VM: $(grep -E 'KO|ERROR' <<<"$c" | head -1)" "$R/scripts/hci-vms.sh card $i --apply; then docs/19-card-swap.md" "after --apply the node must be stopped and its host rebooted: ask for both in one question"; done; done_ "each card in its VM"
echo "== 4. Argo CD, OpenShift AI, logins"
[ "$(o get datasciencecluster default-dsc -o jsonpath='{.status.phase}')" = Ready ] && done_ "OpenShift AI" || {
  # after the stop of a node: the servers of OGX answer, its operator does not look again (ztp/README.md, part 14)
  [[ $(o get datasciencecluster default-dsc -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}') == *"degraded: ogx" ]] && [ "$(o -n rag-demo get deploy rag-ogx -o jsonpath='{.status.readyReplicas}')" = 1 ] &&
    next "OpenShift AI waits for OGX, which works" "oc --kubeconfig $KUBECONFIG annotate ogxs.components.platform.opendatahub.io default-ogx lab.test/reconcile=\$(date +%s) --overwrite; then wait 1 min"
  next "OpenShift AI is not Ready" "$D gitops"; }
o -n openshift-config get secret lab-admin-htpasswd htpass-secret >/dev/null && [ "$(o get oauth cluster -o jsonpath='{.spec.identityProviders[*].name}')" = "lab-admin lab-users" ] && done_ "logins" || next "no logins" "$D logins"
echo "== 5. Cards, models, workspaces"
"$R/scripts/hub-gpu.sh" --check >/dev/null 2>&1 && done_ "each card offered" || next "a card is not offered" "$D gpu"
# qwen3-14b on both cards (ztp/hci/maas/two-cards.sh): qwen3-4b is stopped on purpose
ms="qwen3-14b qwen3-4b"; [ -z "$(o -n gpu-models get llminferenceservice qwen3-14b-amd -o name 2>/dev/null)" ] || ms="qwen3-14b qwen3-14b-amd"
for m in $ms; do [ "$(o -n gpu-models get inferenceservice $m -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ] && done_ "model $m" || { [ -n "$(o -n gpu-models get llminferenceservice $m -o name)" ] && { [ "$(o -n gpu-models get deploy $m-kserve -o jsonpath='{.status.readyReplicas}')" = 1 ] && done_ "model $m, published by Models-as-a-Service" || { MODEL=$m quiet "$R/ztp/hci/maas/publish.sh" hci-cluster --fits || next "the published model $m has no card any more: another card is in its host" "nothing until the user has chosen; docs/19-card-swap.md, part Models" "which model for the new card? Never publish.sh nor --undo here: --undo deletes every key of $m"; grep -q '^NEXT' <<<"$("$R/scripts/hci-rebalance.sh" 2>/dev/null)" && next "the model $m has its card but no room: pods of a node that was lost took it" "$R/scripts/hci-rebalance.sh --apply"; [ -n "$(o -n gpu-models get pods --field-selector=status.phase!=Failed -o json | jq -r --arg p "$m-kserve-" '.items[] | select((.metadata.name | startswith($p)) and (.metadata.name | contains("scheduler") | not) and .spec.nodeName != null and ((now - (.metadata.creationTimestamp | fromdate)) < 1200)) | .metadata.name')" ] && next "the model $m is starting (5 to 10 min)" "wait 5 min, then this script again"; next "the published model $m does not answer" "MODEL=$m $R/ztp/hci/maas/publish.sh hci-cluster"; }; }; } || next "no model $m" "$D models"; done
want=$(ls "$R"/ztp/waas/users/*.yaml | wc -l); have=$(o get pods -A --field-selector=status.phase=Running -o json | jq '[.items[] | select((.metadata.namespace | startswith("ws-")) and .metadata.name == "workbench-0")] | length')
[ "${have:-0}" -ge "$want" ] && done_ "$have workspaces" || next "${have:-0} workspaces of $want" "$D workspaces"
echo "== 6. Troubleshooter"
[ "$(o -n hub-troubleshooter get deploy hub-troubleshooter -o jsonpath='{.status.readyReplicas}')" -ge 1 ] 2>/dev/null && done_ "troubleshooter" || next "no troubleshooter" "$D troubleshooter"
echo "== 7. RAG and model serving"
tested() { o get namespace "$1" -o jsonpath='{.metadata.annotations.lab/tested}' 2>/dev/null; }       # written at the end of the installation, once its questions are answered
[ -n "$(tested rag-demo)" ] && [ "$(o -n rag-demo get deploy rag-chat -o jsonpath='{.status.readyReplicas}')" -ge 1 ] 2>/dev/null && done_ "RAG" || next "no RAG application, or its test failed" "$D rag"
[ -n "$(tested model-serving)" ] && done_ "model serving" || next "no model serving, or its pipeline failed" "$D serving"

echo "STATUS (tell the user): $(date +%H:%M), all ${#STAGES[@]} stages done"
echo "COMPLETE. By hand after it, not checked here: the stop of one node (docs/18, step 8). Optional, only if asked: Models-as-a-Service, $R/scripts/hci-day2.sh maas"
