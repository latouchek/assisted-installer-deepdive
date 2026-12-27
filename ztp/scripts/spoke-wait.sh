#!/usr/bin/env bash
# Waits for the installation of a spoke, from the merge to its last policy. Read only. One line per change of state, then
# an exit code: a loop that always ends, to run in the background instead of a hand-made one.
#
# Usage: scripts/spoke-wait.sh <spoke>
#   exit 0  done: the ClusterGroupUpgrade succeeded and every policy with a wave is applied
#   exit 1  failed: the installation or the ClusterGroupUpgrade says so
#   exit 2  stalled: the same stage for longer than it ever took on this lab; the message names the layer to look at
# Then: scripts/spoke-credentials.sh <spoke> (exit 0), or skills/ztp-lab/references/debug.md (1, 2).
# Variables: KUBE_DIR (/opt/assisted-installer-deepdive/kube), PERIOD (30 s), SLOW (1: multiplies the limits)
set -uo pipefail
C=${1:?usage: $0 <spoke>}
KUBE_DIR=${KUBE_DIR:-/opt/assisted-installer-deepdive/kube}; PERIOD=${PERIOD:-30}; SLOW=${SLOW:-1}
hub() { oc --kubeconfig "$KUBE_DIR/config-hub-cluster" --request-timeout=15s "$@"; }
get() { hub -n "$1" get "$2" -o json 2>/dev/null || echo '{}'; }
is() { jq -r --arg t "$2" '[.status.conditions[]? | select(.type==$t) | .status][0] // ""' <<<"$1"; }
say() { echo "$(date +%T) $*"; }

# Sets STAGE (compared between two rounds), LIMIT (minutes) and LAYER (where to look when it stalls)
look() {
  local cgu mc aci bmh agent
  hub get --raw /readyz >/dev/null 2>&1 || { STAGE="the API of the hub does not answer"; LIMIT=15; LAYER="hub: scripts/lab-health.sh"; return; }
  cgu=$(get ztp-install "clustergroupupgrade/$C")
  case "$(is "$cgu" Succeeded)" in
    True)  DONE=0; STAGE="policies applied (ClusterGroupUpgrade succeeded)"; return ;;
    False) [ "$(is "$cgu" Progressing)" = False ] && { DONE=1; STAGE="ClusterGroupUpgrade failed"; LAYER="TALM / policies"; return; } ;;
  esac
  if [ "$cgu" != '{}' ]; then
    STAGE="policies: $(hub -n "$C" get policies -o json 2>/dev/null | jq -r '[.items[].status.compliant] | "\(map(select(.=="Compliant")) | length) of \(length) compliant"')"
    LIMIT=30; LAYER="TALM / policies"; return
  fi
  aci=$(get "$C" "agentclusterinstall/$C")
  if [ "$(is "$aci" Failed)" = True ]; then DONE=1; STAGE="installation failed: $(jq -r '.status.debugInfo.stateInfo // ""' <<<"$aci")"; LAYER="Assisted Installer"; return; fi
  if [ "$(is "$aci" Completed)" = True ]; then
    mc=$(get default "managedcluster/$C")
    STAGE="installed, ManagedCluster available: $(is "$mc" ManagedClusterConditionAvailable)"; LIMIT=20; LAYER="ACM"; return
  fi
  case "$(jq -r '.status.debugInfo.state // ""' <<<"$aci")" in
    preparing-for-installation|installing|installing-pending-user-action|finalizing)
      # finalizing stayed 28 min at 80 % on spoke04, and ended well
      STAGE="$(jq -r '.status.debugInfo | "\(.state) \(.stateInfo // "")"' <<<"$aci") $(jq -r '.status.progress.totalPercentage // 0' <<<"$aci")%"; LIMIT=45; LAYER="Assisted Installer"; return ;;
  esac
  agent=$(hub -n "$C" get agent -o json 2>/dev/null | jq -r '[.items[].status.debugInfo.state] | sort | join(",")')
  if [ -n "$agent" ]; then STAGE="agents: $agent"; LIMIT=15; LAYER="Assisted Installer (validations of the Agent)"; return; fi
  bmh=$(hub -n "$C" get baremetalhost -o json 2>/dev/null | jq -r '[.items[] | "\(.status.provisioning.state // "new")\(if (.status.errorMessage // "") != "" then " ERROR: " + .status.errorMessage[0:160] else "" end)"] | join(",")')
  if [ -n "$bmh" ]; then STAGE="BareMetalHost: $bmh"; LIMIT=20; [[ $bmh == *ERROR* ]] && LIMIT=6; LAYER="metal3 / BMC"; return; fi
  if hub -n "$C" get clusterinstance "$C" >/dev/null 2>&1; then STAGE="ClusterInstance created, no host yet"; LIMIT=6; LAYER="SiteConfig"; return; fi
  STAGE="no ClusterInstance $C on the hub"; LIMIT=8; LAYER="Argo CD (merged? listed in siteconfig/kustomization.yaml? refresh)"
}

prev=; since=$SECONDS; start=$SECONDS
while true; do
  DONE=; LIMIT=30; LAYER=; look
  if [ "$STAGE" != "$prev" ]; then say "$STAGE"; prev=$STAGE; since=$SECONDS; fi
  case "$DONE" in
    0) say "DONE in $(((SECONDS - start) / 60)) min of waiting; next: scripts/spoke-credentials.sh $C, then scripts/lab-health.sh"; exit 0 ;;
    1) say "FAILED; layer: $LAYER"; exit 1 ;;
  esac
  if [ $((SECONDS - since)) -ge $((LIMIT * 60 * SLOW)) ]; then say "STALLED for $LIMIT min at: $STAGE; layer: $LAYER"; exit 2; fi
  sleep "$PERIOD"
done
